"""IEC 60857 Philips LaserDisc VBI metadata parser (lines 16, 17, 18 across both fields).

Reads raw hex lines from `/sys/class/misc/endgame-audio-return/device/vbi`:
  `<seq:4x> <valid_mask:2x> <f0_16:6x> <f0_17:6x> <f0_18:6x> <f1_16:6x> <f1_17:6x> <f1_18:6x>`
and decodes CAV frame numbers, CLV HH:MM:SS.FF timecode, chapter numbers,
CX noise reduction flag, disc size/side, analog sound mode, and lead-in/out.
"""
from __future__ import annotations

from typing import Any, Dict, Optional, Sequence

SOUND_MODES = {
    0: "Stereo",
    1: "Mono",
    3: "Bilingual",
    4: "Stereo + Stereo",
    5: "Stereo + Bilingual",
    6: "Cross-Channel Stereo",
    7: "Bilingual + Bilingual",
    8: "Mono (Dump)",
    9: "Mono (Dump)",
    11: "Mono (Dump)",
    12: "Stereo (Dump)",
    13: "Stereo (Dump)",
    14: "Bilingual (Dump)",
    15: "Bilingual (Dump)",
}


def _decode_bcd(val: int, digits: int) -> Optional[int]:
    out = 0
    mult = 1
    for _ in range(digits):
        d = val & 0xF
        if d > 9:
            return None
        out += d * mult
        mult *= 10
        val >>= 4
    return out


def _status_parity_ok(x4: int, x5: int) -> bool:
    x41, x42, x43, x44 = (x4 >> 3) & 1, (x4 >> 2) & 1, (x4 >> 1) & 1, x4 & 1
    x51, x52, x53 = (x5 >> 3) & 1, (x5 >> 2) & 1, (x5 >> 1) & 1
    return (((x41 + x42 + x44) & 1) == x51 and
            ((x41 + x43 + x44) & 1) == x52 and
            ((x42 + x43 + x44) & 1) == x53)


def decode_vbi_field(l16: int, l17: int, l18: int) -> Dict[str, Any]:
    res: Dict[str, Any] = {
        "disc_type": None,
        "cav_frame": None,
        "chapter": None,
        "clv_hr": None,
        "clv_min": None,
        "clv_sec": None,
        "clv_pic": None,
        "cx": None,
        "size_in": None,
        "side": None,
        "sound_mode": None,
        "lead_in": False,
        "lead_out": False,
        "pic_stop": False,
    }

    # 10.1.1 / 10.1.2 Lead-in & Lead-out
    if l17 == 0x88FFFF or l18 == 0x88FFFF:
        res["lead_in"] = True
    if l17 == 0x80EEEE or l18 == 0x80EEEE:
        res["lead_out"] = True

    # 10.1.3 CAV picture number (0..79999) on lines 17 & 18
    for w in (l17, l18):
        if (w & 0xF00000) == 0xF00000 and (w & 0x00FF00) != 0x00DD00:
            pic = _decode_bcd(w & 0x07FFFF, 5)
            if pic is not None:
                res["cav_frame"] = pic
                res["disc_type"] = "CAV"

    # 10.1.4 Picture stop code
    if l16 == 0x82CFFF or l17 == 0x82CFFF:
        res["disc_type"] = "CAV"
        res["pic_stop"] = True

    # 10.1.5 Chapter number (0..79) on lines 17 & 18
    for w in (l17, l18):
        if (w & 0xF00FFF) == 0x800DDD:
            ch = _decode_bcd((w & 0x07F000) >> 12, 2)
            if ch is not None:
                res["chapter"] = ch

    # 10.1.6 CLV programme timecode (hour + minute) on lines 17 & 18
    for w in (l17, l18):
        if (w & 0xF0FF00) == 0xF0DD00:
            hr = _decode_bcd((w & 0x0F0000) >> 16, 1)
            mn = _decode_bcd(w & 0x0000FF, 2)
            if hr is not None and mn is not None and mn < 60:
                res["clv_hr"] = hr
                res["clv_min"] = mn
                res["disc_type"] = "CLV"

    # 10.1.7 CLV code
    if l17 == 0x87FFFF or l18 == 0x87FFFF:
        res["disc_type"] = "CLV"

    # 10.1.8 Programme status code on line 16
    if (l16 & 0xFFF000) in (0x8DC000, 0x8BA000):
        res["cx"] = (l16 & 0x0FF000) == 0x0DC000
        x3 = (l16 >> 8) & 0xF
        x4 = (l16 >> 4) & 0xF
        x5 = l16 & 0xF
        res["size_in"] = 8 if (x3 & 0x8) else 12
        res["side"] = 2 if (x3 & 0x4) else 1
        if _status_parity_ok(x4, x5):
            audio_status = (((x4 >> 3) & 1) << 3) | ((x3 & 1) << 2) | (x4 & 3)
            res["sound_mode"] = SOUND_MODES.get(audio_status)
        else:
            # IEC Amendment 2 audio status in x4
            am2_map = {0: "Stereo", 1: "Mono", 3: "Bilingual", 8: "Mono (Dump)"}
            res["sound_mode"] = am2_map.get(x4)

    # 10.1.10 CLV picture number (seconds + picture 0..29) on line 16
    if (l16 & 0xF0F000) == 0x80E000:
        x1 = (l16 >> 16) & 0xF
        sec_lo = _decode_bcd((l16 >> 8) & 0xF, 1)
        pic_no = _decode_bcd(l16 & 0xFF, 2)
        if x1 >= 0xA and sec_lo is not None and pic_no is not None and pic_no < 30:
            sec = 10 * (x1 - 0xA) + sec_lo
            if sec < 60:
                res["clv_sec"] = sec
                res["clv_pic"] = pic_no
                res["disc_type"] = "CLV"
                res["cav_frame"] = None

    return res


