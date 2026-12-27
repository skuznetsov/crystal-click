#!/usr/bin/env python3
"""Compare CH custom, match-copy interventions, upstream LZ4, and Crystal decoders."""
import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import platform
import shlex
import subprocess
import sys

from benchmark_wide_match_copy import grow_copy, short_copy
import mergetree_types as matrix

ROOT = Path(__file__).resolve().parents[1]
VALUE_WIDTHS = {
    "uint8": 1, "int8": 1, "uint16": 2, "int16": 2,
    "uint32": 4, "int32": 4, "float32": 4,
    "uint64": 8, "int64": 8, "float64": 8,
}
DEFAULT_TYPES = ",".join(VALUE_WIDTHS)
VALUE_STREAM = "d6b6b392fd49dc78be23ac29482f718f.bin"


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def source_hash():
    files = (Path(__file__), ROOT / "benchmarks/wide_lz4_decode.cpp",
             ROOT / "benchmarks/wide_lz4_decode.cr", ROOT / "src/crystal-click/internal/lz4.cr",
             ROOT / "scripts/profile_compact_lz4_sequences.py", ROOT / "scripts/benchmark_wide_match_copy.py")
    return matrix.fingerprint([matrix.digest(p) for p in files])


def shape(stream):
    """Count eligible short matches separately from their contribution to output bytes."""
    from profile_compact_lz4_sequences import sequences
    data = stream.read_bytes()
    cursor = frames = matches = short = common = covered = decoded = long_count = long_bytes = 0
    while cursor < len(data):
        header = data[cursor:cursor + 25]
        require(len(header) == 25 and header[16] == 0x82, "bad LZ4 header")
        end = cursor + 16 + int.from_bytes(header[17:21], "little")
        size = int.from_bytes(header[21:25], "little")
        require(cursor + 25 < end <= len(data) and size == 65536, "unexpected frame geometry")
        frames += 1
        decoded += size
        for _, literals, distance, length, _, _ in sequences(data[cursor+25:end], size):
            if length:
                matches += 1
                if distance >= 8 and length <= 8:
                    short += 1
                    covered += length
                if length >= 1024 and distance < length:
                    long_count += 1
                    long_bytes += length
                common += (literals, distance, length) == (1, 8, 7)
        cursor = end
    return dict(frames=frames, bytes=decoded, matches=matches, eligible=short,
                eligible_bytes=covered, long_count=long_count, long_bytes=long_bytes,
                one_eight_seven=common, sha256=matrix.digest(stream))


def compiler_command(build, clickhouse, output, tag):
    database = json.loads((build / "compile_commands.json").read_text())
    matches = [row for row in database
               if Path(row["file"]).name == "LZ4_decompress_faster.cpp"
               and Path(row["directory"]).resolve() == build.resolve()]
    require(len(matches) == 1, "cannot identify CH decoder compile command")
    row = matches[0]
    command = row.get("arguments") or shlex.split(row["command"])
    source = Path(row["file"]).resolve()
    transformed = clickhouse / "src/Compression/LZ4_decompress_faster.cpp"
    require(source == transformed and subprocess.check_output(
        ["git", "-C", clickhouse, "rev-parse", "HEAD"], text=True).strip() == matrix.SOURCE_REVISIONS["27.1"],
        "expected the pinned 27.1 decoder and its build tree")
    text = transformed.read_text()
    require(text == subprocess.check_output(["git", "-C", clickhouse, "show",
            "HEAD:src/Compression/LZ4_decompress_faster.cpp"], text=True), "modified reference decoder")
    if tag in ("shortcopy", "both"):
        text = short_copy(text)
    if tag in ("grow", "both"):
        text = grow_copy(text)
    prototype_anchor = "namespace LZ4\n{\n\nnamespace\n{"
    prototype = "namespace LZ4\n{\n\nbool decompress_shortcopy(const char * const source, char * const dest, size_t source_size, size_t dest_size);\n\nnamespace\n{"
    require(text.count(prototype_anchor) == 1, "cannot add short-copy prototype")
    text = text.replace(prototype_anchor, prototype.replace("shortcopy", tag), 1)
    signature = "bool decompress(const char * const source"
    require(text.count(signature) == 1, "cannot rename CH decoder intervention")
    text = text.replace(signature, f"bool decompress_{tag}(const char * const source", 1)
    variant_source = output / f"LZ4_decompress_{tag}.cpp"
    variant_source.write_text(text)

    filtered = [command[0]]
    i = 1
    while i < len(command):
        value = command[i]
        if value == str(source) or value == "-c" or value == "-MD":
            i += 1
        elif value in ("-o", "-MF", "-MT", "-MQ"):
            i += 2
        elif value.startswith("-o") and value != "-openmp":
            i += 1
        else:
            filtered.append(value)
            i += 1
    object_path = output / f"LZ4_decompress_{tag}.o"
    filtered.extend([str(variant_source), "-c", "-o", str(object_path)])
    subprocess.run(filtered, cwd=build, check=True)
    return command[0], object_path


def find_case(fixture_root, key):
    manifest = json.loads((fixture_root / "manifest.json").read_text())
    matches = [item for item in manifest["fixtures"]
               if item.get("layout") == "wide" and item.get("key") == key]
    require(len(matches) == 1, f"{key}: expected one checked Wide fixture")
    item = matches[0]
    require(item.get("sql_type") == matrix.REGISTRY[key].sql_type,
            f"{key}: manifest SQL type differs from checked registry")
    part, oracle = matrix.checked_inputs(fixture_root, item)
    value_stream = part / VALUE_STREAM
    require(value_stream.is_file(), f"{key}: missing hashed value stream")
    return value_stream, oracle, item


