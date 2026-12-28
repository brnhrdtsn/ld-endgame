"""PAL ITU-R BT.653 System B / ETS 300 706 World System Teletext (WST) subtitle decoder.

Consumes verified 42-byte WST packets streamed as 21 x 17-bit words via
`/sys/class/misc/endgame-audio-return/device/video_cc` on PAL cores (`PAL_MODE=1`):
  `<present:0|1> [<17-bit hex word> ...]`
where each 17-bit word is `(is_start << 16) | (byte_odd << 8) | byte_even`.
Word 0 carries `is_start=1` with `[mrag0, mrag1]`; Words 1..20 carry `is_start=0`
with the 40-byte payload (`data[0..39]`).

Decodes Hamming-8/4 (with 1-bit error correction and 2-bit rejection), Magazine 1..8
Packet 0 headers (Page 888 and custom subtitle pages, C4 Erase, C5 Newsflash,
C6 Subtitle, C10 Inhibit, C11 Serial/Parallel, C12..C14 National Option subsets),
and Packets 1..23 odd-parity boxed/unboxed subtitle text, rendering onto the
existing 4x32 FPGA bottom caption OSD (`video_cc_cells`).
"""
from __future__ import annotations

import time
from typing import Dict, List, Optional, Sequence, Set, Tuple

TTX_MODES = ("off", "auto", "888", "889", "777", "150", "199", "699")
TTX_ROWS = 4
TTX_COLS = 32

# OSD palette indices matching video_text_osd.sv / cea608_decoder.py
WHITE = 0
GREEN = 1
AMBER = 2
CYAN = 3

# Map WST alpha foreground colors (0x00..0x07) to 4-color FPGA OSD palette:
# 0=black, 1=red, 2=green, 3=yellow, 4=blue, 5=magenta, 6=cyan, 7=white
_WST_COLOR_MAP = (WHITE, AMBER, GREEN, AMBER, CYAN, WHITE, CYAN, WHITE)

# ETS 300 706 Section 15.2 National Option G0 character subsets (C12..C14 = 0..7)
# mapped to clean 7-bit printable ASCII for osd_font_8x16.hex.
_NAT_CHAR_MAP: Dict[int, Dict[int, str]] = {
    # 0: English
    0: {0x23: "L", 0x24: "$", 0x40: "@", 0x5B: "<", 0x5C: "/", 0x5D: ">", 0x5E: "^",
        0x5F: "#", 0x60: "-", 0x7B: "/", 0x7C: "|", 0x7D: "/", 0x7E: "/"},
    # 1: German
    1: {0x23: "#", 0x24: "$", 0x40: "S", 0x5B: "A", 0x5C: "O", 0x5D: "U", 0x5E: "^",
        0x5F: "_", 0x60: "o", 0x7B: "a", 0x7C: "o", 0x7D: "u", 0x7E: "s"},
    # 2: Swedish/Finnish
    2: {0x23: "#", 0x24: "o", 0x40: "E", 0x5B: "A", 0x5C: "O", 0x5D: "A", 0x5E: "U",
        0x5F: "_", 0x60: "e", 0x7B: "a", 0x7C: "o", 0x7D: "a", 0x7E: "u"},
    # 3: Italian
    3: {0x23: "L", 0x24: "$", 0x40: "e", 0x5B: "o", 0x5C: "c", 0x5D: ">", 0x5E: "^",
        0x5F: "#", 0x60: "u", 0x7B: "a", 0x7C: "o", 0x7D: "e", 0x7E: "i"},
    # 4: French
    4: {0x23: "e", 0x24: "i", 0x40: "a", 0x5B: "e", 0x5C: "e", 0x5D: "u", 0x5E: "i",
        0x5F: "#", 0x60: "e", 0x7B: "a", 0x7C: "o", 0x7D: "u", 0x7E: "c"},
    # 5: Spanish/Portuguese
    5: {0x23: "c", 0x24: "$", 0x40: "!", 0x5B: "a", 0x5C: "e", 0x5D: "i", 0x5E: "o",
        0x5F: "u", 0x60: "?", 0x7B: "u", 0x7C: "n", 0x7D: "e", 0x7E: "a"},
    # 6: Czech/Slovak
    6: {0x23: "#", 0x24: "u", 0x40: "c", 0x5B: "t", 0x5C: "z", 0x5D: "y", 0x5E: "i",
        0x5F: "r", 0x60: "e", 0x7B: "a", 0x7C: "e", 0x7D: "u", 0x7E: "s"},
    # 7: ASCII default
    7: {},
}


