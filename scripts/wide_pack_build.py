#!/usr/bin/env python3
"""Build a native ClickHouse MergeTree Wide-part writer benchmark."""

import argparse
import json
from pathlib import Path
import subprocess

import mergetree_types as matrix
import wide_phase_build as phase
from mergetree_types import digest, fingerprint, require


ROOT = Path(__file__).resolve().parents[1]
HARNESS = ROOT / "benchmarks/clickhouse_read_rows"


def harness_source():
    """Return a standalone writer using the pinned ClickHouse in-process APIs."""
    return r'''#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <memory>
#include <sstream>
#include <stdexcept>
#include <string>
#include <time.h>
#include <vector>

#include <Columns/ColumnVector.h>
#include <Common/ThreadStatus.h>
#include <Core/Block.h>
#include <DataTypes/DataTypesNumber.h>
#include <Databases/LoadingStrictnessLevel.h>
#include <IO/SharedThreadPools.h>
#include <Interpreters/Context.h>
#include <Parsers/ASTIdentifier.h>
#include <Poco/Util/MapConfiguration.h>
#include <Storages/KeyDescription.h>
#include <Storages/MergeTree/InsertBlockInfo.h>
#include <Storages/MergeTree/MergeTreeDataWriter.h>
#include <Storages/MergeTree/MergeTreePartInfo.h>
#include <Storages/MergeTree/MergeTreeSettings.h>
#include <Storages/StorageInMemoryMetadata.h>
#include <Storages/StorageMergeTree.h>

namespace fs = std::filesystem;
namespace
{
constexpr size_t rows = 65536;

[[noreturn]] void fail(const std::string & message)
{
    throw std::runtime_error(message);
}

UInt64 monotonicNanoseconds()
{
    timespec now{};
    if (::clock_gettime(CLOCK_MONOTONIC, &now) != 0)
        fail("clock_gettime(CLOCK_MONOTONIC) failed");
    return static_cast<UInt64>(now.tv_sec) * 1000000000ULL + static_cast<UInt64>(now.tv_nsec);
}

std::string withTrailingSlash(const fs::path & path)
{
    auto value = path.lexically_normal().string();
    if (value.empty() || value.back() != '/')
        value.push_back('/');
    return value;
}

std::string jsonEscape(const std::string & value)
{
    std::ostringstream out;
    for (unsigned char c : value)
    {
        if (c == '"' || c == '\\')
            out << '\\' << static_cast<char>(c);
        else if (c < 0x20)
        {
            constexpr char hex[] = "0123456789abcdef";
            out << "\\u00" << hex[c >> 4] << hex[c & 0x0f];
        }
        else
            out << static_cast<char>(c);
    }
    return out.str();
}

struct Options
{
    fs::path oracle;
    fs::path output_root;
    size_t count = 0;
    bool keep = false;
};

Options parseOptions(int argc, char ** argv)
{
    Options options;
    for (int i = 1; i < argc; ++i)
    {
        const std::string key = argv[i];
        auto value = [&]() -> std::string
        {
            if (++i >= argc)
                fail("missing value for " + key);
            return argv[i];
        };
        if (key == "--oracle")
            options.oracle = value();
        else if (key == "--output-root")
            options.output_root = value();
        else if (key == "--count")
            options.count = std::stoull(value());
        else if (key == "--keep")
            options.keep = true;
        else if (key == "--help")
        {
            std::cout << "usage: clickhouse-wide-pack-writer --oracle FILE --output-root DIR --count N [--keep]\n";
            std::exit(0);
        }
        else
            fail("unknown option " + key);
    }
    if (options.oracle.empty() || options.output_root.empty() || !options.count || options.count > 4096)
        fail("provide --oracle, --output-root, and --count in 1..4096");
    options.oracle = fs::canonical(options.oracle);
    options.output_root = fs::absolute(options.output_root).lexically_normal();
    if (fs::exists(options.output_root))
        fail("output root already exists: " + options.output_root.string());
    return options;
}

std::vector<UInt8> readOracle(const fs::path & path)
{
    std::ifstream in(path, std::ios::binary | std::ios::ate);
    if (!in)
        fail("could not open RowBinary oracle");
    const auto size = in.tellg();
    if (size != static_cast<std::streamoff>(rows * sizeof(UInt64)))
        fail("RowBinary oracle must contain exactly 65536 raw little-endian UInt64 values");
    std::vector<UInt8> bytes(static_cast<size_t>(size));
    in.seekg(0);
    if (!in.read(reinterpret_cast<char *>(bytes.data()), size))
        fail("failed to read RowBinary oracle");
    return bytes;
}

std::string tableUuid(size_t index)
{
    std::ostringstream out;
    out << "00000000-0000-4000-8000-" << std::hex << std::setw(12) << std::setfill('0') << index;
    return out.str();
}

void initializePools()
{
    DB::getActivePartsLoadingThreadPool().initializeWithDefaultSettingsIfNotInitialized();
    DB::getOutdatedPartsLoadingThreadPool().initializeWithDefaultSettingsIfNotInitialized();
    DB::getUnexpectedPartsLoadingThreadPool().initializeWithDefaultSettingsIfNotInitialized();
    DB::getPartsCleaningThreadPool().initializeWithDefaultSettingsIfNotInitialized();
}

DB::StorageInMemoryMetadata makeMetadata(DB::ContextPtr context)
{
    DB::StorageInMemoryMetadata metadata;
    DB::ColumnsDescription columns;
    columns.add(DB::ColumnDescription("pk", DB::make_intrusive<DB::DataTypeUInt64>()));
    columns.add(DB::ColumnDescription("v", DB::make_intrusive<DB::DataTypeUInt64>()));
    metadata.setColumns(columns);
    auto key_ast = DB::ASTPtr(new DB::ASTIdentifier("pk"));
    metadata.sorting_key = DB::KeyDescription::getKeyFromAST(key_ast, metadata.columns, {}, context);
    metadata.primary_key = DB::KeyDescription::getKeyFromAST(key_ast->clone(), metadata.columns, {}, context);
    metadata.partition_key = DB::KeyDescription::getKeyFromAST(nullptr, metadata.columns, {}, context);
    return metadata;
}

std::shared_ptr<DB::Block> makeBlock(const std::vector<UInt8> & oracle)
{
    auto keys = DB::ColumnUInt64::create();
    auto values = DB::ColumnUInt64::create();
    keys->getData().resize(rows);
    values->getData().resize(rows);
    for (size_t row = 0; row < rows; ++row)
        keys->getData()[row] = row;
    std::memcpy(values->getData().data(), oracle.data(), oracle.size());
    return std::make_shared<DB::Block>(DB::Block{
        DB::ColumnWithTypeAndName(std::move(keys), DB::make_intrusive<DB::DataTypeUInt64>(), "pk"),
        DB::ColumnWithTypeAndName(std::move(values), DB::make_intrusive<DB::DataTypeUInt64>(), "v")});
}

struct PreparedTable
{
    std::shared_ptr<DB::StorageMergeTree> storage;
    DB::StorageMetadataPtr metadata;
};

PreparedTable makeTable(
    const fs::path & root,
    size_t index,
    DB::ContextMutablePtr context,
    const DB::StorageInMemoryMetadata & metadata)
{
    const auto uuid = tableUuid(index);
    const auto relative = fs::path("db") / "store" / uuid.substr(0, 3) / uuid;
    const auto table_path = root / relative;
    fs::create_directories(table_path);

    auto settings = std::make_unique<DB::MergeTreeSettings>(context->getMergeTreeSettings());
    settings->set("index_granularity", DB::Field(UInt64(65536)));
    settings->set("index_granularity_bytes", DB::Field(UInt64(1073741824)));
    settings->set("min_rows_for_wide_part", DB::Field(UInt64(0)));
    settings->set("min_bytes_for_wide_part", DB::Field(UInt64(0)));
    settings->set("min_level_for_wide_part", DB::Field(UInt64(0)));
    settings->set("max_file_name_length", DB::Field(UInt64(0)));
    settings->set("replace_long_file_name_to_hash", DB::Field(true));
    settings->set("compress_marks", DB::Field(false));
    settings->set("compress_primary_key", DB::Field(false));
    settings->set("write_final_mark", DB::Field(true));
    settings->set("min_compress_block_size", DB::Field(UInt64(0)));
    settings->set("max_compress_block_size", DB::Field(UInt64(65536)));
    settings->set("default_compression_codec", DB::Field(std::string("LZ4")));
    settings->set("serialization_info_version", DB::Field(std::string("with_types")));

    auto storage = std::make_shared<DB::StorageMergeTree>(
        DB::StorageID("default", "wide_pack_writer"),
        withTrailingSlash(relative),
        metadata,
        DB::LoadingStrictnessLevel::ATTACH,
        context,
        /*date_column_name=*/"",
        DB::MergeTreeData::MergingParams{},
        std::move(settings));
    auto metadata_handle = storage->getInMemoryMetadataPtr(context, /*bypass_metadata_cache=*/ false);
    DB::StorageMetadataPtr metadata_snapshot = metadata_handle;
    return {std::move(storage), std::move(metadata_snapshot)};
}

void verifyPart(const DB::MergeTreeData::MutableDataPartPtr & part, const fs::path & expected)
{
    const fs::path actual = fs::canonical(part->getDataPartStorage().getFullPath());
    if (actual != expected || part->rows_count != rows || !DB::isWidePart(part))
        fail("published part path, row count, or Wide layout differs");
    size_t bin_files = 0;
    size_t mark_files = 0;
    for (const auto & entry : fs::directory_iterator(actual))
    {
        if (entry.path().extension() == ".bin")
        {
            if (entry.path().stem() == "pk" || entry.path().stem() == "v")
                fail("expected hashed Wide data-stream filenames");
            std::ifstream in(entry.path(), std::ios::binary);
            std::vector<UInt8> bytes((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
            size_t offset = 0;
            size_t frames = 0;
            while (offset < bytes.size())
            {
                if (bytes.size() - offset < 25 || bytes[offset + 16] != 0x82)
                    fail("expected native LZ4 framing for every Wide data block");
                const UInt32 compressed_size = static_cast<UInt32>(bytes[offset + 17])
                    | (static_cast<UInt32>(bytes[offset + 18]) << 8)
                    | (static_cast<UInt32>(bytes[offset + 19]) << 16)
                    | (static_cast<UInt32>(bytes[offset + 20]) << 24);
                if (compressed_size < 9 || compressed_size > bytes.size() - offset - 16)
                    fail("invalid native LZ4 frame length");
                offset += 16 + compressed_size;
                ++frames;
            }
            if (frames != 8)
                fail("expected eight 65536-byte LZ4 blocks in each data stream");
            ++bin_files;
        }
        if (entry.path().extension() == ".mrk2")
        {
            ++mark_files;
            if (entry.file_size() != 48)
                fail("expected one data mark and a terminal mark in each .mrk2 file");
        }
    }
    if (bin_files != 2 || mark_files != 2 || !fs::is_regular_file(actual / "checksums.txt"))
        fail("published part does not contain two hashed data streams, marks, and checksums");
}

int run(const Options & options)
{
    const auto oracle = readOracle(options.oracle);
    const auto block = makeBlock(oracle);
    fs::create_directories(options.output_root / "db" / "store");

    initializePools();
    auto shared_context = DB::Context::createShared();
    auto context = DB::Context::createGlobal(shared_context.get());
    context->makeGlobalContext();
    context->setConfig(new Poco::Util::MapConfiguration());
    context->setApplicationType(DB::Context::ApplicationType::LOCAL);
    context->setPath(withTrailingSlash(options.output_root));
    context->setTemporaryStoragePath(withTrailingSlash(options.output_root / "tmp"), 1073741824ULL);
    const auto metadata = makeMetadata(context);

    std::vector<PreparedTable> tables;
    tables.reserve(options.count);
    for (size_t i = 0; i < options.count; ++i)
        tables.push_back(makeTable(options.output_root, i, context, metadata));

    struct Result { UInt64 start; UInt64 end; std::string part; };
    std::vector<Result> results;
    results.reserve(options.count);
    for (size_t i = 0; i < options.count; ++i)
    {
        auto & table = tables[i];
        DB::BlockWithPartition with_partition(std::make_shared<DB::Block>(*block), DB::Row{});
        DB::MergeTreeDataWriter writer(*table.storage);
        const UInt64 start = monotonicNanoseconds();
        auto temporary = writer.writeTempPart(with_partition, table.metadata, context,
            /*may_have_leftover=*/ true, /*defer_fsync=*/ false);
        temporary->finalize();
        temporary->part->getDataPartStorage().commitTransaction();

        auto part = temporary->part;
        part->info = DB::MergeTreePartInfo("all", 1, 1, 0);
        part->setName("all_1_1_0");
        DB::MergeTreeData::Transaction transaction(*table.storage, nullptr);
        {
            auto lock = table.storage->lockParts();
            table.storage->renameTempPartAndAdd(part, transaction, lock, /*rename_in_transaction=*/ false);
            transaction.commit(lock);
        }
        temporary->prewarmCaches();
        const UInt64 end = monotonicNanoseconds();

        const fs::path output = fs::canonical(part->getDataPartStorage().getFullPath());
        verifyPart(part, output);
        results.push_back({start, end, output.string()});
    }

    std::cout << "{\"writes\":[";
    for (size_t i = 0; i < results.size(); ++i)
    {
        if (i)
            std::cout << ',';
        const auto & result = results[i];
        std::cout << "{\"start_ns\":" << result.start << ",\"end_ns\":" << result.end
                  << ",\"part\":\"" << jsonEscape(result.part) << "\"}";
    }
    std::cout << "]}\n";

    for (auto & table : tables)
        table.storage->flushAndShutdown();
    if (!options.keep)
    {
        std::error_code error;
        fs::remove_all(options.output_root, error);
        if (error)
            std::cerr << "output cleanup failed: " << error.message() << '\n';
    }
    return 0;
}
}

int main(int argc, char ** argv)
{
    try
    {
        DB::MainThreadStatus::getInstance();
        return run(parseOptions(argc, argv));
    }
    catch (const DB::Exception & exception)
    {
        std::cerr << exception.displayText() << '\n';
        return 1;
    }
    catch (const std::exception & exception)
    {
        std::cerr << exception.what() << '\n';
        return 1;
    }
}
'''


