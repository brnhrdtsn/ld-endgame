"""Format live VBI, deinterlacer, audio, and picture status into the FPGA text OSD grid.

Target hardware: video_text_osd.sv via /sys/class/misc/endgame-audio-return/device/video_osd_cells.
Grid size: 4 rows x 60 columns. Each cell encodes as two ASCII bytes:
  attr = chr(ord('0') + (bg_en << 2) + color)   # color: 0=white, 1=green, 2=amber, 3=cyan
  ch   = printable ASCII 0x20..0x7f
Omitted trailing columns and rows are cleared to transparent spaces by the kernel driver.
"""
from __future__ import annotations

from typing import Any, Dict, List, Optional, Sequence, Tuple

OSD_ROWS = 4
OSD_COLS = 60
IDLE_SUB_COLS = 20

WHITE = 0
GREEN = 1
AMBER = 2
CYAN = 3


def _sanitize_ascii(text: str) -> str:
    return "".join(ch if 0x20 <= ord(ch) <= 0x7F else " " for ch in text)


def _append_seg(cells: List[Tuple[int, str]], text: str, color: int) -> None:
    clean = _sanitize_ascii(text)
    for ch in clean:
        if len(cells) >= OSD_COLS - 1:
            break
        cells.append((color, ch))


def _format_audio(status: Optional[Dict[str, Any]]) -> Tuple[str, int]:
    if not status:
        return ("AUDIO --", WHITE)
    sel = status.get("selected")
    if sel == "digital":
        return ("DIGITAL PCM", CYAN)
    if sel == "analog":
        return ("ANALOG FM", CYAN)
    if sel == "ac3":
        out = "5.1" if status.get("ac3_output") == "bitstream" else "2.0"
        return (f"AC-3 {out}", CYAN)
    if sel == "dts":
        out = "5.1" if status.get("dts_output") == "bitstream" else "2.0"
        return (f"DTS {out}", CYAN)
    return ("AUDIO IDLE", WHITE)


def format_osd_rows(
    vbi: Optional[Dict[str, Any]],
    deint: Optional[Dict[str, Any]],
    status: Optional[Dict[str, Any]],
    dnr: Optional[Dict[str, Any]],
    cti: Optional[Dict[str, Any]],
    doc: Optional[Dict[str, Any]] = None,
) -> List[List[Tuple[int, str]]]:
    """Return 2 formatted OSD rows as lists of (color, char) tuples (padded to equal pill width)."""
    # Row 0: Disc / VBI metadata
    r0: List[Tuple[int, str]] = [(WHITE, " ")]
    if vbi and vbi.get("present"):
        if vbi.get("lead_in"):
            _append_seg(r0, "LEAD-IN", AMBER)
        elif vbi.get("lead_out"):
            _append_seg(r0, "LEAD-OUT", AMBER)
        elif vbi.get("disc_type") == "CAV" and vbi.get("cav_frame") is not None:
            _append_seg(r0, "CAV ", CYAN)
            _append_seg(r0, f"{vbi['cav_frame']:05d}", WHITE)
        elif vbi.get("disc_type") == "CLV" and vbi.get("timecode"):
            _append_seg(r0, "CLV ", CYAN)
            _append_seg(r0, str(vbi["timecode"]), WHITE)
        elif vbi.get("disc_type"):
            _append_seg(r0, str(vbi["disc_type"]), CYAN)
        else:
            _append_seg(r0, "VBI", CYAN)

        if vbi.get("chapter") is not None:
            _append_seg(r0, "  CH ", CYAN)
            _append_seg(r0, f"{vbi['chapter']:02d}", WHITE)
        if vbi.get("side") is not None:
            _append_seg(r0, "  SIDE ", CYAN)
            _append_seg(r0, str(vbi["side"]), WHITE)
        if vbi.get("cx") is True:
            _append_seg(r0, "  CX", GREEN)
        elif vbi.get("cx") is False:
            _append_seg(r0, "  CX OFF", WHITE)
        if vbi.get("pic_stop"):
            _append_seg(r0, "  STOP", AMBER)
    else:
        _append_seg(r0, "NO VBI", WHITE if not (deint and deint.get("active")) else AMBER)

    if doc is not None:
        dm = int(doc.get("applied", doc.get("requested", 1)))
        if dm == 0:
            _append_seg(r0, "  DOC:OFF", AMBER)
        elif dm == 2:
            _append_seg(r0, "  DOC:HVY", AMBER)
        else:
            _append_seg(r0, "  DOC:NRM", GREEN)

    # Row 1: Deinterlacer + Audio + DNR summary
    r1: List[Tuple[int, str]] = [(WHITE, " ")]
    if not deint or not deint.get("active"):
        _append_seg(r1, "IDLE", WHITE)
    elif deint.get("mode") == "480i":
        _append_seg(r1, "480i RAW", GREEN)
    elif deint.get("mode") == "576i":
        _append_seg(r1, "576i RAW", GREEN)
    elif deint.get("mode") == "ivtc":
        _append_seg(r1, "IVTC", GREEN)
        fb = int(deint.get("bwdif_fallbacks", 0))
        _append_seg(r1, f" {fb} FB", WHITE if fb == 0 else AMBER)
    else:
        _append_seg(r1, "BWDIF", AMBER)
        fb = int(deint.get("bwdif_fallbacks", 0))
        _append_seg(r1, f" {fb} FB", WHITE)

    _append_seg(r1, " | ", CYAN)
    aud_txt, aud_col = _format_audio(status)
    _append_seg(r1, aud_txt, aud_col)

    if dnr is not None:
        _append_seg(r1, " | ", CYAN)
        y_m = dnr.get("y_applied", dnr.get("y_requested", 0))
        c_m = dnr.get("c_applied", dnr.get("c_requested", 0))
        dh_m = dnr.get("dehalo_applied", dnr.get("dehalo_requested", 0))
        cti_m = cti.get("applied", cti.get("requested", 0)) if cti is not None else 0
        _append_seg(r1, "DNR ", CYAN)
        _append_seg(r1, f"Y{y_m} C{c_m} DH{dh_m} CTI{cti_m}", WHITE)
        if dnr.get("ire0_applied", dnr.get("ire0_requested", 0)):
            _append_seg(r1, " 0IRE", CYAN)
        if dnr.get("rf_mtf_applied", dnr.get("rf_mtf_requested", 0)):
            _append_seg(r1, " OUT", CYAN)

    # Add right padding space and equalize pill width across both rows
    r0.append((WHITE, " "))
    r1.append((WHITE, " "))
    width = min(OSD_COLS, max(len(r0), len(r1)))
    while len(r0) < width:
        r0.append((WHITE, " "))
    while len(r1) < width:
        r1.append((WHITE, " "))
    return [r0[:OSD_COLS], r1[:OSD_COLS]]


