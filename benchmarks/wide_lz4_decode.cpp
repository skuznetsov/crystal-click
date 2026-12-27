#include <Compression/LZ4_decompress_faster.h>
#include <lz4.h>

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

namespace LZ4
{
bool decompress_shortcopy(const char * source, char * dest, std::size_t source_size, std::size_t dest_size);
bool decompress_grow(const char * source, char * dest, std::size_t source_size, std::size_t dest_size);
bool decompress_both(const char * source, char * dest, std::size_t source_size, std::size_t dest_size);
}

namespace
{
struct Frame
{
    std::vector<char> compressed;
    std::size_t output_size = 0;
    std::vector<char> output;
};

std::uint32_t read32(const std::vector<char> & bytes, std::size_t at)
{
    return static_cast<std::uint8_t>(bytes[at])
        | (static_cast<std::uint32_t>(static_cast<std::uint8_t>(bytes[at + 1])) << 8)
        | (static_cast<std::uint32_t>(static_cast<std::uint8_t>(bytes[at + 2])) << 16)
        | (static_cast<std::uint32_t>(static_cast<std::uint8_t>(bytes[at + 3])) << 24);
}

std::vector<char> read_file(const std::string & path)
{
    std::ifstream input(path, std::ios::binary);
    if (!input)
        throw std::runtime_error("cannot read file: " + path);
    return {std::istreambuf_iterator<char>(input), std::istreambuf_iterator<char>()};
}

std::vector<Frame> parse_frames(const std::vector<char> & bytes)
{
    std::vector<Frame> frames;
    std::size_t at = 0;
    while (at < bytes.size())
    {
        if (bytes.size() - at < 25 || static_cast<std::uint8_t>(bytes[at + 16]) != 0x82)
            throw std::runtime_error("bad or truncated ClickHouse LZ4 frame header");
        const auto compressed_size = read32(bytes, at + 17);
        const auto output_size = read32(bytes, at + 21);
        if (compressed_size < 9 || output_size != 65536 || compressed_size > bytes.size() - at - 16)
            throw std::runtime_error("invalid ClickHouse LZ4 frame sizes");
        const auto payload_size = compressed_size - 9;
        Frame frame;
        frame.compressed.assign(bytes.begin() + static_cast<std::ptrdiff_t>(at + 25),
                                bytes.begin() + static_cast<std::ptrdiff_t>(at + 25 + payload_size));
        frame.compressed.resize(payload_size + LZ4::ADDITIONAL_BYTES_AT_END_OF_BUFFER, 0);
        frame.output_size = output_size;
        frame.output.resize(output_size + LZ4::ADDITIONAL_BYTES_AT_END_OF_BUFFER);
        frames.push_back(std::move(frame));
        at += 16 + compressed_size;
    }
    if (frames.empty())
        throw std::runtime_error("stream contains no frames");
    return frames;
}

template <auto decoder>
bool ch(Frame & frame)
{
    return decoder(frame.compressed.data(), frame.output.data(),
                   frame.compressed.size() - LZ4::ADDITIONAL_BYTES_AT_END_OF_BUFFER,
                   frame.output_size);
}

int library(Frame & frame)
{
    return LZ4_decompress_safe(frame.compressed.data(), frame.output.data(),
                               static_cast<int>(frame.compressed.size() - LZ4::ADDITIONAL_BYTES_AT_END_OF_BUFFER),
                               static_cast<int>(frame.output_size));
}

template <typename Decoder>
void verify_decoder(std::vector<Frame> & frames, const std::vector<char> & expected,
                    Decoder decoder, const char * name)
{
    std::size_t at = 0;
    for (auto & frame : frames)
    {
        if (!decoder(frame))
            throw std::runtime_error(std::string(name) + " rejected a fixture frame");
        if (at + frame.output_size > expected.size()
            || !std::equal(expected.begin() + static_cast<std::ptrdiff_t>(at),
                           expected.begin() + static_cast<std::ptrdiff_t>(at + frame.output_size), frame.output.begin()))
            throw std::runtime_error(std::string(name) + " frame bytes differ from matching RowBinary oracle values");
        at += frame.output_size;
    }
    if (at != expected.size())
        throw std::runtime_error(std::string(name) + " byte count differs from matching RowBinary oracle values");
}

template <typename Decoder>
double time_passes(std::vector<Frame> & frames, std::size_t iterations, Decoder decoder)
{
    const auto started = std::chrono::steady_clock::now();
    std::uint64_t sink = 0;
    for (std::size_t iteration = 0; iteration < iterations; ++iteration)
        for (auto & frame : frames)
        {
            if (!decoder(frame))
                throw std::runtime_error("decoder rejected a fixture frame");
            sink += static_cast<std::uint8_t>(frame.output[iteration % frame.output_size]);
        }
    const auto finished = std::chrono::steady_clock::now();
    if (sink == UINT64_MAX)
        std::cerr << sink;
    return std::chrono::duration<double, std::nano>(finished - started).count() / iterations;
}
}

int main(int argc, char ** argv)
try
{
    if (argc != 5)
        throw std::runtime_error("usage: wide_lz4_decode STREAM.bin ORACLE_VALUES.raw ITERATIONS ROUND");
    auto frames = parse_frames(read_file(argv[1]));
    const auto expected = read_file(argv[2]);
    const auto iterations = std::stoull(argv[3]);
    const std::size_t round = std::stoull(argv[4]);
    if (!iterations)
        throw std::runtime_error("iterations must be positive");
    const auto total_output = expected.size();
    using Decoder = bool (*)(Frame &);
    constexpr Decoder decoders[] = {
        ch<LZ4::decompress>, ch<LZ4::decompress_shortcopy>, ch<LZ4::decompress_grow>,
        ch<LZ4::decompress_both>, [](Frame & f) { return library(f) == static_cast<int>(f.output_size); }};
    constexpr const char * names[] = {"ch_custom", "ch_shortcopy", "ch_grow", "ch_both", "library"};
    constexpr int base[] = {0, 1, 4, 2, 3};
    double times[5]{};
    std::cout << "{\"frames\":" << frames.size() << ",\"decoded_bytes\":" << total_output
              << ",\"iterations\":" << iterations << ",\"order\":[";
    for (int i = 0; i < 5; ++i)
    {
        const auto mode = (base[round % 10 < 5 ? i : 4 - i] + round) % 5;
        std::cout << (i ? ",\"" : "\"") << names[mode] << '"';
        for (auto & frame : frames)
            std::fill(frame.output.begin(), frame.output.end(), static_cast<char>(0xa5));
        verify_decoder(frames, expected, decoders[mode], names[mode]);
        times[mode] = time_passes(frames, iterations, decoders[mode]);
        verify_decoder(frames, expected, decoders[mode], names[mode]);
    }
    std::cout << "]";
    for (int i = 0; i < 5; ++i)
        std::cout << ",\"" << names[i] << "_ns_per_pass\":" << times[i];
    std::cout << ",\"outputs_match_oracle\":true}\n";
}
catch (const std::exception & error)
{
    std::cerr << error.what() << '\n';
    return 1;
}
