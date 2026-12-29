#include <algorithm>
#include <array>
#include <atomic>
#include <charconv>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <base/clickhouseGetEnv.h>
#include <cstring>
#include <exception>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iterator>
#include <iostream>
#include <limits>
#include <memory>
#include <mutex>
#include <sstream>
#include <stdexcept>
#include <string>
#include <string_view>
#include <thread>
#include <time.h>
#include <utility>
#include <vector>

#include <Access/MemoryAccessStorage.h>
#include <Access/AccessControl.h>
#include <Access/SettingsProfile.h>
#include <Columns/ColumnString.h>
#include <Columns/ColumnVector.h>
#include <Common/ThreadStatus.h>
#include <Common/typeid_cast.h>
#include <Core/Block.h>
#include <DataTypes/DataTypeString.h>
#include <DataTypes/DataTypesNumber.h>
#include <Databases/LoadingStrictnessLevel.h>
#include <IO/SharedThreadPools.h>
#include <Interpreters/Context.h>
#include <Parsers/ASTIdentifier.h>
#include <Poco/Util/MapConfiguration.h>
#include <Storages/KeyDescription.h>
#include <Storages/MergeTree/AlterConversions.h>
#include <Storages/MergeTree/InsertBlockInfo.h>
#include <Storages/MergeTree/LoadedMergeTreeDataPartInfoForReader.h>
#include <Storages/MergeTree/MergeTreeDataWriter.h>
#include <Storages/MergeTree/MergeTreePartInfo.h>
#include <Storages/MergeTree/IMergeTreeReader.h>
#include <Storages/MergeTree/MergeTreeIOSettings.h>
#include <Storages/MergeTree/MergeTreeSettings.h>
#include <Storages/StorageMergeTree.h>
#include <Storages/StorageInMemoryMetadata.h>

