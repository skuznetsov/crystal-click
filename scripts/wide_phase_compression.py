"""Generate benchmark-only ClickHouse phase instrumentation for Wide reads.

The caller supplies pristine source text from one of the pinned ClickHouse
trees. Every edit is anchored to the expected source shape and raises
``ValueError`` if an anchor is missing or ambiguous.
"""

from __future__ import annotations


PATHS = (
    "src/Compression/CompressedReadBufferBase.cpp",
    "src/Compression/CompressedReadBufferFromFile.cpp",
    "src/Compression/CompressionCodecLZ4.cpp",
    "src/IO/ReadBufferFromFileDescriptor.cpp",
)


def _replace_once(source: str, old: str, new: str, label: str) -> str:
    count = source.count(old)
    if count != 1:
        raise ValueError(f"{label}: expected one anchor, found {count}")
    return source.replace(old, new, 1)


def _replace_count(source: str, old: str, new: str, expected: int, label: str) -> str:
    count = source.count(old)
    if count != expected:
        raise ValueError(f"{label}: expected {expected} anchors, found {count}")
    return source.replace(old, new)


def _add_include(source: str, path: str) -> str:
    if "#include <WidePhases.h>" in source:
        raise ValueError(f"{path}: source already contains WidePhases.h")
    index = source.find("#include ")
    if index < 0:
        raise ValueError(f"{path}: no include anchor")
    return source[:index] + "#include <WidePhases.h>\n" + source[index:]


def _instrument_checksum_and_staging(source: str) -> str:
    source = _replace_once(
        source,
        "    auto calculated_checksum = CityHash_v1_0_2::CityHash128(data, size);",
        """    auto calculated_checksum = [&]
    {
        WidePhases::Timer timer(WidePhases::Op::Checksum, size);
        auto value = CityHash_v1_0_2::CityHash128(data, size);
        timer.finish();
        return value;
    }();""",
        "CityHash128 validation",
    )

    source = _replace_once(
        source,
        "        compressed_in->readStrict(own_compressed_buffer.data(), size_header_plus_checksum);",
        """        {
            WidePhases::Timer timer(WidePhases::Op::Staging, size_header_plus_checksum);
            compressed_in->readStrict(own_compressed_buffer.data(), size_header_plus_checksum);
            timer.finish();
        }""",
        "compressed header staging",
    )
    source = _replace_once(
        source,
        "            memcpy(own_compressed_buffer.data(), compressed_in->position() - size_header_plus_checksum, size_header_plus_checksum);",
        """            {
                WidePhases::Timer timer(WidePhases::Op::Staging, size_header_plus_checksum);
                memcpy(own_compressed_buffer.data(), compressed_in->position() - size_header_plus_checksum, size_header_plus_checksum);
                timer.finish();
            }""",
        "compressed header copy",
    )

    if "void readCompressedBlockIntoBuffer(" in source:
        source = _replace_once(
            source,
            "        in.readBigStrict(buffer.data() + offset, size);",
            """        {
            WidePhases::Timer timer(WidePhases::Op::Staging, size);
            in.readBigStrict(buffer.data() + offset, size);
            timer.finish();
        }""",
            "compressed frame staging read",
        )
        source = _replace_once(
            source,
            "        const size_t read_bytes = in.readBig(buffer.data() + filled, grown - filled);",
            """        size_t read_bytes;
        {
            WidePhases::Timer timer(WidePhases::Op::Staging, grown - filled);
            read_bytes = in.readBig(buffer.data() + filled, grown - filled);
            timer.finish(read_bytes);
        }""",
            "grown compressed frame staging read",
        )
    else:
        source = _replace_once(
            source,
            "        compressed_in->readBigStrict(own_compressed_buffer.data(), size_header_plus_checksum + size_compressed_without_checksum - header_size);",
            """        {
            const size_t staging_size = size_header_plus_checksum + size_compressed_without_checksum - header_size;
            WidePhases::Timer timer(WidePhases::Op::Staging, staging_size);
            compressed_in->readBigStrict(own_compressed_buffer.data(), staging_size);
            timer.finish();
        }""",
            "whole compressed frame staging",
        )
        source = _replace_once(
            source,
            "        compressed_in->readBigStrict(own_compressed_buffer.data() + size_header_plus_checksum, size_compressed_without_checksum - header_size);",
            """        {
            const size_t staging_size = size_compressed_without_checksum - header_size;
            WidePhases::Timer timer(WidePhases::Op::Staging, staging_size);
            compressed_in->readBigStrict(own_compressed_buffer.data() + size_header_plus_checksum, staging_size);
            timer.finish();
        }""",
            "compressed payload staging",
        )

    return source


