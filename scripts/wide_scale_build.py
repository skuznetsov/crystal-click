#!/usr/bin/env python3
"""Build a retained native-thread WidePart scaling harness for ClickHouse 27.1."""

import argparse
import json
from pathlib import Path
import subprocess

import wide_warm_build as warm
from mergetree_types import SOURCE_REVISIONS, digest, fingerprint, require
from wide_phase_build import compile_one, link_command, replace_once, run


def harness_source():
    """Generate the warm native harness and replace only its matrix driver."""
    source = warm.harness_source()
    source = replace_once(source, "#include <Common/ErrorCodes.h>",
        "#include <Common/ErrorCodes.h>\n#include <time.h>")
    source = replace_once(source, "void scanMatrixOnce(", "[[maybe_unused]] void scanMatrixOnce(")

    source = replace_once(source, "    size_t workers = 0;", """    size_t workers = 0;
    size_t scale_readers = 0;
    size_t scale_scans = 0;""")
    source = replace_once(source, '        else if (key == "--workers")', """        else if (key == "--scale-readers")
            options.scale_readers = parseSize(value, "--scale-readers");
        else if (key == "--scale-scans")
            options.scale_scans = parseSize(value, "--scale-scans");
        else if (key == "--workers")""")
    start = source.index("int runMatrix(")
    end = source.index("int run(", start)
    source = source[:start] + SCALE_DRIVER + "\n\n" + source[end:]
    return source


