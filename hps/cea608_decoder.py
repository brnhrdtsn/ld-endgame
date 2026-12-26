"""NTSC Line 21 CEA-608 Closed Caption decoder targeting the 4x32 FPGA caption OSD.

Consumes raw odd-parity-verified pairs from `/sys/class/misc/endgame-audio-return/device/video_cc`:
  `<present:0|1> [<17-bit hex pair> ...]`
where each 17-bit pair is `(field_parity << 16) | (byte2 << 8) | byte1`.

Supports CC1/CC2 (field 1) and CC3/CC4 (field 2), Pop-On (RCL/EOC/EDM/ENM),
Roll-Up (RU2/RU3/RU4/CR), Paint-On (RDC), PAC row/indent/color, mid-row colors,
tab offsets, backspace/DER, duplicate control-pair suppression, and stale auto-clear.
"""
from __future__ import annotations

import time
from typing import Dict, List, Optional, Sequence, Tuple

CC_MODES = ("off", "cc1", "cc2", "cc3", "cc4")
CC_ROWS = 4
CC_COLS = 32

# OSD palette indices matching video_text_osd.sv / osd_renderer.py
WHITE = 0
GREEN = 1
AMBER = 2
CYAN = 3

# Map CEA-608 3-bit color index (0..7) to FPGA 4-color OSD palette:
# 0=white, 1=green, 2=blue, 3=cyan, 4=red, 5=yellow, 6=magenta, 7=white(italic)
_CEA_COLOR_MAP = (WHITE, GREEN, CYAN, CYAN, AMBER, AMBER, WHITE, WHITE)

# Standard CEA-608 PAC row table: (c1 & 0x07, (c2 >> 5) & 1) -> 0-based row (0..14)
_PAC_ROW_MAP: Dict[Tuple[int, int], int] = {
    (0, 0): 10, (0, 1): 10,  # row 11 (0x10/0x18)
    (1, 0): 0,  (1, 1): 1,   # rows 1, 2
    (2, 0): 2,  (2, 1): 3,   # rows 3, 4
    (3, 0): 11, (3, 1): 12,  # rows 12, 13
    (4, 0): 13, (4, 1): 14,  # rows 14, 15
    (5, 0): 4,  (5, 1): 5,   # rows 5, 6
    (6, 0): 6,  (6, 1): 7,   # rows 7, 8
    (7, 0): 8,  (7, 1): 9,   # rows 9, 10
}

# Basic North American 7-bit character substitutions (mapped to printable ASCII for 8x16 font)
_BASIC_SUBST = {
    0x2A: "a",  # á
    0x5C: "e",  # é
    0x5E: "i",  # í
    0x5F: "o",  # ó
    0x60: "u",  # ú
    0x7B: "c",  # ç
    0x7C: "/",  # ÷
    0x7D: "N",  # Ñ
    0x7E: "n",  # ñ
    0x7F: "#",  # solid block
}

# Special North American character table (0x11/0x19 + 0x30..0x3F) -> single ASCII char
_SPECIAL_NA = {
    0x30: "R",  # ®
    0x31: "o",  # °
    0x32: "/",  # ½
    0x33: "?",  # ¿
    0x34: "T",  # ™
    0x35: "c",  # ¢
    0x36: "L",  # £
    0x37: "*",  # ♪ musical note
    0x38: "a",  # à
    0x39: " ",  # transparent space
    0x3A: "e",  # è
    0x3B: "a",  # â
    0x3C: "e",  # ê
    0x3D: "i",  # î
    0x3E: "o",  # ô
    0x3F: "u",  # û
}


def parse_video_cc_sysfs(text: str) -> Optional[Tuple[bool, List[Tuple[int, int, int]]]]:
    """Parse `/sys/.../video_cc` -> `(present, [(parity, b1, b2), ...])`."""
    parts = text.strip().split()
    if not parts:
        return None
    try:
        present = bool(int(parts[0], 10))
        pairs: List[Tuple[int, int, int]] = []
        for tok in parts[1:]:
            word = int(tok, 16)
            parity = (word >> 16) & 1
            b1 = word & 0xFF
            b2 = (word >> 8) & 0xFF
            pairs.append((parity, b1, b2))
        return present, pairs
    except ValueError:
        return None


