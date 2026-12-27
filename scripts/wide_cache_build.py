#!/usr/bin/env python3
"""Build a cache-instrumented, otherwise unprofiled MergeTree matrix harness."""

import argparse
from pathlib import Path
import subprocess

import wide_phase_build as phases
from mergetree_types import SOURCE_REVISIONS, require


ROOT = Path(__file__).resolve().parents[1]
HARNESS = ROOT / "benchmarks/clickhouse_read_rows"


def harness_source():
    """Return generated read_rows.cpp with MarkCache controls and witnesses.

    Reader setup and scan timers retain their existing boundaries. ProfileEvent
    snapshots, cache construction, and empty-cache resets occur outside them.
    """
    source = (HARNESS / "read_rows.cpp").read_text()
    source = phases.replace_once(source, "#include <Common/ErrorCodes.h>",
        "#include <Common/ErrorCodes.h>\n#include <Common/CurrentThread.h>\n#include <Common/ProfileEvents.h>")
    source = phases.replace_once(source, "#include <Storages/StorageMergeTree.h>",
        "#include <Storages/StorageMergeTree.h>\n#include <Storages/MarkCache.h>")
    source = phases.replace_once(source, "namespace DB::ErrorCodes\n{",
        "namespace ProfileEvents\n{\nextern const Event LoadedMarksFiles;\n}\n\nnamespace DB::ErrorCodes\n{")

    source = phases.replace_once(source, "    bool matrix_reuse_column = false;",
        "    bool matrix_reuse_column = false;\n    std::string mark_cache_mode = \"null\";")
    source = phases.replace_once(source, '        else if (key == "--type")',
        '        else if (key == "--mark-cache")\n'
        '            options.mark_cache_mode = value;\n'
        '        else if (key == "--type")')
    source = phases.replace_once(source, '    if (options.matrix_reuse_column && options.layout != "wide")',
        "    if (options.mark_cache_mode != \"null\" && options.mark_cache_mode != \"empty\" && options.mark_cache_mode != \"warm\")\n"
        "        fail(\"--mark-cache must be null, empty or warm\");\n"
        "    if (options.mark_cache_mode != \"null\" && !options.matrix_reuse_column)\n"
        "        fail(\"--mark-cache requires --matrix-reuse-column 1\");\n"
        "    if (options.matrix_reuse_column && options.layout != \"wide\")")

    signature = "    const DB::MarkRanges & ranges, const DB::MergeTreeReaderSettings & settings)"
    source = phases.replace_once(source, signature,
        "    const DB::MarkRanges & ranges, const DB::MergeTreeReaderSettings & settings, DB::MarkCache * mark_cache)")
    old_new_call = (
        "return DB::createMergeTreeReader(part_info, columns, table.snapshot, table.settings, ranges, DB::VirtualFields{},\n"
        "            nullptr, nullptr, nullptr, nullptr, settings, DB::ValueSizeMap{}, DB::ReadBufferFromFileBase::ProfileCallback{});")
    source = phases.replace_once(source, old_new_call, old_new_call.replace(
        "nullptr, nullptr, nullptr, nullptr, settings", "nullptr, nullptr, mark_cache, nullptr, settings"))
    old_old_call = (
        "return DB::createMergeTreeReader(part_info, columns, table.snapshot, table.settings, ranges, DB::VirtualFields{},\n"
        "            nullptr, nullptr, nullptr, settings, DB::ValueSizeMap{}, DB::ReadBufferFromFileBase::ProfileCallback{});")
    source = phases.replace_once(source, old_old_call, old_old_call.replace(
        "nullptr, nullptr, nullptr, settings", "nullptr, mark_cache, nullptr, settings"))

    prepare_signature = (
        "void prepareWorkers(\n"
        "    std::vector<WorkerState> & workers,\n"
        "    const Options & options,\n"
        "    const NativeTable & native_table)")
    source = phases.replace_once(source, prepare_signature, prepare_signature[:-1] + ", DB::MarkCache * mark_cache = nullptr)")
    source = phases.replace_once(source, "createReaderCompat(part_info, columns, native_table, ranges, reader_settings);",
        "createReaderCompat(part_info, columns, native_table, ranges, reader_settings, mark_cache);")
    source = phases.replace_once(source, "reader_settings.load_marks_asynchronously = false;",
        "reader_settings.load_marks_asynchronously = false;\n"
        "        reader_settings.save_marks_in_cache = mark_cache != nullptr;")

    scan_start = source.index("void scanMatrixOnce(")
    matrix_start = source.index("int runMatrix(", scan_start)
    body = source[scan_start:matrix_start]
    body = phases.replace_once(body,
        "    DB::MutableColumnPtr * reusable_column)\n{",
        "    DB::MutableColumnPtr * reusable_column, DB::MarkCache * mark_cache)\n{")
    body = phases.replace_once(body, "    const auto prepare_started = Clock::now();",
        "    auto & profile_events = DB::CurrentThread::getProfileEvents();\n"
        "    const UInt64 mark_cache_hits_before = profile_events[ProfileEvents::MarkCacheHits];\n"
        "    const UInt64 mark_cache_misses_before = profile_events[ProfileEvents::MarkCacheMisses];\n"
        "    const UInt64 mark_cache_files_before = profile_events[ProfileEvents::LoadedMarksFiles];\n"
        "    const auto prepare_started = Clock::now();")
    body = phases.replace_once(body, "prepareWorkers(workers, options, table);",
        "prepareWorkers(workers, options, table, mark_cache);")
    body = phases.replace_once(body, "    const UInt64 read_ns = elapsedNanoseconds(read_started);",
        "    const UInt64 read_ns = elapsedNanoseconds(read_started);\n"
        "    const UInt64 mark_cache_hits = profile_events[ProfileEvents::MarkCacheHits] - mark_cache_hits_before;\n"
        "    const UInt64 mark_cache_misses = profile_events[ProfileEvents::MarkCacheMisses] - mark_cache_misses_before;\n"
        "    const UInt64 mark_cache_files = profile_events[ProfileEvents::LoadedMarksFiles] - mark_cache_files_before;")
    body = phases.replace_once(body,
        "    std::cout << \"}\\n\" << std::flush;",
        "    std::cout << \",\\\"mark_cache_mode\\\":\\\"\" << options.mark_cache_mode\n"
        "              << \"\\\",\\\"mark_cache_hits\\\":\" << mark_cache_hits\n"
        "              << \",\\\"mark_cache_misses\\\":\" << mark_cache_misses\n"
        "              << \",\\\"mark_cache_files\\\":\" << mark_cache_files;\n"
        "    std::cout << \"}\\n\" << std::flush;")
    source = source[:scan_start] + body + source[matrix_start:]

    run_start = source.index("int runMatrix(")
    run_end = source.index("int run(", run_start)
    body = source[run_start:run_end]
    body = phases.replace_once(body, "    NativeTable table = loadNativePart(options);",
        "    NativeTable table = loadNativePart(options);\n"
        "    std::shared_ptr<DB::MarkCache> mark_cache;\n"
        "    if (options.mark_cache_mode != \"null\")\n"
        "    {\n"
        "        table.context->setMarkCache(\"LRU\", 64ULL * 1024 * 1024, 0.5);\n"
        "        mark_cache = table.context->getMarkCache();\n"
        "        if (!mark_cache)\n"
        "            fail(\"failed to create the requested MarkCache\");\n"
        "    }")
    body = phases.replace_once(body,
        "        scanMatrixOnce(options, table, oracle, exported, scan_index++,\n"
        "            options.matrix_reuse_column ? &reusable_column : nullptr);",
        "        if (options.mark_cache_mode == \"empty\" && mark_cache)\n"
        "            mark_cache->clear();\n"
        "        scanMatrixOnce(options, table, oracle, exported, scan_index++,\n"
        "            options.matrix_reuse_column ? &reusable_column : nullptr, mark_cache.get());")
    source = source[:run_start] + body + source[run_end:]
    return source