namespace fs = std::filesystem;
namespace
{
using Clock = std::chrono::steady_clock;
constexpr UInt64 idle_window_ns = 20000000ULL;
constexpr size_t index_granularity = 8192;
constexpr size_t max_fixture_payload_bytes = 64 * 1024 * 1024;
constexpr size_t max_fixture_row_bytes = 65536;

[[noreturn]] void fail(const std::string & message)
{
    throw std::runtime_error(message);
}

size_t parseSize(std::string_view value, std::string_view field)
{
    size_t parsed = 0;
    const auto result = std::from_chars(value.data(), value.data() + value.size(), parsed);
    if (value.empty() || result.ec != std::errc{} || result.ptr != value.data() + value.size())
        fail("invalid " + std::string(field) + ": " + std::string(value));
    return parsed;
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

struct FixtureRow
{
    UInt64 key;
    std::string payload;
};

struct Options
{
    fs::path root;
    std::string shape;
    size_t parts = 0;
    size_t rows_per_part = 0;
    size_t readers = 0;
    size_t rounds = 0;
    std::vector<FixtureRow> fixture;
    fs::path source_parts;
};

Options parseOptions(int argc, char ** argv)
{
    if (argc != 7)
        fail("usage: clickhouse-wide-merge <fresh-root> <shape:disjoint|partial|interleaved|fixture|fixture-parts> <parts> <rows-per-part> <readers> <rounds>");

    Options options;
    options.root = fs::absolute(argv[1]).lexically_normal();
    options.shape = argv[2];
    options.parts = parseSize(argv[3], "parts");
    options.rows_per_part = parseSize(argv[4], "rows-per-part");
    options.readers = parseSize(argv[5], "readers");
    options.rounds = parseSize(argv[6], "rounds");
    if (options.shape == "fixture-parts")
    {
        const char * source = clickhouseGetEnv("WIDE_MERGE_PARTS");
        if (!source || !*source || !fs::is_directory(fs::symlink_status(source)))
            fail("fixture-parts requires WIDE_MERGE_PARTS to name a local directory");
        options.source_parts = source;
        options.shape = "fixture";
    }
    if (options.shape != "disjoint" && options.shape != "partial" && options.shape != "interleaved" && options.shape != "fixture")
        fail("shape must be disjoint, partial, interleaved, or fixture");
    if (options.parts < 2 || options.parts > 32 || !options.rows_per_part || options.rows_per_part > 1048576
        || options.readers > 8 || options.rounds != 1)
        fail("require parts in 2..32, rows-per-part in 1..1048576, readers in 0..8, and rounds=1 (run one process per round)");
    if (options.rows_per_part > std::numeric_limits<size_t>::max() / options.parts)
        fail("total rows overflow size_t");
    if (fs::exists(options.root))
        fail("fresh root already exists: " + options.root.string());
    return options;
}

UInt64 keyFor(const Options & options, size_t part, size_t row)
{
    if (options.shape == "fixture")
        return options.fixture[part * options.rows_per_part + row].key;
    if (options.shape == "disjoint")
        return static_cast<UInt64>(part) * options.rows_per_part + row;
    if (options.shape == "partial")
        return static_cast<UInt64>(part) * (options.rows_per_part / 2) + row;
    return static_cast<UInt64>(row) * options.parts + part;
}

void encodeLittleEndian(UInt64 value, char * destination)
{
    for (size_t i = 0; i < sizeof(value); ++i)
        destination[i] = static_cast<char>((value >> (i * 8)) & 0xff);
}

UInt64 decodeLittleEndian(std::string_view bytes)
{
    if (bytes.size() < sizeof(UInt64))
        fail("binary String value ended inside UInt64");
    UInt64 value = 0;
    for (size_t i = 0; i < sizeof(value); ++i)
        value |= static_cast<UInt64>(static_cast<UInt8>(bytes[i])) << (i * 8);
    return value;
}

/// Read the fixture twice. The first pass validates every length and the total
/// payload budget before allocating any row payloads. The second pass repeats
/// the checks while loading, so a changed file cannot bypass the bounds.
void loadFixture(Options & options)
{
    const char * path = clickhouseGetEnv("WIDE_MERGE_FIXTURE");
    if (!path || !*path)
        fail("fixture shape requires WIDE_MERGE_FIXTURE to name a local binary file");
    if (!fs::is_regular_file(path))
        fail("WIDE_MERGE_FIXTURE must name a regular file");
    std::ifstream input(path, std::ios::binary);
    if (!input)
        fail("cannot open WIDE_MERGE_FIXTURE");

    const size_t rows = options.parts * options.rows_per_part;
    for (size_t pass = 0; pass < 2; ++pass)
    {
        size_t payload_bytes = 0;
        UInt64 previous_key = 0;
        for (size_t index = 0; index < rows; ++index)
        {
            std::array<char, 12> header{};
            if (!input.read(header.data(), header.size()))
                fail("fixture truncated inside row header");
            const UInt64 key = decodeLittleEndian(std::string_view(header.data(), 8));
            UInt32 length = 0;
            for (size_t byte = 0; byte < sizeof(length); ++byte)
                length |= static_cast<UInt32>(static_cast<UInt8>(header[8 + byte])) << (8 * byte);
            if (index % options.rows_per_part && key < previous_key)
                fail("fixture keys must be sorted within each part");
            previous_key = key;
            if (length > max_fixture_row_bytes || length > max_fixture_payload_bytes - payload_bytes)
                fail("fixture payload exceeds per-row or aggregate limit");
            payload_bytes += length;
            if (pass == 0)
            {
                std::array<char, 4096> discard{};
                size_t remaining = length;
                while (remaining)
                {
                    const size_t chunk = std::min(remaining, discard.size());
                    if (!input.read(discard.data(), chunk))
                        fail("fixture truncated inside row payload");
                    remaining -= chunk;
                }
            }
            else
            {
                std::string payload(length, '\0');
                if (length && !input.read(payload.data(), length))
                    fail("fixture truncated inside row payload");
                options.fixture.push_back({key, std::move(payload)});
            }
        }
        if (input.peek() != std::char_traits<char>::eof() || input.bad())
            fail("fixture has trailing bytes or could not be read");
        if (pass == 0)
        {
            input.clear();
            input.seekg(0);
            if (!input)
                fail("cannot rewind fixture");
            options.fixture.reserve(rows);
        }
    }

    const char * repeat = clickhouseGetEnv("WIDE_MERGE_REPEAT");
    if (!repeat)
        return;
    const size_t copies = parseSize(repeat, "fixture repeat");
    if (!copies || copies > 512 || options.rows_per_part > 1000000 / copies || rows > 4000000 / copies)
        fail("invalid fixture repeat");
    if (copies == 1)
        return;

    UInt64 maximum = 0;
    for (const auto & row : options.fixture)
        maximum = std::max(maximum, row.key);
    if (maximum > (std::numeric_limits<UInt64>::max() - (copies - 1)) / copies)
        fail("fixture key overflow");
    const UInt64 stride = maximum + 1;
    std::vector<FixtureRow> expanded;
    expanded.reserve(rows * copies);
    for (size_t part = 0; part < options.parts; ++part)
    {
        const size_t start = part * options.rows_per_part;
        size_t bytes = 0;
        for (size_t i = 0; i < options.rows_per_part; ++i)
            bytes += options.fixture[start + i].payload.size();
        if (bytes > (240ULL << 20) / copies)
            fail("fixture part exceeds expansion limit");
        for (size_t copy = 0; copy < copies; ++copy)
            for (size_t i = 0; i < options.rows_per_part; ++i)
            {
                const auto & original = options.fixture[start + i];
                expanded.push_back({original.key + copy * stride, original.payload});
            }
    }
    options.fixture = std::move(expanded);
    options.rows_per_part *= copies;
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
    columns.add(DB::ColumnDescription("v", DB::make_intrusive<DB::DataTypeString>()));
    metadata.setColumns(columns);
    auto key_ast = DB::ASTPtr(new DB::ASTIdentifier("pk"));
    metadata.sorting_key = DB::KeyDescription::getKeyFromAST(key_ast, metadata.columns, {}, context);
    metadata.primary_key = DB::KeyDescription::getKeyFromAST(key_ast->clone(), metadata.columns, {}, context);
    metadata.partition_key = DB::KeyDescription::getKeyFromAST(nullptr, metadata.columns, {}, context);
    return metadata;
}

struct ProbeTable
{
    std::shared_ptr<DB::StorageMergeTree> storage;
    DB::StorageMetadataPtr metadata;
};

ProbeTable makeTable(
    const fs::path & root,
    size_t index,
    DB::ContextMutablePtr context,
    const DB::StorageInMemoryMetadata & metadata,
    const Options & options)
{
    const auto uuid = tableUuid(index);
    const auto relative = fs::path("db") / "store" / uuid.substr(0, 3) / uuid;
    fs::create_directories(root / relative);
    // A separate control attaches copies of the SDK's physical source parts.
    // Never attach the original files or the already merged output.
    if (!options.source_parts.empty())
    {
        for (size_t i = 1; i <= options.parts; ++i)
        {
            const auto name = "all_" + std::to_string(i) + "_" + std::to_string(i) + "_0";
            const auto source = options.source_parts / name;
            const auto target = root / relative / name;
            if (!fs::is_directory(fs::symlink_status(source)) || !fs::create_directory(target))
                fail("expected a fresh destination and a regular input part directory");
            for (const auto & entry : fs::directory_iterator(source))
            {
                if (!fs::is_regular_file(entry.symlink_status()))
                    fail("expected only regular files in the input part");
                fs::copy_file(entry.path(), target / entry.path().filename());
            }
        }
    }

    auto settings = std::make_unique<DB::MergeTreeSettings>(context->getMergeTreeSettings());
    settings->set("index_granularity", DB::Field(UInt64(index_granularity)));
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
        DB::StorageID("default", "wide_merge_probe", DB::parseUUID(std::span<const UInt8>(
            reinterpret_cast<const UInt8 *>(uuid.data()), uuid.size()))),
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

DB::Block makeBlock(const Options & options, size_t part)
{
    auto keys = DB::ColumnUInt64::create();
    auto values = DB::ColumnString::create();
    keys->reserve(options.rows_per_part);
    values->reserve(options.rows_per_part);
    for (size_t row = 0; row < options.rows_per_part; ++row)
    {
        keys->insertValue(keyFor(options, part, row));
        if (options.shape == "fixture")
        {
            const auto & payload = options.fixture[part * options.rows_per_part + row].payload;
            values->insertData(payload.data(), payload.size());
        }
        else
        {
            std::array<char, 16> payload{};
            encodeLittleEndian(part, payload.data());
            encodeLittleEndian(row, payload.data() + 8);
            values->insertData(payload.data(), payload.size());
        }
    }
    return DB::Block{
        DB::ColumnWithTypeAndName(std::move(keys), DB::make_intrusive<DB::DataTypeUInt64>(), "pk"),
        DB::ColumnWithTypeAndName(std::move(values), DB::make_intrusive<DB::DataTypeString>(), "v")};
}

DB::MergeTreeData::MutableDataPartPtr writePart(
    const Options & options,
    size_t part_index,
    DB::Block block,
    const ProbeTable & table,
    DB::ContextMutablePtr context)
{
    DB::BlockWithPartition with_partition(std::make_shared<DB::Block>(std::move(block)), DB::Row{});
    DB::MergeTreeDataWriter writer(*table.storage);
    auto temporary = writer.writeTempPart(with_partition, table.metadata, context,
        /*may_have_leftover=*/ true, /*defer_fsync=*/ false);
    temporary->finalize();
    temporary->part->getDataPartStorage().commitTransaction();

    auto part = temporary->part;
    part->info = DB::MergeTreePartInfo("all", part_index + 1, part_index + 1, 0);
    part->setName("all_" + std::to_string(part_index + 1) + "_" + std::to_string(part_index + 1) + "_0");
    DB::MergeTreeData::Transaction transaction(*table.storage, nullptr);
    {
        auto lock = table.storage->lockParts();
        table.storage->renameTempPartAndAdd(part, transaction, lock, /*rename_in_transaction=*/ false);
        transaction.commit(lock);
    }
    temporary->prewarmCaches();
    if (!DB::isWidePart(part) || part->rows_count != options.rows_per_part)
        fail("writer did not publish the requested Wide source part");
    return part;
}

DB::MergeTreeReaderSettings readerSettings(const DB::ContextMutablePtr & context)
{
    auto settings = DB::MergeTreeReaderSettings::createFromSettings(context->getReadSettings());
    settings.checksum_on_read = true;
    settings.read_settings.local_fs_settings.method = DB::LocalFSReadMethod::pread;
    settings.read_settings.local_fs_settings.prefetch = false;
    settings.use_deserialization_prefixes_cache = false;
    settings.use_prefixes_deserialization_thread_pool = false;
    settings.use_asynchronous_read_from_pool = false;
    settings.load_marks_asynchronously = false;
    settings.can_read_part_without_marks = false;
    return settings;
}

DB::MergeTreeReaderPtr makeReader(
    const DB::MergeTreeData::DataPartPtr & part,
    const DB::NamesAndTypesList & columns,
    const DB::StorageSnapshotPtr & snapshot,
    const DB::MergeTreeSettingsPtr & storage_settings,
    const DB::ContextMutablePtr & context)
{
    const size_t marks = part->index_granularity->getMarksCountWithoutFinal();
    DB::MarkRanges ranges;
    if (marks)
        ranges.emplace_back(0, marks);
    auto part_info = std::make_shared<DB::LoadedMergeTreeDataPartInfoForReader>(
        part, std::make_shared<DB::AlterConversions>());
    auto settings = readerSettings(context);
    return DB::createMergeTreeReader(
        part_info, columns, snapshot, storage_settings, ranges, DB::VirtualFields{},
        nullptr, nullptr, nullptr, nullptr, settings, DB::ValueSizeMap{}, DB::ReadBufferFromFileBase::ProfileCallback{});
}

template <typename Validate>
size_t scanPart(
    DB::IMergeTreeReader & reader,
    const DB::MergeTreeData::DataPartPtr & part,
    DB::MutableColumns & columns,
    DB::Columns & shared_columns,
    Validate && validate)
{
    const size_t mark_count = part->index_granularity->getMarksCountWithoutFinal();
    if (!mark_count)
        fail("cannot scan an empty native MergeTree part");
    for (auto & column : columns)
        if (column && column->size())
            column->popBack(column->size());
    std::fill(shared_columns.begin(), shared_columns.end(), DB::ColumnPtr{});
    const size_t wanted = static_cast<size_t>(part->rows_count);
    const size_t rows = reader.readRows(0, mark_count, false, wanted, columns, shared_columns);
    if (rows != wanted || columns.empty() || !columns.front() || columns.front()->size() != rows)
        fail("native readRows returned an unexpected whole-part shape");
    for (const auto & shared : shared_columns)
        if (shared)
            fail("unexpected shared column with columns cache disabled");
    validate(rows, columns);
    return rows;
}

void verifySourceScan(
    DB::IMergeTreeReader & reader,
    const DB::MergeTreeData::DataPartPtr & part,
    DB::MutableColumns & columns,
    DB::Columns & shared_columns,
    const std::vector<UInt64> & key_oracle)
{
    const size_t rows = scanPart(reader, part, columns, shared_columns,
        [&](size_t count, const DB::MutableColumns & current)
        {
            if (count != key_oracle.size())
                fail("concurrent key-only source scan found an unexpected row count");
            if (const auto * keys = typeid_cast<const DB::ColumnUInt64 *>(current.front().get()))
            {
                if (std::memcmp(keys->getData().data(), key_oracle.data(), count * sizeof(UInt64)) != 0)
                    fail("concurrent key-only source scan differs from its contiguous key oracle");
            }
            else
            {
                for (size_t i = 0; i < count; ++i)
                    if (current.front()->getUInt(i) != key_oracle[i])
                        fail("concurrent key-only source scan differs from its key oracle");
            }
        });
    if (rows != key_oracle.size())
        fail("concurrent key-only source scan found an unexpected row count");
}

struct ScanInterval
{
    UInt64 start_ns = 0;
    UInt64 end_ns = 0;
};

struct ReaderResult
{
    UInt64 idle_scans = 0;
    UInt64 idle_ns = 0;
    UInt64 scans = 0;
    UInt64 first_ns = 0;
    UInt64 last_ns = 0;
    std::vector<ScanInterval> intervals;
    std::exception_ptr exception;
};

struct ReaderCoordination
{
    explicit ReaderCoordination(size_t readers_) : readers(readers_) {}
    std::mutex mutex;
    std::condition_variable condition;
    const size_t readers;
    size_t ready = 0;
    size_t idle_done = 0;
    bool idle_released = false;
    bool active_released = false;
    bool cancelled = false;
    std::atomic<bool> active_stop{false};
    std::atomic<UInt64> merge_start_ns{0};
    std::atomic<UInt64> merge_end_ns{0};
};

void runReaderWorker(
    const Options & options,
    const DB::MergeTreeData::DataPartPtr & source_part,
    const std::vector<UInt64> & key_oracle,
    const DB::StorageSnapshotPtr & snapshot,
    const DB::MergeTreeSettingsPtr & storage_settings,
    const DB::ContextMutablePtr & context,
    ReaderCoordination & coordination,
    ReaderResult & result)
{
    try
    {
        DB::ThreadStatus thread_status;
        const DB::NamesAndTypesList all_columns = source_part->getColumns();
        if (all_columns.empty() || all_columns.front().name != "pk")
            fail("source part does not start with pk");
        const DB::NamesAndTypesList key_column{all_columns.front()};
        auto reader = makeReader(source_part, key_column, snapshot, storage_settings, context);
        DB::MutableColumns columns;
        /// Preallocated buffers must match the actual part serialization, including Sparse.
        columns.emplace_back(all_columns.front().type->createColumn(*source_part->getSerialization("pk")));
        columns.front()->reserve(options.rows_per_part);
        DB::Columns shared_columns(1);

        /// Open and verify the independent source reader before either timing phase.
        verifySourceScan(*reader, source_part, columns, shared_columns, key_oracle);

        {
            std::unique_lock lock(coordination.mutex);
            ++coordination.ready;
            coordination.condition.notify_all();
            coordination.condition.wait(lock, [&] { return coordination.idle_released || coordination.cancelled; });
            if (coordination.cancelled)
                return;
        }

        const UInt64 idle_start = monotonicNanoseconds();
        const UInt64 idle_deadline = idle_start + idle_window_ns;
        while (monotonicNanoseconds() < idle_deadline)
        {
            verifySourceScan(*reader, source_part, columns, shared_columns, key_oracle);
            ++result.idle_scans;
        }
        result.idle_ns = monotonicNanoseconds() - idle_start;
        if (result.idle_ns < idle_window_ns || !result.idle_scans)
            fail("idle reader phase did not measure at least 20 ms and one full scan");

        {
            std::unique_lock lock(coordination.mutex);
            ++coordination.idle_done;
            coordination.condition.notify_all();
            coordination.condition.wait(lock, [&] { return coordination.active_released || coordination.cancelled; });
            if (coordination.cancelled)
                return;
        }

        while (!coordination.active_stop.load(std::memory_order_acquire))
        {
            const UInt64 start = monotonicNanoseconds();
            verifySourceScan(*reader, source_part, columns, shared_columns, key_oracle);
            const UInt64 end = monotonicNanoseconds();
            result.intervals.push_back({start, end});
        }
    }
    catch (...)
    {
        result.exception = std::current_exception();
        coordination.active_stop.store(true, std::memory_order_release);
        std::lock_guard lock(coordination.mutex);
        coordination.cancelled = true;
        coordination.condition.notify_all();
    }
}

struct ExpectedRow
{
    UInt64 key = 0;
    UInt64 part = 0;
    UInt64 row = 0;
};

std::vector<ExpectedRow> expectedRows(const Options & options)
{
    const size_t count = options.parts * options.rows_per_part;
    std::vector<ExpectedRow> expected;
    expected.reserve(count);
    for (size_t part = 0; part < options.parts; ++part)
        for (size_t row = 0; row < options.rows_per_part; ++row)
            expected.push_back({keyFor(options, part, row), part, row});
    std::stable_sort(expected.begin(), expected.end(), [](const ExpectedRow & lhs, const ExpectedRow & rhs)
    {
        return lhs.key < rhs.key;
    });
    return expected;
}

size_t readMergedPart(
    const DB::MergeTreeData::DataPartPtr & part,
    const DB::StorageSnapshotPtr & snapshot,
    const DB::MergeTreeSettingsPtr & storage_settings,
    const DB::ContextMutablePtr & context,
    DB::MergeTreeReaderPtr & reader,
    DB::MutableColumns & materialized,
    DB::Columns & shared)
{
    const DB::NamesAndTypesList columns = part->getColumns();
    if (columns.size() != 2 || columns.front().name != "pk" || std::next(columns.begin())->name != "v")
        fail("merged part physical schema differs from pk UInt64, v String");
    reader = makeReader(part, columns, snapshot, storage_settings, context);
    for (const auto & column : columns)
    {
        materialized.emplace_back(column.type->createColumn(*part->getSerialization(column.name)));
        materialized.back()->reserve(index_granularity);
    }
    shared.resize(columns.size());
    return scanPart(*reader, part, materialized, shared,
        [&](size_t count, const DB::MutableColumns & current)
        {
            if (current.size() != 2)
                fail("native readRows returned an unexpected merged column count");
            for (const auto & column : current)
                if (!column || column->size() != count)
                    fail("native readRows returned an unexpected merged column shape");
        });
}

void verifyMergedPartValues(
    const DB::MergeTreeData::DataPartPtr & part,
    size_t rows,
    const DB::MutableColumns & materialized,
    const std::vector<ExpectedRow> & expected,
    const Options & options)
{
    if (rows != expected.size() || part->rows_count != expected.size())
        fail("merged part row count differs from the exact expected merge");

    size_t checked = 0;
    for (size_t row = 0; row < rows; ++row)
    {
        const auto & want = expected[checked];
        if (materialized[0]->getUInt(row) != want.key)
            fail("merged part key or output ordering differs from the exact expected merge");
        const std::string_view payload = materialized[1]->getDataAt(row);
        if (options.shape == "fixture")
        {
            const auto & expected_payload = options.fixture[want.part * options.rows_per_part + want.row].payload;
            if (payload != std::string_view(expected_payload))
                fail("merged part binary String payload differs from the exact expected merge");
        }
        else if (payload.size() != 16 || decodeLittleEndian(payload.substr(0, 8)) != want.part
            || decodeLittleEndian(payload.substr(8, 8)) != want.row)
            fail("merged part binary String payload differs from the exact expected merge");
        ++checked;
    }
    if (checked != expected.size())
        fail("merged part row count differs from the exact expected merge");
}

UInt64 overlappingReaderNanoseconds(const std::vector<ReaderResult> & results, UInt64 start, UInt64 end, size_t & maximum)
{
    std::vector<std::pair<UInt64, int>> events;
    for (const auto & result : results)
        for (const auto & interval : result.intervals)
        {
            const UInt64 clipped_start = std::max(start, interval.start_ns);
            const UInt64 clipped_end = std::min(end, interval.end_ns);
            if (clipped_start < clipped_end)
            {
                events.emplace_back(clipped_start, 1);
                events.emplace_back(clipped_end, -1);
            }
        }
    std::sort(events.begin(), events.end());
    UInt64 overlap = 0;
    UInt64 previous = 0;
    size_t active = 0;
    size_t index = 0;
    maximum = 0;
    while (index < events.size())
    {
        const UInt64 at = events[index].first;
        if (active >= 2 && at > previous)
            overlap += at - previous;
        while (index < events.size() && events[index].first == at && events[index].second < 0)
        {
            --active;
            ++index;
        }
        while (index < events.size() && events[index].first == at)
        {
            ++active;
            ++index;
        }
        maximum = std::max(maximum, active);
        previous = at;
    }
    return overlap;
}

struct RoundResult
{
    UInt64 insert_ns = 0;
    UInt64 start_ns = 0;
    UInt64 end_ns = 0;
    UInt64 input_bytes = 0;
    UInt64 output_bytes = 0;
    size_t rows = 0;
    std::vector<ReaderResult> readers;
    UInt64 merge_ns = 0;
    UInt64 scan_ns = 0;
    UInt64 verify_ns = 0;
    size_t visible_parts = 0;
    UInt64 reader_overlap_ns = 0;
    size_t max_concurrent_readers = 0;
};

RoundResult runRound(const Options & options, size_t round)
{
    const fs::path root = options.root / ("round-" + std::to_string(round));
    fs::create_directories(root / "db" / "store");
    fs::create_directories(root / "tmp");

    initializePools();
    auto shared_context = DB::Context::createShared();
    auto context = DB::Context::createGlobal(shared_context.get());
    context->makeGlobalContext();
    auto config = new Poco::Util::MapConfiguration();
    context->setConfig(config);
    auto & access_control = context->getAccessControl();
    access_control.addMemoryStorage("wide_merge_probe_memory", /*allow_backup_=*/ false);
    auto profile = std::make_shared<DB::SettingsProfile>();
    profile->setName("default");
    const auto profile_id = access_control.insert(profile);
    (void)profile_id;
    context->setDefaultProfiles(*config);
    context->makeBackgroundContext(*config);
    context->setApplicationType(DB::Context::ApplicationType::LOCAL);
    context->setPath(withTrailingSlash(root));
    context->setTemporaryStoragePath(withTrailingSlash(root / "tmp"), 1073741824ULL);
    const auto in_memory_metadata = makeMetadata(context);
    auto table = makeTable(root, round + 1, context, in_memory_metadata, options);

    UInt64 insert_ns = 0;
    for (size_t part = 0; options.source_parts.empty() && part < options.parts; ++part)
    {
        // Materialize input outside the timed writer and publication interval.
        auto block = makeBlock(options, part);
        const UInt64 insert_start_ns = monotonicNanoseconds();
        writePart(options, part, std::move(block), table, context);
        insert_ns += monotonicNanoseconds() - insert_start_ns;
    }

    const auto input_parts = table.storage->getVisibleDataPartsVector(context);
    if (input_parts.size() != options.parts)
        fail("writer did not leave exactly the requested source parts visible before merge");
    for (size_t index = 0; index < input_parts.size(); ++index)
    {
        const auto expected_min_block = static_cast<Int64>(index + 1);
        if (input_parts[index]->info.min_block != expected_min_block || input_parts[index]->info.max_block != expected_min_block
            || input_parts[index]->rows_count != options.rows_per_part || !DB::isWidePart(input_parts[index]))
            fail("visible source parts are not the expected ordered Wide parts");
    }

    RoundResult result;
    result.insert_ns = insert_ns;
    result.rows = options.parts * options.rows_per_part;
    for (const auto & part : input_parts)
        result.input_bytes += part->getBytesOnDisk();

    auto metadata_handle = table.storage->getInMemoryMetadataPtr(context, false);
    DB::StorageMetadataPtr metadata = metadata_handle;
    const auto snapshot = table.storage->getStorageSnapshot(metadata, context);
    const auto storage_settings = table.storage->getSettings();
    std::vector<UInt64> source_key_oracle(options.rows_per_part);
    for (size_t row = 0; row < options.rows_per_part; ++row)
        source_key_oracle[row] = keyFor(options, 0, row);
    ReaderCoordination coordination(options.readers);
    result.readers.resize(options.readers);
    std::vector<std::thread> workers;
    workers.reserve(options.readers);
    for (size_t index = 0; index < options.readers; ++index)
    {
        workers.emplace_back([&, index]
        {
            runReaderWorker(options, input_parts.front(), source_key_oracle, snapshot, storage_settings,
                context, coordination, result.readers[index]);
        });
    }

    std::exception_ptr merge_failure;
    try
    {
        {
            std::unique_lock lock(coordination.mutex);
            coordination.condition.wait(lock, [&] { return coordination.ready == options.readers || coordination.cancelled; });
            if (coordination.cancelled)
                fail("a reader failed while preparing its immutable source reader");
            coordination.idle_released = true;
            coordination.condition.notify_all();
            coordination.condition.wait(lock, [&] { return coordination.idle_done == options.readers || coordination.cancelled; });
            if (coordination.cancelled)
                fail("a reader failed during the idle-speed measurement");
            coordination.active_released = true;
            coordination.condition.notify_all();
        }

        /// Readers have the same already-open and prewarmed source part throughout this real final merge.
        result.start_ns = monotonicNanoseconds();
        coordination.merge_start_ns.store(result.start_ns, std::memory_order_release);
        const bool optimized = table.storage->optimize(
            DB::ASTPtr{}, metadata, DB::ASTPtr{}, /*final=*/ true, /*deduplicate=*/ false,
            DB::Names{}, /*cleanup=*/ false, context);
        result.end_ns = monotonicNanoseconds();
        coordination.merge_end_ns.store(result.end_ns, std::memory_order_release);
        if (!optimized)
            fail("StorageMergeTree::optimize(final=true) declined the requested merge");
    }
    catch (...)
    {
        merge_failure = std::current_exception();
        if (!result.end_ns)
            result.end_ns = monotonicNanoseconds();
        coordination.merge_end_ns.store(result.end_ns, std::memory_order_release);
    }
    coordination.active_stop.store(true, std::memory_order_release);
    coordination.condition.notify_all();
    for (auto & worker : workers)
        if (worker.joinable())
            worker.join();
    if (merge_failure)
        std::rethrow_exception(merge_failure);
    for (const auto & reader : result.readers)
        if (reader.exception)
            std::rethrow_exception(reader.exception);
    if (result.end_ns < result.start_ns)
        fail("merge monotonic clock interval is invalid");
    result.merge_ns = result.end_ns - result.start_ns;

    const auto output_parts = table.storage->getVisibleDataPartsVector(context);
    result.visible_parts = output_parts.size();
    if (output_parts.size() != 1)
        fail("real final merge did not leave exactly one visible part");
    const auto & output_part = output_parts.front();
    if (!DB::isWidePart(output_part) || output_part->rows_count != result.rows)
        fail("real final merge output is not one Wide part with every input row");
    result.output_bytes = output_part->getBytesOnDisk();

    const auto expected = expectedRows(options);
    DB::MergeTreeReaderPtr merged_reader;
    DB::MutableColumns materialized;
    DB::Columns shared;
    const auto scan_start = monotonicNanoseconds();
    const size_t scanned_rows = readMergedPart(
        output_part, snapshot, storage_settings, context, merged_reader, materialized, shared);
    result.scan_ns = monotonicNanoseconds() - scan_start;
    if (!result.scan_ns)
        fail("native merged-part scan interval must be positive");

    const auto verify_start = monotonicNanoseconds();
    verifyMergedPartValues(output_part, scanned_rows, materialized, expected, options);
    result.verify_ns = monotonicNanoseconds() - verify_start;
    /// Tiny smoke fixtures may verify within one CLOCK_MONOTONIC tick on Darwin.

    for (auto & reader : result.readers)
    {
        for (const auto & interval : reader.intervals)
        {
            const UInt64 start = coordination.merge_start_ns.load(std::memory_order_acquire);
            const UInt64 end = coordination.merge_end_ns.load(std::memory_order_acquire);
            if (interval.start_ns >= start && interval.end_ns <= end)
            {
                if (!reader.scans)
                    reader.first_ns = interval.start_ns;
                reader.last_ns = interval.end_ns;
                ++reader.scans;
            }
        }
    }
    result.reader_overlap_ns = overlappingReaderNanoseconds(
        result.readers, result.start_ns, result.end_ns, result.max_concurrent_readers);
    return result;
}

void printResult(const RoundResult & result)
{
    std::cout << "{\"insert_ns\":" << result.insert_ns
              << ",\"merge_ns\":" << result.merge_ns
              << ",\"scan_ns\":" << result.scan_ns
              << ",\"verify_ns\":" << result.verify_ns
              << ",\"scan_scope\":\"retained_columns_v1\""
              << ",\"input_bytes\":" << result.input_bytes
              << ",\"output_bytes\":" << result.output_bytes
              << ",\"rows\":" << result.rows
              << ",\"visible_parts\":" << result.visible_parts
              << ",\"start_ns\":" << result.start_ns
              << ",\"end_ns\":" << result.end_ns
              << ",\"reader_overlap_ns\":" << result.reader_overlap_ns
              << ",\"max_concurrent_readers\":" << result.max_concurrent_readers
              << ",\"readers\":[";
    for (size_t index = 0; index < result.readers.size(); ++index)
    {
        if (index)
            std::cout << ',';
        const auto & reader = result.readers[index];
        std::cout << "{\"idle_scans\":" << reader.idle_scans
                  << ",\"idle_ns\":" << reader.idle_ns
                  << ",\"scans\":" << reader.scans
                  << ",\"first_ns\":" << reader.first_ns
                  << ",\"last_ns\":" << reader.last_ns << '}';
    }
    std::cout << "]}\n" << std::flush;
}

int run(const Options & options)
{
    fs::create_directories(options.root);
    for (size_t round = 0; round < options.rounds; ++round)
        printResult(runRound(options, round));
    return 0;
}
}

int main(int argc, char ** argv)
{
    try
    {
        DB::MainThreadStatus::getInstance();
        auto options = parseOptions(argc, argv);
        if (options.shape == "fixture")
            loadFixture(options);
        return run(options);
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