def build_cpp(ch: Path, build_dir: Path, out: Path, jobs: int):
    revision = matrix.SOURCE_REVISIONS["27.1"]
    require(phase.run(ch, "git", "rev-parse", "HEAD").strip() == revision, "wrong ClickHouse source revision")
    cache = (build_dir / "CMakeCache.txt").read_text().splitlines()
    root = next(line.split("=", 1)[1] for line in cache if line.startswith("CMAKE_HOME_DIRECTORY:"))
    require(Path(root).resolve() == ch and "CMAKE_BUILD_TYPE:STRING=Release" in cache,
            "wrong ClickHouse Release build tree")
    commands = phase.run(build_dir, "ninja", "-t", "commands", "clickhouse-read-rows").splitlines()
    require(not any("CLICKHOUSE_READ_ROWS_PROFILE=1" in line for line in commands),
            "use unprofiled ClickHouse objects")
    out.mkdir(parents=True, exist_ok=False)
    source = harness_source()
    obj = phase.compile_one(commands, build_dir, out, "read_rows.cpp", source)
    subprocess.run(phase.link_command(commands, out, [obj]), cwd=build_dir, check=True)
    binary = out / "clickhouse-read-rows"
    target = out / "clickhouse-wide-pack-writer"
    binary.rename(target)
    record = dict(revision=revision, harness=fingerprint(source), binary=digest(target),
                  measurements="writeTempPart+finalize+commit+publish+prewarm")
    (out / "build.json").write_text(json.dumps(record, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", type=Path, required=True)
    parser.add_argument("--build-dir", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--jobs", type=int, default=1, help="reserved for future independent compile units")
    args = parser.parse_args()
    require(args.jobs >= 1, "jobs must be positive")
    build_cpp(args.clickhouse.resolve(strict=True), args.build_dir.resolve(strict=True), args.output.resolve(), args.jobs)


if __name__ == "__main__":
    main()