def format_idle_subtitle(web_address: Optional[str]) -> List[Tuple[int, str]]:
    """Return the 20-column right-aligned idle subtitle row (Row 3 in video_text_osd)."""
    if web_address:
        clean = _sanitize_ascii(web_address).strip()
        color = CYAN
    else:
        clean = "Waiting for IP..."
        color = AMBER
    if len(clean) > IDLE_SUB_COLS:
        clean = clean[:IDLE_SUB_COLS]
    padded = clean.rjust(IDLE_SUB_COLS)
    return [(color, ch) for ch in padded]


def encode_osd_cells(
    rows: Sequence[Sequence[Tuple[int, str]]],
    bg_en: bool = True,
    row_bg_en: Optional[Sequence[bool]] = None,
) -> str:
    """Encode formatted rows into the sysfs video_osd_cells ASCII-pair payload."""
    lines: List[str] = []
    for idx, row in enumerate(list(rows)[:OSD_ROWS]):
        use_bg = row_bg_en[idx] if (row_bg_en is not None and idx < len(row_bg_en)) else bg_en
        bg_bit = 4 if use_bg else 0
        parts: List[str] = []
        for color, ch in list(row)[:OSD_COLS]:
            c = color & 3
            code = ord(ch) if (len(ch) == 1 and 0x20 <= ord(ch) <= 0x7F) else 0x20
            parts.append(chr(ord("0") + bg_bit + c))
            parts.append(chr(code))
        lines.append("".join(parts))
    return "\n".join(lines) + "\n"


def format_notice_row(notice: Optional[str]) -> List[Tuple[int, str]]:
    """Return an optional Row 2 status banner (e.g. Auto NTSC/PAL switch toast)."""
    if not notice:
        return []
    clean = _sanitize_ascii(str(notice)).strip()
    if not clean:
        return []
    row: List[Tuple[int, str]] = [(CYAN, " ")]
    _append_seg(row, clean, CYAN)
    row.append((CYAN, " "))
    return row[:OSD_COLS]


def render_osd_payload(
    vbi: Optional[Dict[str, Any]],
    deint: Optional[Dict[str, Any]],
    status: Optional[Dict[str, Any]],
    dnr: Optional[Dict[str, Any]],
    cti: Optional[Dict[str, Any]],
    web_address: Optional[str] = None,
    doc: Optional[Dict[str, Any]] = None,
    notice: Optional[str] = None,
) -> str:
    """Build the complete 4-row video_osd_cells sysfs payload (rows 0..2 status, row 3 idle IP)."""
    status_rows = format_osd_rows(vbi, deint, status, dnr, cti, doc=doc)
    notice_row = format_notice_row(notice)
    idle_row = format_idle_subtitle(web_address)
    return encode_osd_cells(
        [status_rows[0], status_rows[1], notice_row, idle_row],
        row_bg_en=(True, True, bool(notice_row), False),
    )