def _blank_memory() -> List[List[Tuple[int, str]]]:
    return [[(WHITE, " ") for _ in range(CC_COLS)] for _ in range(15)]


class Cea608Decoder:
    """Stateful CEA-608 closed caption decoder with 4x32 OSD output."""

    def __init__(self, channel: str = "cc1", stale_timeout_s: float = 12.0):
        self.stale_timeout_s = stale_timeout_s
        self.channel = "off"
        self.displayed = _blank_memory()
        self.non_displayed = _blank_memory()
        self.mode = "pop_on"  # "pop_on" | "roll_up" | "paint_on"
        self.rollup_rows = 2
        self.rollup_base = 14
        self.row = 14
        self.col = 0
        self.color = WHITE
        self.active_channel = 0  # 0 or 1 on target field
        self.in_text_mode = False
        self._last_ctrl: Optional[Tuple[int, int]] = None
        self._last_ctrl_ts: float = 0.0
        self.present = False
        self.last_activity = 0.0
        self.pairs_decoded = 0
        self.set_channel(channel)

    def set_channel(self, channel: str) -> None:
        if channel not in CC_MODES:
            raise ValueError(f"Unknown CC channel: {channel}")
        if channel != self.channel:
            self.channel = channel
            self.reset()

    def reset(self) -> None:
        self.displayed = _blank_memory()
        self.non_displayed = _blank_memory()
        self.mode = "pop_on"
        self.rollup_rows = 2
        self.rollup_base = 14
        self.row = 14
        self.col = 0
        self.color = WHITE
        self.active_channel = 0
        self.in_text_mode = False
        self._last_ctrl = None
        self._last_ctrl_ts = 0.0
        self.last_activity = 0.0

    def _target_field_and_ch(self) -> Optional[Tuple[int, int]]:
        if self.channel == "cc1":
            return (0, 0)
        if self.channel == "cc2":
            return (0, 1)
        if self.channel == "cc3":
            return (1, 0)
        if self.channel == "cc4":
            return (1, 1)
        return None

    def _target_mem(self) -> List[List[Tuple[int, str]]]:
        return self.non_displayed if self.mode == "pop_on" else self.displayed

    def _write_char(self, ch: str) -> None:
        if self.in_text_mode:
            return
        mem = self._target_mem()
        if 0 <= self.row < 15 and 0 <= self.col < CC_COLS:
            mem[self.row][self.col] = (self.color, ch)
            if self.col < CC_COLS - 1:
                self.col += 1

    def _roll_up_cr(self) -> None:
        if self.mode != "roll_up":
            return
        top = max(0, self.rollup_base - self.rollup_rows + 1)
        for r in range(top, self.rollup_base):
            self.displayed[r] = list(self.displayed[r + 1])
        self.displayed[self.rollup_base] = [(WHITE, " ") for _ in range(CC_COLS)]
        self.row = self.rollup_base
        self.col = 0

    def _handle_misc(self, c2: int) -> None:
        if c2 == 0x20:  # RCL - Resume Caption Loading (Pop-On)
            self.in_text_mode = False
            self.mode = "pop_on"
        elif c2 == 0x21:  # BS - Backspace
            if not self.in_text_mode and self.col > 0:
                self.col -= 1
                self._target_mem()[self.row][self.col] = (WHITE, " ")
        elif c2 == 0x24:  # DER - Delete to End of Row
            if not self.in_text_mode:
                mem = self._target_mem()
                for c in range(self.col, CC_COLS):
                    mem[self.row][c] = (WHITE, " ")
        elif c2 in (0x25, 0x26, 0x27):  # RU2 / RU3 / RU4
            self.in_text_mode = False
            n = c2 - 0x23
            if self.mode != "roll_up":
                self.displayed = _blank_memory()
                self.non_displayed = _blank_memory()
                self.rollup_base = 14
                self.row = self.rollup_base
                self.col = 0
            elif n < self.rollup_rows:
                # Shrinking roll-up window: clear rows above the new window top.
                new_top = max(0, self.rollup_base - n + 1)
                for r in range(0, new_top):
                    self.displayed[r] = [(WHITE, " ") for _ in range(CC_COLS)]
            self.mode = "roll_up"
            self.rollup_rows = n
        elif c2 == 0x29:  # RDC - Resume Direct Captioning (Paint-On)
            self.in_text_mode = False
            self.mode = "paint_on"
        elif c2 in (0x2A, 0x2B):  # TR / RTD (Text service)
            self.in_text_mode = True
        elif c2 == 0x2C:  # EDM - Erase Displayed Memory
            self.displayed = _blank_memory()
        elif c2 == 0x2D:  # CR - Carriage Return
            self._roll_up_cr()
        elif c2 == 0x2E:  # ENM - Erase Non-Displayed Memory
            self.non_displayed = _blank_memory()
        elif c2 == 0x2F:  # EOC - End of Caption (promote non-displayed and clear staging buffer)
            self.in_text_mode = False
            self.displayed = self.non_displayed
            self.non_displayed = _blank_memory()
            self.mode = "pop_on"

    def feed_pair(self, parity: int, b1: int, b2: int, now: Optional[float] = None) -> bool:
        """Process one (parity, b1, b2) CEA-608 pair. Returns True if displayed grid may have changed."""
        target = self._target_field_and_ch()
        if target is None:
            return False
        want_field, want_ch = target
        if parity != want_field:
            return False

        c1 = b1 & 0x7F
        c2 = b2 & 0x7F
        if c1 == 0 and c2 == 0:
            self._last_ctrl = None
            return False

        ts = time.monotonic() if now is None else now
        self.present = True

        # Control code pair (0x10..0x1F)
        if 0x10 <= c1 <= 0x1F:
            # Suppress consecutive duplicate control pair (CEA-608 1-frame redundancy <= 250 ms)
            if self._last_ctrl == (c1, c2) and 0.0 <= (ts - self._last_ctrl_ts) <= 0.25:
                self._last_ctrl = None
                return False
            self._last_ctrl = (c1, c2)
            self._last_ctrl_ts = ts

            ch = 1 if (c1 & 0x08) else 0
            self.active_channel = ch
            if ch != want_ch:
                return False

            base = c1 & 0xF7  # normalize channel bit to 0x10..0x17
            # Text service commands (TR / RTD) switch away from caption channel; don't refresh caption activity.
            if not (base in (0x14, 0x15) and c2 in (0x2A, 0x2B)):
                self.last_activity = ts
                self.pairs_decoded += 1
            # Preamble Address Code (PAC): c2 in 0x40..0x7F
            if 0x40 <= c2 <= 0x7F:
                row_idx = _PAC_ROW_MAP.get((base & 0x07, (c2 >> 5) & 1))
                if row_idx is not None:
                    self.in_text_mode = False
                    if self.mode == "roll_up" and row_idx != self.rollup_base:
                        # Relocate active roll-up window cleanly
                        old_top = max(0, self.rollup_base - self.rollup_rows + 1)
                        saved = [list(self.displayed[r]) for r in range(old_top, self.rollup_base + 1)]
                        self.displayed = _blank_memory()
                        new_top = max(0, row_idx - len(saved) + 1)
                        for idx, line in enumerate(saved):
                            if 0 <= new_top + idx < 15:
                                self.displayed[new_top + idx] = line
                        self.rollup_base = row_idx
                    self.row = row_idx
                    if c2 & 0x10:
                        self.col = min(CC_COLS - 1, ((c2 >> 1) & 0x07) * 4)
                        self.color = WHITE
                    else:
                        self.col = 0
                        self.color = _CEA_COLOR_MAP[(c2 >> 1) & 0x07]
                return True

            # Miscellaneous Control Codes (0x14/0x1C for F1, 0x15/0x1D for F2)
            if base in (0x14, 0x15) and 0x20 <= c2 <= 0x2F:
                self._handle_misc(c2)
                return True

            # Tab Offsets (0x17/0x1F + 0x21..0x23)
            if base == 0x17 and c2 in (0x21, 0x22, 0x23):
                self.col = min(CC_COLS - 1, self.col + (c2 - 0x20))
                return False

            # Mid-Row Codes (0x11/0x19 + 0x20..0x2F)
            if base == 0x11 and 0x20 <= c2 <= 0x2F:
                self._write_char(" ")
                self.color = _CEA_COLOR_MAP[(c2 >> 1) & 0x07]
                return True

            # Special North American Characters (0x11/0x19 + 0x30..0x3F)
            if base == 0x11 and 0x30 <= c2 <= 0x3F:
                ch_str = _SPECIAL_NA.get(c2, " ")
                self._write_char(ch_str)
                return True

            return False

        # Printable character pair
        self._last_ctrl = None
        if self.active_channel != want_ch or self.in_text_mode:
            return False

        self.last_activity = ts
        self.pairs_decoded += 1
        changed = False
        for c in (c1, c2):
            if 0x20 <= c <= 0x7F:
                self._write_char(_BASIC_SUBST.get(c, chr(c)))
                changed = True
        return changed

    def tick(self, present: bool, now: Optional[float] = None) -> bool:
        """Update signal presence and auto-clear stale captions. Returns True if cleared."""
        ts = time.monotonic() if now is None else now
        self.present = present
        if self.last_activity > 0.0 and (ts - self.last_activity) >= self.stale_timeout_s:
            has_text = any(ch != " " for row in self.displayed for _, ch in row)
            self.displayed = _blank_memory()
            self.non_displayed = _blank_memory()
            self.last_activity = 0.0
            return has_text
        return False

    def displayed_lines(self) -> List[str]:
        """Return currently displayed non-empty caption strings (for API/UI preview)."""
        out: List[str] = []
        for row in self.displayed:
            txt = "".join(ch for _, ch in row).strip()
            if txt:
                out.append(txt)
        return out[-CC_ROWS:]

    def render_osd_payload(self) -> str:
        """Encode bottom-aligned 4x32 closed captions for `/sys/.../video_cc_cells`.

        Non-empty text spans get a 1-char padded dark background pill (`bg_en=1`),
        while surrounding blank cells stay transparent (`bg_en=0`).
        """
        non_empty: List[List[Tuple[int, str]]] = []
        for row in self.displayed:
            if any(ch != " " for _, ch in row):
                non_empty.append(row)
        visible = non_empty[-CC_ROWS:]
        # Bottom-align into the 4 caption rows (rows 4..7 in video_text_osd)
        pad_top = CC_ROWS - len(visible)
        grid: List[Optional[List[Tuple[int, str]]]] = [None] * pad_top + list(visible)

        lines: List[str] = []
        for row in grid:
            if row is None:
                lines.append("")
                continue
            first = next((i for i, (_, ch) in enumerate(row) if ch != " "), None)
            last = next((i for i in range(CC_COLS - 1, -1, -1) if row[i][1] != " "), None)
            if first is None or last is None:
                lines.append("")
                continue
            p_lo = max(0, first - 1)
            p_hi = min(CC_COLS - 1, last + 1)
            parts: List[str] = []
            for c in range(CC_COLS):
                color, ch = row[c]
                bg = 4 if (p_lo <= c <= p_hi) else 0
                code = ord(ch) if (len(ch) == 1 and 0x20 <= ord(ch) <= 0x7F) else 0x20
                parts.append(chr(ord("0") + bg + (color & 3)))
                parts.append(chr(code))
            lines.append("".join(parts))
        return "\n".join(lines) + "\n"