def decode_vbi_frame(words: Sequence[int], valid_mask: int, seq: int = 0) -> Dict[str, Any]:
    """Combine both fields (6 raw 24-bit words) into one structured disc metadata dict."""
    if len(words) != 6:
        raise ValueError("Expected 6 VBI words")
    masked = [words[i] if (valid_mask & (1 << i)) else 0 for i in range(6)]
    f0 = decode_vbi_field(masked[0], masked[1], masked[2])
    f1 = decode_vbi_field(masked[3], masked[4], masked[5])

    out: Dict[str, Any] = {"present": valid_mask != 0, "seq": seq, "valid_mask": valid_mask}
    for key in ("disc_type", "cav_frame", "chapter", "clv_hr", "clv_min",
                "clv_sec", "clv_pic", "cx", "size_in", "side", "sound_mode"):
        out[key] = f0[key] if f0[key] is not None else f1[key]
    for key in ("lead_in", "lead_out", "pic_stop"):
        out[key] = bool(f0[key] or f1[key])

    # Format human-readable timecode / frame and summary
    if out["disc_type"] == "CLV" and out["clv_hr"] is not None and out["clv_min"] is not None:
        if out["clv_sec"] is not None and out["clv_pic"] is not None:
            out["timecode"] = f"{out['clv_hr']:02d}:{out['clv_min']:02d}:{out['clv_sec']:02d}.{out['clv_pic']:02d}"
        else:
            out["timecode"] = f"{out['clv_hr']:02d}:{out['clv_min']:02d}"
    else:
        out["timecode"] = None

    parts = []
    if out["lead_in"]:
        parts.append("Lead-in")
    elif out["lead_out"]:
        parts.append("Lead-out")
    if out["disc_type"]:
        parts.append(out["disc_type"])
    if out["cav_frame"] is not None:
        parts.append(f"Frame {out['cav_frame']:05d}")
    elif out["timecode"]:
        parts.append(out["timecode"])
    if out["chapter"] is not None:
        parts.append(f"Ch {out['chapter']:02d}")
    if out["cx"] is not None:
        parts.append("CX On" if out["cx"] else "CX Off")
    if out["sound_mode"]:
        parts.append(out["sound_mode"])
    if out["size_in"] and out["side"]:
        parts.append(f'{out["size_in"]}" Side {out["side"]}')
    out["summary"] = " · ".join(parts) if parts else ("VBI signal detected" if out["present"] else "No VBI detected")
    out["raw"] = [f"{w:06X}" for w in masked]
    return out


def parse_vbi_sysfs(text: str) -> Optional[Dict[str, Any]]:
    try:
        parts = text.strip().split()
        if len(parts) != 8:
            return None
        seq = int(parts[0], 16)
        mask = int(parts[1], 16)
        words = [int(x, 16) for x in parts[2:8]]
        return decode_vbi_frame(words, mask, seq)
    except ValueError:
        return None


WSS_ASPECT_MODES = {
    0: "4:3",
    1: "16:9_squeeze",
    2: "4:3_letterbox",
    3: "reserved",
}