SCALE_DRIVER = r'''UInt64 scaleMonotonicNanoseconds()
{
    timespec now{};
    if (::clock_gettime(CLOCK_MONOTONIC, &now) != 0)
        fail("clock_gettime(CLOCK_MONOTONIC) failed");
    return static_cast<UInt64>(now.tv_sec) * 1000000000ULL + static_cast<UInt64>(now.tv_nsec);
}

class ScaleBarrier
{
public:
    explicit ScaleBarrier(size_t participants_) : participants(participants_) {}

    bool arriveAndWait()
    {
        std::unique_lock lock(mutex);
        if (!released)
        {
            ++arrived;
            if (arrived == participants)
            {
                released = true;
                condition.notify_all();
            }
            else
                condition.wait(lock, [this] { return released; });
        }
        return cancelled;
    }

    void cancel() noexcept
    {
        try
        {
            std::lock_guard lock(mutex);
            cancelled = true;
            released = true;
            condition.notify_all();
        }
        catch (...)
        {
        }
    }

private:
    std::mutex mutex;
    std::condition_variable condition;
    const size_t participants;
    size_t arrived = 0;
    bool released = false;
    bool cancelled = false;
};

struct ScaleWorkerResult
{
    UInt64 start_ns = 0;
    UInt64 end_ns = 0;
    std::vector<UInt64> reads;
    size_t verified = 0;
    UInt64 mark_hits = 0;
    UInt64 mark_misses = 0;
    UInt64 mark_loads = 0;
    UInt64 fd_reads = 0;
    UInt64 blocks = 0;
    std::exception_ptr exception;
};

constexpr size_t scale_warm_scans = 24;

UInt64 scanScaleWorkerOnce(
    const Options & options,
    WorkerState & worker,
    DB::MutableColumnPtr & retained_column,
    DB::MutableColumns & materialized,
    DB::Columns & shared_scratch)
{
    const auto read_started = scaleMonotonicNanoseconds();
    if (!retained_column || retained_column->use_count() != 1)
        fail("scale worker lost its unique reusable column");
    if (retained_column->size())
        retained_column->popBack(retained_column->size());
    if (retained_column->size() != 0)
        fail("scale worker column reset did not produce zero logical rows");
    materialized[0] = std::move(retained_column);

    const size_t rows = readRowsCompat(*worker.reader, options.marks.front(), worker.range_ends.front(),
        false, options.mark_rows, materialized, &shared_scratch);
    if (rows != options.mark_rows || materialized.size() != 1 || !materialized[0]
        || materialized[0]->size() != rows)
        fail("scale readRows returned an unexpected mark shape");

    retained_column = std::move(materialized[0]);
    if (!retained_column || retained_column->use_count() != 1 || retained_column->size() != options.mark_rows)
        fail("scale readRows did not retain a unique full-mark column");
    return scaleMonotonicNanoseconds() - read_started;
}

void verifyScaleColumn(
    const DB::MutableColumnPtr & column,
    const DB::IDataType & matrix_type,
    const std::vector<UInt8> & oracle)
{
    const size_t width = matrix_type.getSizeOfValueInMemory();
    if (!width || oracle.size() % width || column->size() != oracle.size() / width)
        fail("matrix byte count differs from the supplied oracle");
    const auto * bytes = static_cast<const UInt8 *>(matrixColumnDataAddress(*column, matrix_type));
    if (oracle.size() && std::memcmp(bytes, oracle.data(), oracle.size()) != 0)
        fail("matrix bytes differ from the supplied oracle");
}

int runMatrix(const Options & options, const std::vector<UInt8> & oracle)
{
    if (options.schema != "matrix" || options.layout != "wide" || options.marks.size() != 1
        || options.marks.front() != 0 || options.mark_rows != 65536 || options.workers != 1
        || (options.type != "UInt32" && options.type != "UInt64") || !options.matrix_write_compare
        || !options.matrix_reuse_column || !options.keep_reader || !options.verify_bytes
        || options.mark_cache_mode != "warm")
        fail("expected one warm UInt32/UInt64 WidePart mark with a retained verified reader");

    const size_t reader_count = options.scale_readers;
    const size_t measured_scans = options.scale_scans;
    if (reader_count < 1 || reader_count > 8 || measured_scans < 1 || measured_scans > 65536)
        fail("invalid parallel reader or measured scan count");
    NativeTable table = loadNativePart(options);
    table.context->setMarkCache("LRU", 64ULL * 1024 * 1024, 0.5);
    std::shared_ptr<DB::MarkCache> mark_cache = table.context->getMarkCache();
    if (!mark_cache)
        fail("failed to create the requested MarkCache");

    const auto stored = table.part->getColumns();
    const DB::DataTypePtr matrix_type_ptr = std::next(stored.begin())->type;
    const DB::IDataType & matrix_type = *matrix_type_ptr;
    const size_t width = matrix_type.getSizeOfValueInMemory();
    if ((width != sizeof(UInt32) && width != sizeof(UInt64))
        || options.mark_rows > std::numeric_limits<size_t>::max() / width
        || oracle.size() != options.mark_rows * width)
        fail("matrix byte count does not match one full typed oracle mark");

    ScaleBarrier start_barrier(reader_count);
    std::vector<ScaleWorkerResult> results(reader_count);
    std::vector<std::thread> threads;
    threads.reserve(reader_count);
    try
    {
        for (size_t index = 0; index < reader_count; ++index)
        {
            threads.emplace_back([&, index]
            {
                auto & result = results[index];
                try
                {
                    DB::ThreadStatus thread_status;
                    std::vector<WorkerState> workers(1);
                    prepareWorkers(workers, options, table, mark_cache.get());

                    const auto serialization = matrix_type_ptr->getDefaultSerialization();
                    DB::MutableColumnPtr retained_column = matrix_type_ptr->createColumn(*serialization);
                    if (!retained_column || retained_column->size() != 0)
                        fail("scale worker failed to create an empty reusable column");
                    retained_column->reserve(options.mark_rows);
                    if (retained_column->capacity() < options.mark_rows || retained_column->use_count() != 1)
                        fail("scale worker column was not uniquely preallocated to one mark");

                    DB::MutableColumns materialized(1);
                    DB::Columns shared_scratch(1);
                    result.reads.reserve(measured_scans);
                    for (size_t warm = 0; warm < scale_warm_scans; ++warm)
                    {
                        scanScaleWorkerOnce(options, workers.front(), retained_column,
                            materialized, shared_scratch);
                        verifyScaleColumn(retained_column, matrix_type, oracle);
                    }

                    auto & profile_events = DB::CurrentThread::getProfileEvents();
                    const UInt64 mark_hits_before = profile_events[ProfileEvents::MarkCacheHits];
                    const UInt64 mark_misses_before = profile_events[ProfileEvents::MarkCacheMisses];
                    const UInt64 mark_loads_before = profile_events[ProfileEvents::LoadedMarksFiles];
                    const UInt64 fd_reads_before = profile_events[ProfileEvents::ReadBufferFromFileDescriptorRead];
                    const UInt64 blocks_before = profile_events[ProfileEvents::CompressedReadBufferBlocks];

                    const bool cancelled = start_barrier.arriveAndWait();
                    if (cancelled)
                        return;
                    result.start_ns = scaleMonotonicNanoseconds();
                    for (size_t scan = 0; scan < measured_scans; ++scan)
                    {
                        result.reads.push_back(scanScaleWorkerOnce(options, workers.front(), retained_column,
                            materialized, shared_scratch));
                        verifyScaleColumn(retained_column, matrix_type, oracle);
                        ++result.verified;
                    }
                    result.end_ns = scaleMonotonicNanoseconds();
                    result.mark_hits = profile_events[ProfileEvents::MarkCacheHits] - mark_hits_before;
                    result.mark_misses = profile_events[ProfileEvents::MarkCacheMisses] - mark_misses_before;
                    result.mark_loads = profile_events[ProfileEvents::LoadedMarksFiles] - mark_loads_before;
                    result.fd_reads = profile_events[ProfileEvents::ReadBufferFromFileDescriptorRead] - fd_reads_before;
                    result.blocks = profile_events[ProfileEvents::CompressedReadBufferBlocks] - blocks_before;
                    if (result.mark_hits || result.mark_misses || result.mark_loads)
                        fail("MarkCache counters changed during the measured loop");
                }
                catch (...)
                {
                    result.exception = std::current_exception();
                    start_barrier.cancel();
                }
            });
        }
    }
    catch (...)
    {
        start_barrier.cancel();
        for (auto & thread : threads)
            if (thread.joinable())
                thread.join();
        throw;
    }

    for (auto & thread : threads)
        thread.join();

    std::exception_ptr worker_failure;
    for (const auto & result : results)
        if (result.exception && !worker_failure)
            worker_failure = result.exception;

    table.storage->flushAndShutdown();
    std::error_code error;
    fs::remove_all(options.work_dir / "tmp", error);
    if (error)
        std::cerr << "temporary directory cleanup failed: " << error.message() << '\n';
    if (worker_failure)
        std::rethrow_exception(worker_failure);

    std::cout << "{\"workers\":[";
    for (size_t index = 0; index < results.size(); ++index)
    {
        if (index)
            std::cout << ',';
        const auto & result = results[index];
        if (result.reads.size() != measured_scans || result.verified != measured_scans
            || result.end_ns < result.start_ns)
            fail("scale worker completed an unexpected number of verified reads");
        std::cout << "{\"start_ns\":" << result.start_ns << ",\"end_ns\":" << result.end_ns
                  << ",\"reads\":[";
        for (size_t scan = 0; scan < result.reads.size(); ++scan)
        {
            if (scan)
                std::cout << ',';
            std::cout << result.reads[scan];
        }
        std::cout << "],\"verified\":" << result.verified
                  << ",\"mark_hits\":" << result.mark_hits
                  << ",\"mark_misses\":" << result.mark_misses
                  << ",\"mark_loads\":" << result.mark_loads
                  << ",\"fd_reads\":" << result.fd_reads
                  << ",\"blocks\":" << result.blocks << '}';
    }
    std::cout << "]}\n" << std::flush;
    return 0;
}'''