def extract_values(oracle_path, key):
    data = oracle_path.read_bytes()
    require(len(data) > 0, f"{key}: empty RowBinary oracle")
    return data


def compile_native(clickhouse, build, output):
    variants = [compiler_command(build, clickhouse, output, tag)
                for tag in ("shortcopy", "grow", "both")]
    compiler = variants[0][0]
    custom_object = build / "src/CMakeFiles/clickhouse_compression.dir/Compression/LZ4_decompress_faster.cpp.o"
    library = build / "contrib/lz4-cmake/lib_lz4.a"
    require(custom_object.is_file() and library.is_file(), "missing built CH decoder object or LZ4 archive")
    binary = output / "wide_lz4_decode"
    command = [compiler, "-O3", "-DNDEBUG", "-std=c++20",
               "-I" + str(clickhouse / "src"), "-I" + str(build / "src"),
               "-I" + str(clickhouse / "base"), "-I" + str(build / "base"),
               "-I" + str(clickhouse / "contrib/lz4/lib"),
               str(ROOT / "benchmarks/wide_lz4_decode.cpp"), str(custom_object),
               *(str(obj) for _, obj in variants), str(library), "-o", str(binary)]
    subprocess.run(command, cwd=ROOT, check=True)
    return binary


def safe_output(path):
    path = path.resolve()
    allowed = (ROOT / "build/first-use").resolve()
    require(path.parent == allowed and path.name.startswith("lz4"),
            "output must be a direct build/first-use/lz4* scratch directory")
    path.mkdir(parents=True, exist_ok=True)
    return path


def capture_json(command):
    proc = subprocess.run(command, cwd=ROOT, text=True, capture_output=True, check=True)
    return [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", type=Path, required=True)
    parser.add_argument("--build-dir", type=Path, required=True)
    parser.add_argument("--fixture-root", type=Path, default=ROOT / "build/wrb/large")
    parser.add_argument("--types", default=DEFAULT_TYPES,
                        help="comma-separated checked Wide fixture types; default runs all ten controls")
    parser.add_argument("--output-dir", type=Path, default=ROOT / "build/first-use/lz4-decoder")
    parser.add_argument("--iterations", type=int, default=1000)
    parser.add_argument("--rounds", type=int, default=30)
    parser.add_argument("--label", required=True, choices=matrix.HOSTS.values())
    args = parser.parse_args()
    clickhouse = args.clickhouse.resolve(strict=True)
    build = args.build_dir.resolve(strict=True)
    fixture_root = args.fixture_root.resolve(strict=True)
    output = safe_output(args.output_dir)
    require(args.iterations > 0 and args.rounds > 0, "iterations and rounds must be positive")
    keys = [key.strip() for key in args.types.split(",") if key.strip()]
    require(keys and len(keys) == len(set(keys)) and all(key in VALUE_WIDTHS for key in keys),
            "unknown or duplicate fixture type")

    machine = matrix.host()
    require(machine["platform"] == args.label, "expected native host label")
    before = source_hash()
    manifest = matrix.digest(fixture_root / "manifest.json")
    native = compile_native(clickhouse, build, output)
    crystal = output / "wide_lz4_decode_cr"
    subprocess.run(["crystal", "build", "--release", str(ROOT / "benchmarks/wide_lz4_decode.cr"),
                    "-o", str(crystal)], cwd=ROOT, check=True)
    revision = subprocess.check_output(["git", "-C", str(clickhouse), "rev-parse", "HEAD"], text=True).strip()
    report = output / "results.jsonl"
    for binary in (native, crystal):
        matrix.check_binary(binary, machine["platform"])
    shapes = {key: shape(find_case(fixture_root, key)[0]) for key in keys}
    metadata = {
        "record": "meta", "format": 1, "label": args.label, "host": machine,
        "script": before, "fixtures": manifest, "shapes": shapes,
        "binaries": {"native": matrix.digest(native), "crystal": matrix.digest(crystal)},
        "host_platform": sys.platform, "machine": platform.machine(),
        "source_revision": revision, "rounds": args.rounds, "iterations": args.iterations,
        "types": keys, "started": datetime.now(timezone.utc).isoformat(),
    }
    with report.open("x") as out:
        out.write(json.dumps(metadata, separators=(",", ":")) + "\n")
        out.flush()
        for key in keys:
            stream, oracle, item = find_case(fixture_root, key)
            values = extract_values(oracle, key)
            require(len(values) == item["bytes"], f"{key}: checked oracle size differs")
            expected = output / f"{key}.values.raw"
            expected.write_bytes(values)
            for round_index in range(args.rounds):
                order = ["native", "crystal"] if round_index % 2 == 0 else ["crystal", "native"]
                result = {"record": "pair", "type": key, "round": round_index,
                          "order": order, "oracle_sha256": item["oracle"], "stream": stream.name}
                for arm in order:
                    if arm == "native":
                        native_result = capture_json([str(native), str(stream), str(expected),
                                                      str(args.iterations), str(round_index)])
                        require(len(native_result) == 1, "native probe must emit one JSON row")
                        result["native"] = native_result[0]
                    else:
                        crystal_result = capture_json([str(crystal), str(stream), str(expected),
                                                       str(args.iterations), str(round_index)])
                        require(len(crystal_result) == 2, "Crystal probe must emit exact and padded rows")
                        result["crystal"] = crystal_result
                line = json.dumps(result, separators=(",", ":"))
                out.write(line + "\n")
                out.flush()
                print(line, flush=True)
    require(before == source_hash() and manifest == matrix.digest(fixture_root / "manifest.json"),
            "measurement inputs changed")
    print(f"report={report}", flush=True)


if __name__ == "__main__":
    main()