def ham84_encode(nibble: int) -> int:
    """Encode 4-bit value (0..15) using ETS 300 706 Section 8.2 Hamming-8/4."""
    d1 = (nibble >> 0) & 1
    d2 = (nibble >> 1) & 1
    d3 = (nibble >> 2) & 1
    d4 = (nibble >> 3) & 1
    p1 = 1 ^ d1 ^ d3 ^ d4
    p2 = 1 ^ d1 ^ d2 ^ d4
    p3 = 1 ^ d1 ^ d2 ^ d3
    p4 = 1 ^ p1 ^ d1 ^ p2 ^ d2 ^ p3 ^ d3 ^ d4
    return (
        (p1 << 0) | (d1 << 1) | (p2 << 2) | (d2 << 3) |
        (p3 << 4) | (d3 << 5) | (p4 << 6) | (d4 << 7)
    )


def _build_ham84_table() -> Tuple[int, ...]:
    """Precompute 256-entry Hamming-8/4 decode table (-1 on 2-bit error)."""
    # Exact single-bit syndrome (C, B, A) -> bit index to flip (or -1 if parity bit)
    # A=P1^D1^D3^D4, B=P2^D1^D2^D4, C=P3^D1^D2^D3, D=all-bit XOR (all == 1 when valid)
    table = [-1] * 256
    for byte in range(256):
        p1 = (byte >> 0) & 1
        d1 = (byte >> 1) & 1
        p2 = (byte >> 2) & 1
        d2 = (byte >> 3) & 1
        p3 = (byte >> 4) & 1
        d3 = (byte >> 5) & 1
        p4 = (byte >> 6) & 1
        d4 = (byte >> 7) & 1
        a = p1 ^ d1 ^ d3 ^ d4
        b = p2 ^ d1 ^ d2 ^ d4
        c = p3 ^ d1 ^ d2 ^ d3
        d = p1 ^ d1 ^ p2 ^ d2 ^ p3 ^ d3 ^ p4 ^ d4
        if a and b and c and d:
            table[byte] = d1 | (d2 << 1) | (d3 << 2) | (d4 << 3)
        elif d == 0:
            # Single-bit error: correct data bit if syndrome points to D1..D4
            syn = (c << 2) | (b << 1) | a
            fixed = byte
            if syn == 0b000:
                fixed ^= (1 << 1)  # D1
            elif syn == 0b001:
                fixed ^= (1 << 3)  # D2
            elif syn == 0b010:
                fixed ^= (1 << 5)  # D3
            elif syn == 0b100:
                fixed ^= (1 << 7)  # D4
            # Otherwise error was in a parity bit (P1..P4); data bits are intact.
            fd1 = (fixed >> 1) & 1
            fd2 = (fixed >> 3) & 1
            fd3 = (fixed >> 5) & 1
            fd4 = (fixed >> 7) & 1
            table[byte] = fd1 | (fd2 << 1) | (fd3 << 2) | (fd4 << 3)
        else:
            # Double-bit error (D == 1 with at least one check failing)
            table[byte] = -1
    return tuple(table)


_HAM84_DECODE = _build_ham84_table()


def ham84_decode(byte: int) -> int:
    """Decode one Hamming-8/4 byte -> 0..15, or -1 on uncorrectable 2-bit error."""
    return _HAM84_DECODE[byte & 0xFF]