def _instrument_buffered_copies(source: str) -> str:
    old_signature = "size_t CompressedReadBufferFromFile::readBig(char * to, size_t n)"
    if old_signature in source:
        signature = old_signature
        expected_reads = 3
    else:
        signature = "size_t CompressedReadBufferFromFile::readBigWithPadding(char * to, size_t n, size_t padding)"
        expected_reads = 4

    source = _replace_once(
        source,
        signature + "\n{\n    try\n    {\n        size_t bytes_read = 0;",
        signature
        + "\n{\n    try\n    {\n        size_t bytes_read = 0;\n"
        + "        auto copy_buffered = [this](char * destination, size_t length)\n"
        + "        {\n"
        + "            /// Time only the prefix already buffered; leave any refill outside the phase.\n"
        + "            const size_t buffered = std::min(length, available());\n"
        + "            if (buffered == 0)\n"
        + "                return read(destination, length);\n"
        + "            {\n"
        + "                WidePhases::Timer timer(WidePhases::Op::Copy, buffered);\n"
        + "                const size_t copied = read(destination, buffered);\n"
        + "                timer.finish(copied);\n"
        + "                if (copied != buffered || buffered == length)\n"
        + "                    return copied;\n"
        + "                return copied + read(destination + copied, length - copied);\n"
        + "            }\n"
        + "        };",
        "decompressed read entry",
    )
    source = _replace_count(
        source,
        "bytes_read += read(",
        "bytes_read += copy_buffered(",
        expected_reads,
        "decompressed buffered copies",
    )
    return _replace_once(
        source,
        "                decompressTo(to + bytes_read, size_decompressed, size_compressed_without_checksum);",
        """                decompressTo(to + bytes_read, size_decompressed, size_compressed_without_checksum);
                WidePhases::add(WidePhases::Op::Direct, size_decompressed);""",
        "direct decompression into destination",
    )


def _instrument_lz4(source: str) -> str:
    safe_call = "const int decoded_size = LZ4_decompress_safe(source, dest, static_cast<int>(source_size), static_cast<int>(uncompressed_size));"
    source = _replace_once(
        source,
        safe_call,
        """int decoded_size;
        {
            WidePhases::Timer timer(WidePhases::Op::Lz4, uncompressed_size);
            decoded_size = LZ4_decompress_safe(source, dest, static_cast<int>(source_size), static_cast<int>(uncompressed_size));
            timer.finish();
        }""",
        "library LZ4 decode",
    )

    stat_call = "    bool success = LZ4::decompress(source, dest, source_size, uncompressed_size, lz4_stat);"
    if stat_call in source:
        source = _replace_once(
            source,
            stat_call,
            """    bool success;
    {
        WidePhases::Timer timer(WidePhases::Op::Lz4, uncompressed_size);
        success = LZ4::decompress(source, dest, source_size, uncompressed_size, lz4_stat);
        timer.finish();
    }""",
            "ClickHouse LZ4 decode with statistics",
        )
    else:
        source = _replace_once(
            source,
            "    if (!LZ4::decompress(source, dest, source_size, uncompressed_size))",
            """    bool success;
    {
        WidePhases::Timer timer(WidePhases::Op::Lz4, uncompressed_size);
        success = LZ4::decompress(source, dest, source_size, uncompressed_size);
        timer.finish();
    }
    if (!success)""",
            "ClickHouse LZ4 decode",
        )
    return source


def _instrument_pread(source: str) -> str:
    for call, label in (
        ("res = preadNoWait(fd, to + bytes_read, to_read, offset + bytes_read);", "nonblocking pread"),
        ("res = platformPRead(fd, to + bytes_read, to_read, offset + bytes_read);", "pread"),
    ):
        timed_call = """{
                        const int errno_before_profile = errno;
                        WidePhases::Timer timer(WidePhases::Op::Pread, to_read);
                        errno = errno_before_profile;
                        """ + call + "\n" + """                        const int errno_after_syscall = errno;
                        timer.finish(res > 0 ? static_cast<size_t>(res) : 0);
                        errno = errno_after_syscall;
                    }"""
        source = _replace_once(source, call, timed_call, label)
    return source


def instrument(path: str, source: str) -> str:
    """Return one instrumented source file, rejecting unknown paths or anchors."""
    if path not in PATHS:
        raise ValueError(f"unsupported ClickHouse source path: {path}")
    source = _add_include(source, path)

    if path == "src/Compression/CompressedReadBufferBase.cpp":
        return _instrument_checksum_and_staging(source)
    if path == "src/Compression/CompressedReadBufferFromFile.cpp":
        return _instrument_buffered_copies(source)
    if path == "src/Compression/CompressionCodecLZ4.cpp":
        return _instrument_lz4(source)
    if path == "src/IO/ReadBufferFromFileDescriptor.cpp":
        return _instrument_pread(source)
    raise AssertionError("PATHS and instrument dispatch are out of sync")
