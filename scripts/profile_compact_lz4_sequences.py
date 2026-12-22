"""Profile items-only LZ4 frames in the nested Compact benchmark.

Requires plain MRK4 marks with pk in slot zero and items in the remaining
slots. Each items interval must be exactly one compressed frame. Checks
geometry and LZ4 sequence lengths without validating frame checksums.
"""
import argparse
from collections import Counter
import json
from pathlib import Path
import struct


def sequences(payload, expected):
    i = out = 0

    def length(n):
        nonlocal i
        if n == 15:
            while True:
                if i >= len(payload):
                    raise ValueError("truncated length")
                b = payload[i]
                i += 1
                n += b
                if b != 255:
                    break
        return n

    while i < len(payload):
        start = i
        token = payload[i]
        i += 1
        literals = length(token >> 4)
        if i + literals > len(payload):
            raise ValueError("truncated literals")
        i += literals
        before = out
        out += literals
        if out > expected:
            raise ValueError("literal overflow")
        if i == len(payload):
            yield token, literals, 0, 0, start, before
            break
        if i + 2 > len(payload):
            raise ValueError("truncated distance")
        distance = payload[i] | payload[i + 1] << 8
        i += 2
        if not 0 < distance <= out:
            raise ValueError("invalid distance")
        match = length(token & 15) + 4
        out += match
        if out > expected:
            raise ValueError("match overflow")
        yield token, literals, distance, match, start, before
    if out != expected:
        raise ValueError("decoded size mismatch")


def count_match_width(counts, distance, match):
    if distance >= 16 and match >= 19:
        # A final 9..15 byte remainder also permits a 16-byte store.
        counts["padded16_matches"] += 1
        counts["padded16_stores"] += (match + 7) // 16
    if match < 16:
        return
    distance_class = "lt8" if distance < 8 else "8_15" if distance < 16 else "ge16"
    counts[f"long16_{distance_class}_matches"] += 1
    counts[f"long16_{distance_class}_bytes"] += match
    counts[f"long16_{distance_class}_overlap_matches"] += distance < match
    if distance >= 16:
        # Each full 16-byte load follows the preceding store. Whole-match
        # overlap is safe when the distance is at least the chunk width.
        counts["long16_safe_full16_chunks"] += match // 16
        length_class = "16_31" if match < 32 else "32_63" if match < 64 else "ge64"
        counts[f"long16_ge16_length_{length_class}"] += 1


def profile(data, marks, records):
    grid = marks.read_bytes()
    if records < 2 or len(grid) % records:
        raise ValueError("invalid record count")
    width = len(grid) // records
    if width < 40 or (width - 8) % 16:
        raise ValueError("invalid record width")
    coordinates = []
    for i in range(records):
        slots = [struct.unpack_from("<QQ", grid, i * width + j)
                 for j in range(0, width - 8, 16)]
        if slots[0][1] or slots[1][1]:
            raise ValueError("pk and items must begin at frame boundaries")
        if any(frame != slots[1][0] for frame, _ in slots[1:]):
            raise ValueError("items slots must share a frame")
        if i == records - 1 and any(offset for _, offset in slots):
            raise ValueError("invalid terminal offset")
        if slots != sorted(slots):
            raise ValueError("nonmonotone slots")
        coordinates.append((slots[0][0], slots[1][0]))
    if coordinates[-1] != (data.stat().st_size, data.stat().st_size):
        raise ValueError("invalid EOF")
    counts = Counter()
    hist = {k: Counter() for k in ("tokens", "literal_lengths", "match_lengths",
                                  "short_distances", "token_00_distances")}
    with data.open("rb") as f:
        for (pk, items), (end, _) in zip(coordinates, coordinates[1:]):
            if not pk < items < end:
                raise ValueError("invalid item interval")
            f.seek(items)
            header = f.read(25)
            if len(header) != 25:
                raise ValueError("truncated frame header")
            method, size, expected = struct.unpack_from("<BII", header, 16)
            if method != 0x82 or size < 9 or items + size + 16 != end:
                raise ValueError("items must occupy exactly one LZ4 frame")
            payload = f.read(size - 9)
            if len(payload) != size - 9:
                raise ValueError("truncated frame")
            counts["frames"] += 1
            counts["compressed_payload_bytes"] += len(payload)
            counts["decoded_bytes"] += expected
            for token, lit, dist, match, start, out in sequences(payload, expected):
                counts["sequences"] += 1
                counts["literal_bytes"] += lit
                hist["tokens"][f"{token:02x}"] += 1
                hist["literal_lengths"][lit] += 1
                if not dist:
                    counts["terminal_sequences"] += 1
                    continue
                counts["matches"] += 1
                counts["match_bytes"] += match
                counts["overlap_matches"] += dist < match
                counts["overlapping_match_bytes"] += match if dist < match else 0
                counts["overlap_bytes"] += max(0, match - dist)
                hist["match_lengths"][match] += 1
                count_match_width(counts, dist, match)
                if dist < 8:
                    counts["distance_lt8"] += 1
                    counts["distance_lt8_overlap"] += dist < match
                    hist["short_distances"][dist] += 1
                if token == 0:
                    hist["token_00_distances"][dist] += 1
                fast = (start <= len(payload) - 18 and expected >= 32
                        and out <= expected - 32 and token >> 4 < 15 and token & 15 < 15)
                counts["fast_path_eligible"] += fast
                counts["fast_short_distance"] += fast and dist < 8
                counts["fast_zero_literal_matches"] += fast and lit == 0
                counts["fast_token_00"] += fast and token == 0
                counts["fast_token_22"] += fast and token == 0x22
    if counts["literal_bytes"] + counts["match_bytes"] != counts["decoded_bytes"]:
        raise ValueError("byte accounting mismatch")
    return {"path": str(data), "counts": counts, "histograms": hist}


def self_test():
    rows = list(sequences(b"\x10A\x01\x00\x50BBBBB", 10))
    if rows[0][2:4] != (1, 4) or len(rows) != 2:
        raise AssertionError("distance-one control failed")
    counts = Counter()
    count_match_width(counts, 16, 18)
    count_match_width(counts, 15, 19)
    if counts["padded16_matches"] or counts["padded16_stores"]:
        raise AssertionError("unsafe wide store counted")
    counts.clear()
    for size in (19, 23, 24, 25):
        count_match_width(counts, 16, size)
    if (counts["padded16_matches"], counts["padded16_stores"], counts["long16_ge16_matches"]) != (4, 5, 4):
        raise AssertionError("padded match controls failed")
    counts.clear()
    count_match_width(counts, 15, 16)
    count_match_width(counts, 7, 16)
    count_match_width(counts, 16, 16)
    count_match_width(counts, 16, 33)
    count_match_width(counts, 64, 64)
    if (counts["long16_lt8_overlap_matches"] != 1
            or counts["long16_8_15_overlap_matches"] != 1
            or counts["long16_ge16_overlap_matches"] != 1
            or counts["long16_safe_full16_chunks"] != 7
            or counts["long16_ge16_length_16_31"] != 1
            or counts["long16_ge16_length_32_63"] != 1
            or counts["long16_ge16_length_ge64"] != 1):
        raise AssertionError("long match controls failed")
    try:
        list(sequences(b"\x10A\x01", 5))
    except ValueError:
        return
    raise AssertionError("truncated distance accepted")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("data", type=Path)
    parser.add_argument("--marks", required=True, type=Path)
    parser.add_argument("--records", required=True, type=int)
    args = parser.parse_args()
    self_test()
    print(json.dumps(profile(args.data, args.marks, args.records), indent=2))