def odd_parity_encode(ch: int) -> int:
    """Encode 7-bit character/control code with odd parity in bit 7."""
    c = ch & 0x7F
    return c if (bin(c).count("1") & 1) else (c | 0x80)


def odd_parity_ok(byte: int) -> bool:
    """Return True iff byte has valid odd parity."""
    return bool(bin(byte & 0xFF).count("1") & 1)


def encode_mrag(magazine: int, row: int) -> Tuple[int, int]:
    """Encode Magazine (1..8) and Packet/Row Address (0..31) into 2 Hamming-8/4 bytes."""
    mag_bits = 0 if magazine == 8 else (magazine & 0x07)
    m0 = mag_bits | ((row & 1) << 3)
    m1 = (row >> 1) & 0x0F
    return ham84_encode(m0), ham84_encode(m1)


def build_header_packet(
    page: int,
    *,
    erase: bool = False,
    newsflash: bool = False,
    subtitle: bool = True,
    suppress_header: bool = True,
    inhibit_display: bool = False,
    serial: bool = False,
    national: int = 0,
    header_text: str = "",
) -> bytes:
    """Construct a valid 42-byte ETS 300 706 Packet 0 (Page Header)."""
    mag = page // 100
    tens = (page // 10) % 10
    units = page % 10
    mrag0, mrag1 = encode_mrag(mag, 0)
    h = [
        ham84_encode(units),
        ham84_encode(tens),
        ham84_encode(0),  # S1
        ham84_encode((1 << 3) if erase else 0),  # S2 + C4
        ham84_encode(0),  # S3
        ham84_encode(((1 << 2) if newsflash else 0) | ((1 << 3) if subtitle else 0)),  # S4 + C5 + C6
        ham84_encode(((1 << 0) if suppress_header else 0) | ((1 << 3) if inhibit_display else 0)),  # C7..C10
        ham84_encode(((1 << 0) if serial else 0) | ((national & 0x07) << 1)),  # C11..C14
    ]
    txt = header_text.ljust(32)[:32]
    body = [odd_parity_encode(ord(ch)) for ch in txt]
    return bytes([mrag0, mrag1] + h + body)


def build_row_packet(
    magazine: int,
    row: int,
    text: str = "",
    *,
    boxed: bool = True,
    color: int = 7,
    double_height: bool = False,
    raw_codes: Optional[Sequence[int]] = None,
) -> bytes:
    """Construct a valid 42-byte ETS 300 706 Packet 1..23 text row."""
    mrag0, mrag1 = encode_mrag(magazine, row)
    if raw_codes is not None:
        codes = list(raw_codes)[:40]
        while len(codes) < 40:
            codes.append(0x20)
    else:
        prefix: List[int] = []
        if double_height:
            prefix.append(0x0D)
        if boxed:
            prefix.extend([0x0B, 0x0B])
        if 0 <= color <= 7 and color != 7:
            prefix.append(color)
        suffix: List[int] = [0x0A, 0x0A] if boxed else []
        max_text = max(0, 40 - len(prefix) - len(suffix))
        mid = [ord(c) & 0x7F for c in text[:max_text]]
        codes = prefix + mid + suffix
        # Center inside the 40-column teletext row if space remains
        pad = 40 - len(codes)
        left_pad = pad // 2
        codes = ([0x20] * left_pad) + codes + ([0x20] * (pad - left_pad))
    return bytes([mrag0, mrag1] + [odd_parity_encode(c) for c in codes[:40]])


def packet_to_sysfs_words(pkt42: bytes) -> List[Tuple[int, int, int]]:
    """Convert a 42-byte WST packet into 21 (flag, b1, b2) FIFO words matching FPGA RTL."""
    if len(pkt42) != 42:
        raise ValueError(f"Expected 42-byte WST packet, got {len(pkt42)}")
    words: List[Tuple[int, int, int]] = []
    for k in range(21):
        flag = 1 if k == 0 else 0
        words.append((flag, pkt42[2 * k], pkt42[2 * k + 1]))
    return words


def _wrap_row_cells(cells: List[Tuple[int, str]], width: int = TTX_COLS) -> List[List[Tuple[int, str]]]:
    """Trim and word-wrap a single colored row into <= width-column lines."""
    # Trim leading/trailing spaces
    lo = 0
    while lo < len(cells) and cells[lo][1] == " ":
        lo += 1
    hi = len(cells)
    while hi > lo and cells[hi - 1][1] == " ":
        hi -= 1
    trimmed = cells[lo:hi]
    if not trimmed:
        return []
    if len(trimmed) <= width:
        return [trimmed]

    out: List[List[Tuple[int, str]]] = []
    pos = 0
    n = len(trimmed)
    while pos < n:
        while pos < n and trimmed[pos][1] == " ":
            pos += 1
        if pos >= n:
            break
        if n - pos <= width:
            out.append(trimmed[pos:n])
            break
        # Prefer breaking on a space within the last half of the line
        split = -1
        for idx in range(pos + width, pos, -1):
            if idx < n and trimmed[idx][1] == " ":
                split = idx
                break
        if split <= pos:
            split = pos + width
        chunk = trimmed[pos:split]
        while chunk and chunk[-1][1] == " ":
            chunk = chunk[:-1]
        if chunk:
            out.append(chunk)
        pos = split
    return out


class TeletextDecoder:
    """Stateful ETS 300 706 WST Teletext subtitle decoder with 4x32 OSD output."""

    def __init__(self, mode: str = "off", stale_timeout_s: float = 12.0):
        self.stale_timeout_s = stale_timeout_s
        self.mode = "off"
        self._pkt_buf: List[int] = []
        # Current magazine -> active receiving page number (or None for hex/fill pages)
        self._mag_page: Dict[int, Optional[int]] = {}
        self._mag_national: Dict[int, int] = {}
        self._mag_is_subtitle: Dict[int, bool] = {}
        self._serial_mode = False
        self._serial_page: Optional[int] = None
        # Discovered subtitle pages (headers with C6=1)
        self.subtitle_pages: Set[int] = set()
        # Active displayed rows for the selected target page:
        # _displayed_rows: extracted (boxed/unboxed) cells for rendering;
        # _raw_rows: full 40-col decoded cells for 1:1 column parity-error preservation.
        self._displayed_rows: Dict[int, List[Tuple[int, str]]] = {}
        self._raw_rows: Dict[int, List[Tuple[int, str]]] = {}
        self._double_height_rows: Set[int] = set()
        self.active_page: Optional[int] = None
        self.present = False
        self.last_activity = 0.0
        self.packets_decoded = 0
        self.set_mode(mode)

    def set_mode(self, mode: str) -> None:
        if mode not in TTX_MODES:
            raise ValueError(f"Unknown Teletext mode: {mode}")
        if mode != self.mode:
            self.mode = mode
            self.reset()

    def reset(self) -> None:
        self._pkt_buf = []
        self._mag_page.clear()
        self._mag_national.clear()
        self._mag_is_subtitle.clear()
        self._serial_mode = False
        self._serial_page = None
        self.subtitle_pages.clear()
        self._displayed_rows.clear()
        self._raw_rows.clear()
        self._double_height_rows.clear()
        self.active_page = None
        self.last_activity = 0.0

    def _target_page(self) -> Optional[int]:
        if self.mode == "off":
            return None
        if self.mode == "auto":
            if 888 in self.subtitle_pages:
                return 888
            if self.subtitle_pages:
                return sorted(self.subtitle_pages)[0]
            return None
        return int(self.mode)

    def _decode_row_bytes(
        self,
        payload: Sequence[int],
        national: int,
        prev_raw: Optional[List[Tuple[int, str]]],
    ) -> Tuple[List[Tuple[int, str]], List[Tuple[int, str]], bool]:
        """Decode 40 odd-parity bytes -> `(display_cells, raw40_cells, double_height)`."""
        nat_map = _NAT_CHAR_MAP.get(national & 0x07, {})
        color = WHITE
        in_box = False
        has_box = False
        double_height = False
        mosaic = False
        boxed_cells: List[Tuple[int, str]] = []
        all_cells: List[Tuple[int, str]] = []

        for idx, raw_b in enumerate(payload):
            if not odd_parity_ok(raw_b):
                fallback = prev_raw[idx] if (prev_raw is not None and idx < len(prev_raw)) else (color, " ")
                all_cells.append(fallback)
                if in_box:
                    boxed_cells.append(fallback)
                continue
            code = raw_b & 0x7F
            if code < 0x20:
                # Spacing control attribute: occupies 1 column as space, updates state for subsequent cols
                all_cells.append((color, " "))
                if in_box and code != 0x0A:
                    boxed_cells.append((color, " "))
                if 0x00 <= code <= 0x07:
                    mosaic = False
                    color = _WST_COLOR_MAP[code]
                elif 0x10 <= code <= 0x17:
                    mosaic = True
                elif code == 0x0B:  # Start Box
                    has_box = True
                    in_box = True
                elif code == 0x0A:  # End Box
                    in_box = False
                elif code == 0x0C:  # Normal Height
                    double_height = False
                elif code == 0x0D:  # Double Height
                    double_height = True
            else:
                if mosaic:
                    ch = " "
                else:
                    ch = nat_map.get(code, chr(code) if 0x20 <= code <= 0x7E else " ")
                cell = (color, ch)
                all_cells.append(cell)
                if in_box:
                    boxed_cells.append(cell)

        return (boxed_cells if has_box else all_cells), all_cells, double_height

    def feed_packet(self, pkt42: Sequence[int], now: Optional[float] = None) -> bool:
        """Process one complete 42-byte WST packet. Returns True if displayed OSD may have changed."""
        if len(pkt42) != 42:
            return False
        m0 = ham84_decode(pkt42[0])
        m1 = ham84_decode(pkt42[1])
        if m0 < 0 or m1 < 0:
            return False

        ts = time.monotonic() if now is None else now
        self.present = True
        self.packets_decoded += 1

        mag = m0 & 0x07
        if mag == 0:
            mag = 8
        row = ((m0 >> 3) & 1) | (m1 << 1)

        if row == 0:
            # Packet 0: Page Header
            h = [ham84_decode(pkt42[2 + i]) for i in range(8)]
            if any(v < 0 for v in h):
                return False
            units, tens = h[0], h[1]
            c4_erase = bool((h[3] >> 3) & 1)
            c6_subtitle = bool((h[5] >> 3) & 1)
            c10_inhibit = bool((h[6] >> 3) & 1)
            c11_serial = bool((h[7] >> 0) & 1)
            national = (h[7] >> 1) & 0x07

            if tens <= 9 and units <= 9:
                page_num: Optional[int] = mag * 100 + tens * 10 + units
            else:
                page_num = None  # Time-filling (xFF) or non-decimal system page

            self._serial_mode = c11_serial
            if c11_serial:
                self._mag_page.clear()
                self._serial_page = page_num
            self._mag_page[mag] = page_num
            self._mag_national[mag] = national
            self._mag_is_subtitle[mag] = c6_subtitle

            if c6_subtitle and page_num is not None:
                self.subtitle_pages.add(page_num)

            target = self._target_page()
            self.active_page = target
            if target is not None and page_num == target:
                self.last_activity = ts
                if c4_erase or c10_inhibit:
                    had = bool(self._displayed_rows)
                    self._displayed_rows.clear()
                    self._raw_rows.clear()
                    self._double_height_rows.clear()
                    return had
            return False

        # Packets 1..23: Displayable rows
        if not (1 <= row <= 23):
            return False
        if self.mode == "off":
            return False

        cur_page = self._serial_page if self._serial_mode else self._mag_page.get(mag)
        target = self._target_page()
        self.active_page = target
        if target is None or cur_page != target:
            return False

        # Skip bottom-half spacer row immediately following a Double-Height row if blank
        prev_raw = self._raw_rows.get(row)
        nat = self._mag_national.get(mag, 0)
        cells, raw40, is_dh = self._decode_row_bytes(pkt42[2:42], nat, prev_raw)
        has_text = any(ch != " " for _, ch in cells)
        self.last_activity = ts

        if (row - 1) in self._double_height_rows and not has_text:
            return False

        if has_text:
            self._displayed_rows[row] = cells
            self._raw_rows[row] = raw40
            if is_dh:
                self._double_height_rows.add(row)
            else:
                self._double_height_rows.discard(row)
            return True
        else:
            if row in self._displayed_rows:
                del self._displayed_rows[row]
                self._raw_rows.pop(row, None)
                self._double_height_rows.discard(row)
                return True
            return False

    def feed_word(self, is_start: int, b1: int, b2: int, now: Optional[float] = None) -> bool:
        """Process one 17-bit FIFO word `(is_start, b1, b2)` from `video_cc` sysfs."""
        if is_start:
            self._pkt_buf = [b1 & 0xFF, b2 & 0xFF]
            return False
        if not self._pkt_buf:
            return False
        self._pkt_buf.append(b1 & 0xFF)
        self._pkt_buf.append(b2 & 0xFF)
        if len(self._pkt_buf) == 42:
            pkt = self._pkt_buf
            self._pkt_buf = []
            return self.feed_packet(pkt, now=now)
        if len(self._pkt_buf) > 42:
            self._pkt_buf = []
        return False

    def tick(self, present: bool, now: Optional[float] = None) -> bool:
        """Update presence and auto-clear stale subtitles. Returns True if cleared."""
        ts = time.monotonic() if now is None else now
        self.present = bool(present)
        if self.last_activity > 0.0 and (ts - self.last_activity) >= self.stale_timeout_s:
            had = bool(self._displayed_rows)
            self._displayed_rows.clear()
            self._raw_rows.clear()
            self._double_height_rows.clear()
            self.last_activity = 0.0
            return had
        return False

    def _wrapped_visible_rows(self) -> List[List[Tuple[int, str]]]:
        lines: List[List[Tuple[int, str]]] = []
        for r in sorted(self._displayed_rows):
            lines.extend(_wrap_row_cells(self._displayed_rows[r], TTX_COLS))
        return lines[-TTX_ROWS:]

    def displayed_lines(self) -> List[str]:
        """Return currently displayed subtitle strings (for API/UI preview)."""
        return ["".join(ch for _, ch in row).strip() for row in self._wrapped_visible_rows()]

    def render_osd_payload(self) -> str:
        """Encode bottom-aligned, horizontally centered 4x32 subtitles for `video_cc_cells`."""
        visible = self._wrapped_visible_rows()
        pad_top = TTX_ROWS - len(visible)
        grid: List[Optional[List[Tuple[int, str]]]] = [None] * pad_top + list(visible)

        out_lines: List[str] = []
        for row in grid:
            if not row:
                out_lines.append("")
                continue
            row = row[:TTX_COLS]
            left = (TTX_COLS - len(row)) // 2
            padded: List[Tuple[int, str]] = (
                [(WHITE, " ")] * left
                + list(row)
                + [(WHITE, " ")] * (TTX_COLS - left - len(row))
            )
            p_lo = max(0, left - 1)
            p_hi = min(TTX_COLS - 1, left + len(row))
            parts: List[str] = []
            for c in range(TTX_COLS):
                color, ch = padded[c]
                bg = 4 if (p_lo <= c <= p_hi) else 0
                code = ord(ch) if (len(ch) == 1 and 0x20 <= ord(ch) <= 0x7F) else 0x20
                parts.append(chr(ord("0") + bg + (color & 3)))
                parts.append(chr(code))
            out_lines.append("".join(parts))
        return "\n".join(out_lines) + "\n"
