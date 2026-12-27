#pragma once

#include <array>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <ostream>

// Single-threaded matrix reader only. No allocation or formatting in the hooks.
// A nested event contributes its own time and is subtracted from its parent.
namespace WidePhases
{
using Clock = std::chrono::steady_clock;
enum class Op : std::size_t { Checksum, Lz4, Copy, Staging, Pread, Direct, Alloc, Free, Realloc, NewAlloc, NewFree, Reader, Prefix, Stream, Init, Data, Estimate, Pipeline, Count };
struct Stat
{
    std::uint64_t ns = 0;
    std::uint64_t calls = 0;
    std::uint64_t bytes = 0;
};

class Timer;
struct Counters
{
    std::array<Stat, static_cast<std::size_t>(Op::Count)> stats{};
    Timer * current = nullptr;

    void write(std::ostream & stream) const
    {
        static constexpr std::array names{"checksum", "lz4", "copy", "staging", "pread", "direct", "alloc", "free", "realloc", "new_alloc", "new_free", "reader", "prefix", "stream", "init", "data", "estimate", "pipeline"};
        static_assert(names.size() == static_cast<std::size_t>(Op::Count));
        stream << ",\"wide_phases\":{";
        for (std::size_t i = 0; i < names.size(); ++i)
        {
            const auto & value = stats[i];
            stream << (i ? ",\"" : "\"") << names[i] << "\":{\"ns\":" << value.ns
                   << ",\"calls\":" << value.calls << ",\"bytes\":" << value.bytes << '}';
        }
        stream << '}';
    }
};

inline thread_local Counters * active = nullptr;

struct Scope
{
    explicit Scope(Counters & counters) : previous(active) { active = &counters; }
    Scope(const Scope &) = delete;
    Scope & operator=(const Scope &) = delete;
    void stop() const { active = previous; }
    ~Scope() { stop(); }

private:
    Counters * previous;
};

inline void add(Op op, std::size_t bytes)
{
    if (active)
    {
        auto & stat = active->stats[static_cast<std::size_t>(op)];
        ++stat.calls;
        stat.bytes += bytes;
    }
}

class Timer
{
public:
    explicit Timer(Op op_, std::size_t bytes_ = 0) : counters(active), op(op_), bytes(bytes_)
    {
        if (counters)
        {
            parent = counters->current;
            counters->current = this;
            started = Clock::now();
        }
    }

    Timer(const Timer &) = delete;
    Timer & operator=(const Timer &) = delete;
    ~Timer() { finish(); }
    void finish() { finish(bytes); }
    void finish(std::size_t actual_bytes)
    {
        if (!counters)
            return;
        const auto elapsed = static_cast<std::uint64_t>(
            std::chrono::duration_cast<std::chrono::nanoseconds>(Clock::now() - started).count());
        auto & stat = counters->stats[static_cast<std::size_t>(op)];
        stat.ns += elapsed - nested;
        ++stat.calls;
        stat.bytes += actual_bytes;
        if (parent)
            parent->nested += elapsed;
        counters->current = parent;
        counters = nullptr;
    }

private:
    Counters * counters;
    Timer * parent = nullptr;
    Clock::time_point started;
    Op op;
    std::size_t bytes;
    std::uint64_t nested = 0;
};
}