def build_cpp(ch: Path, build: Path, out: Path, series: str):
    revision = SOURCE_REVISIONS[series]
    require(phases.run(ch, "git", "rev-parse", "HEAD").strip() == revision,
            "wrong ClickHouse source revision")
    cache = (build / "CMakeCache.txt").read_text().splitlines()
    root = next(x.split("=", 1)[1] for x in cache if x.startswith("CMAKE_HOME_DIRECTORY:"))
    require(Path(root).resolve() == ch and "CMAKE_BUILD_TYPE:STRING=Release" in cache,
            "wrong Release ClickHouse build tree")
    lines = phases.run(build, "ninja", "-t", "commands", "clickhouse-read-rows").splitlines()
    require(not any("CLICKHOUSE_READ_ROWS_PROFILE=1" in line for line in lines),
            "use an unprofiled build")
    out.mkdir(parents=True, exist_ok=False)
    obj = phases.compile_one(lines, build, out, "read_rows.cpp", harness_source())
    subprocess.run(phases.link_command(lines, out, [obj]), cwd=build, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", type=Path, required=True)
    parser.add_argument("--build-dir", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--source", choices=SOURCE_REVISIONS, required=True)
    args = parser.parse_args()
    build_cpp(args.clickhouse.resolve(strict=True), args.build_dir.resolve(strict=True),
              args.output.resolve(), args.source)


if __name__ == "__main__":
    main()
