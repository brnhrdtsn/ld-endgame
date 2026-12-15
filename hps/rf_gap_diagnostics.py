"""Failure-only inspection of the indexed DMA record rejected by the packer."""
import struct
import zlib


def rejected_record(encoder, data, prefix_length, slot_offset, slot_bytes):
    state = encoder.state
    raw = bytes(state.tail[:prefix_length]) + bytes(data)
    result = {"expected_sequence": state.sequence, "expected_index": state.samples,
              "absolute_expected_index": encoder.origin + state.samples}
    for kind in (1, 2):
        key = struct.pack("<3Q", 0x4c44524600010000 | kind, state.session, state.sequence)
        start = raw.find(key)
        if start < 0 or len(raw) - start < 48:
            continue
        offset = slot_offset + start - prefix_length
        index, count, flags = struct.unpack_from("<3Q", raw, start + 24)
        result.update(kind=kind, descriptor=offset // slot_bytes + 1,
                      offset_in_descriptor=offset % slot_bytes, index=index, count=count,
                      flags=flags, absolute_index=encoder.origin + index)
        if (kind == 1 and 0 < count <= 512) or (kind == 2 and count == 0):
            trailer = start + 48 + ((count + 3) // 4) * 8
            if trailer + 8 <= len(raw):
                result["crc_valid"] = (struct.unpack_from("<Q", raw, trailer)[0]
                                       == zlib.crc32(raw[start:trailer]))
                if kind == 1 and result["crc_valid"] and not flags and index > state.samples:
                    result["missing_samples"] = index - state.samples
        break
    return result