def build(ch: Path, build_dir: Path, out: Path):
    revision = SOURCE_REVISIONS["27.1"]
    require(run(ch, "git", "rev-parse", "HEAD").strip() == revision, "wrong ClickHouse source")
    settings = (build_dir / "CMakeCache.txt").read_text().splitlines()
    root = next(setting.split("=", 1)[1] for setting in settings if setting.startswith("CMAKE_HOME_DIRECTORY:"))
    require(Path(root).resolve() == ch and "CMAKE_BUILD_TYPE:STRING=Release" in settings,
            "wrong Release tree")
    lines = run(build_dir, "ninja", "-t", "commands", "clickhouse-read-rows").splitlines()
    require(not any("CLICKHOUSE_READ_ROWS_PROFILE=1" in line for line in lines),
            "use unprofiled ClickHouse objects")
    out.mkdir(parents=True, exist_ok=False)
    source = harness_source()
    obj = compile_one(lines, build_dir, out, "read_rows.cpp", source)
    subprocess.run(link_command(lines, out, [obj]), cwd=build_dir, check=True)
    record = dict(revision=revision, harness=fingerprint(source), binary=digest(out / "clickhouse-read-rows"))
    (out / "build.json").write_text(json.dumps(record, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", type=Path, required=True)
    parser.add_argument("--build-dir", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    build(args.clickhouse.resolve(strict=True), args.build_dir.resolve(strict=True), args.output.resolve())


if __name__ == "__main__":
    main()