WSS_CGMS_MODES = {
    0: "Copy Freely",
    1: "Reserved",
    2: "Copy Once",
    3: "Copy Never",
}


PAL_WSS_ASPECT_MODES = {
    0x8: ("4:3", "4:3 Full Format", False, False),
    0x1: ("14:9_letterbox", "14:9 Letterbox", False, True),
    0x2: ("14:9_letterbox_top", "14:9 Letterbox Top", False, True),
    0xB: ("16:9_letterbox", "16:9 Letterbox", False, True),
    0x4: ("16:9_letterbox_top", "16:9 Letterbox Top", False, True),
    0xD: ("gt16:9_letterbox", ">16:9 Letterbox", False, True),
    0xE: ("14:9_full", "14:9 Full Format", False, False),
    0x7: ("16:9_squeeze", "16:9 Anamorphic (WSS)", True, False),
}


def decode_wss_word(data14: int, valid: bool = True, seq: int = 0, *, pal: bool = False) -> Dict[str, Any]:
    """Decode NTSC Line 20 (IEC 61880 / CGMS-A) or PAL Line 23 (ITU-R BT.1119) 14-bit WSS payload."""
    if not valid:
        return {
            "valid": False,
            "seq": seq,
            "raw": 0,
            "standard": "pal_line23" if pal else "ntsc_line20",
            "aspect": None,
            "is_squeeze": False,
            "is_letterbox": False,
            "cgms": None,
            "aps": 0,
            "summary": "None",
        }
    if pal:
        g1 = data14 & 0xF
        aspect, label, is_squeeze, is_letterbox = PAL_WSS_ASPECT_MODES.get(
            g1, ("reserved", "Unknown", False, False)
        )
        film_mode = bool((data14 >> 4) & 1)
        teletext_sub = bool((data14 >> 8) & 1)
        surround = bool((data14 >> 11) & 1)
        copyright_bit = bool((data14 >> 12) & 1)
        copy_restricted = bool((data14 >> 13) & 1)
        cgms = "Copy Restricted" if copy_restricted else ("Copyright" if copyright_bit else "Copy Freely")
        parts = [label]
        if film_mode:
            parts.append("Film")
        if teletext_sub:
            parts.append("Teletext Sub")
        if surround:
            parts.append("Surround")
        if copy_restricted:
            parts.append("Copy Restricted")
        return {
            "valid": True,
            "seq": seq,
            "raw": data14 & 0x3FFF,
            "standard": "pal_line23",
            "aspect": aspect,
            "is_squeeze": is_squeeze,
            "is_letterbox": is_letterbox,
            "film_mode": film_mode,
            "teletext_sub": teletext_sub,
            "surround": surround,
            "cgms": cgms,
            "aps": 0,
            "summary": " · ".join(parts),
        }
    word_a = data14 & 0x3
    word_b = (data14 >> 2) & 0xF
    word_c = (data14 >> 6) & 0xFF
    aspect = WSS_ASPECT_MODES.get(word_a, "reserved")
    # Word C bits B6..B7 = CGMS-A copy control, B8..B9 = APS (Macrovision)
    cgms = WSS_CGMS_MODES.get(word_c & 0x3, "Unknown") if word_b == 0 else None
    aps = (word_c >> 2) & 0x3 if word_b == 0 else 0
    label = {
        "4:3": "4:3",
        "16:9_squeeze": "16:9 Squeeze LD",
        "4:3_letterbox": "4:3 Letterbox",
    }.get(aspect, "Unknown")
    parts = [label]
    if cgms and cgms != "Copy Freely":
        parts.append(cgms)
    return {
        "valid": True,
        "seq": seq,
        "raw": data14 & 0x3FFF,
        "standard": "ntsc_line20",
        "aspect": aspect,
        "is_squeeze": aspect == "16:9_squeeze",
        "is_letterbox": aspect == "4:3_letterbox",
        "cgms": cgms,
        "aps": aps,
        "summary": " · ".join(parts),
    }


def parse_wss_sysfs(text: str, *, pal: bool = False) -> Optional[Dict[str, Any]]:
    """Parse `/sys/.../video_wss` (`<valid> <seq> <data_hex>`)."""
    try:
        parts = text.strip().split()
        if len(parts) != 3:
            return None
        valid = bool(int(parts[0], 10))
        seq = int(parts[1], 10)
        data14 = int(parts[2], 16)
        return decode_wss_word(data14, valid=valid, seq=seq, pal=pal)
    except ValueError:
        return None
