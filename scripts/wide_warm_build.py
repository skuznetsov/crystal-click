#!/usr/bin/env python3
"""Build the 27.1 warm-cache comparison without patching ClickHouse."""
import argparse
import json
from pathlib import Path
import subprocess

from mergetree_types import SOURCE_REVISIONS, digest, fingerprint, require
import wide_cache_build as cache
from wide_phase_build import compile_one, link_command, replace_once, run


def harness_source():
    source = cache.harness_source()
    source = replace_once(source, "    bool matrix_write_compare = false;", """    bool matrix_write_compare = false;
    bool verify_bytes = false;
    bool keep_reader = false;""")
    source = replace_once(source, '        else if (key == "--type")', '''        else if (key == "--verify-bytes" && value == "1")
            options.verify_bytes = true;
        else if (key == "--keep-reader" && value == "1")
            options.keep_reader = true;
        else if (key == "--type")''')
    source = replace_once(source, '    if (options.matrix_reuse_column && !options.matrix_write_compare)',
                          '''    if (options.schema != "matrix" || !options.matrix_reuse_column
        || options.mark_cache_mode != "warm" || (options.keep_reader && !options.verify_bytes))
        fail("expected a warm matrix scan with a reusable column");
    if (options.matrix_reuse_column && !options.matrix_write_compare)''')

    events = {"blocks": "CompressedReadBufferBlocks", "decoded_bytes": "CompressedReadBufferBytes",
              "fd_reads": "ReadBufferFromFileDescriptorRead"}
    source = replace_once(source, "extern const Event LoadedMarksFiles;",
                          "extern const Event LoadedMarksFiles;\n" +
                          "\n".join(f"extern const Event {event};" for event in events.values()))
    before, matrix = source.split("void scanMatrixOnce(")
    body, after = matrix.split("int runMatrix(")
    body = replace_once(body, "DB::MarkCache * mark_cache)\n{",
                        "DB::MarkCache * mark_cache, std::vector<WorkerState> & retained_workers)\n{")
    body = replace_once(body, """    const auto prepare_started = Clock::now();
    std::vector<WorkerState> workers(1);
    prepareWorkers(workers, options, table, mark_cache);
    const UInt64 prepare_ns = elapsedNanoseconds(prepare_started);""",
                        """    std::vector<WorkerState> local;
    auto & workers = options.keep_reader ? retained_workers : local;
    const bool reused_reader = !workers.empty();
    UInt64 prepare_ns = 0;
    if (!reused_reader)
    {
        const auto prepare_started = Clock::now();
        workers.resize(1);
        prepareWorkers(workers, options, table, mark_cache);
        prepare_ns = elapsedNanoseconds(prepare_started);
    }""")
    for key, event in events.items():
        counter = f"profile_events[ProfileEvents::{event}]"
        for marker, statement in (
            ("    std::vector<WorkerState> local;", f"    const UInt64 before_{key} = {counter};"),
            ("    const UInt64 mark_cache_hits =", f"    const UInt64 {key} = {counter} - before_{key};"),
            ("    if (comparison)\n", f'    std::cout << ",\\"{key}\\":" << {key};'),
        ):
            body = replace_once(body, marker, statement + "\n" + marker)
    # Keep the original timed region verbatim, including column reset and shape checks.
    # A plain numeric ColumnVector on the supported little-endian hosts is its wire image.
    start = body.index("    std::string rowbinary(")
    end = body.index("    if (rowbinary.size()", start)
    body = body[:start] + """    std::string_view rowbinary;
    UInt64 write_ns = 0;
    std::optional<MatrixWriteComparison> comparison;
    const auto & order = matrix_write_orders[scan_index % matrix_write_orders.size()];
    if (options.verify_bytes)
    {
        const auto & column = *materialized[0][0];
        const size_t width = matrix_type.getSizeOfValueInMemory();
        if (!width || oracle.size() % width || column.size() != oracle.size() / width)
            fail("matrix byte count differs from the oracle");
        rowbinary = std::string_view(static_cast<const char *>(matrixColumnDataAddress(column, matrix_type)), oracle.size());
    }
    else
    {
        comparison = compareMatrixWrites(materialized, std::next(stored.begin())->type, serializer, format_settings,
            oracle, order, options.matrix_reuse_column);
        write_ns = comparison->times[static_cast<size_t>(MatrixWritePath::PerValue)];
        rowbinary = comparison->bytes;
    }
""" + body[end:]
    body = replace_once(body, "    if (comparison)\n", r'''    std::cout << ",\"reader_reused\":" << (reused_reader ? "true" : "false")
              << ",\"verify_bytes\":" << (options.verify_bytes ? "true" : "false");
    if (comparison)
''')
    after = replace_once(after, "    DB::MutableColumnPtr reusable_column;",
                         "    std::vector<WorkerState> retained_workers;\n    DB::MutableColumnPtr reusable_column;")
    after = replace_once(after, "nullptr, mark_cache.get());", "nullptr, mark_cache.get(), retained_workers);")
    after = replace_once(after, "    table.storage->flushAndShutdown();",
                         "    retained_workers.clear();\n    table.storage->flushAndShutdown();")
    return before + "void scanMatrixOnce(" + body + "int runMatrix(" + after


def build(ch, build_dir, out):
    revision = SOURCE_REVISIONS["27.1"]
    require(run(ch, "git", "rev-parse", "HEAD").strip() == revision, "wrong ClickHouse source")
    settings = (build_dir / "CMakeCache.txt").read_text().splitlines()
    root = next(s.split("=", 1)[1] for s in settings if s.startswith("CMAKE_HOME_DIRECTORY:"))
    require(Path(root).resolve() == ch and "CMAKE_BUILD_TYPE:STRING=Release" in settings, "wrong Release tree")
    lines = run(build_dir, "ninja", "-t", "commands", "clickhouse-read-rows").splitlines()
    require(not any("CLICKHOUSE_READ_ROWS_PROFILE=1" in s for s in lines), "use unprofiled objects")
    out.mkdir(parents=True, exist_ok=False)
    source = harness_source()
    obj = compile_one(lines, build_dir, out, "read_rows.cpp", source)
    subprocess.run(link_command(lines, out, [obj]), cwd=build_dir, check=True)
    record = dict(revision=revision, harness=fingerprint(source), binary=digest(out / "clickhouse-read-rows"))
    (out / "build.json").write_text(json.dumps(record, indent=2) + "\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("clickhouse", "build-dir", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    build(args.clickhouse.resolve(strict=True), args.build_dir.resolve(strict=True), args.output.resolve())
