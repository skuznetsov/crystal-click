#!/usr/bin/env python3
"""Generate narrow ClickHouse allocator timers for the wide phase profile.

The generated timers cover ClickHouse's Allocator, its separate memory-tracking
allocator, and AlignedBuffer's direct aligned allocation calls. This is not a
process-wide allocation hook: unrelated raw libc calls remain outside this
generator's coverage. The aligned Allocator::realloc fallback is recorded as
its underlying Alloc and Free calls; AlignedBuffer does not retain a length, so
its Free byte count is zero.
"""

from __future__ import annotations


PATHS = (
    "src/Common/Allocator.cpp",
    "src/Common/AllocatorWithMemoryTracking.cpp",
    "src/Common/AlignedBuffer.cpp",
)


def _replace_once(path: str, source: str, anchor: str, replacement: str) -> str:
    count = source.count(anchor)
    if count != 1:
        raise ValueError(
            f"{path}: expected one instrumentation anchor, found {count}: {anchor!r}"
        )
    return source.replace(anchor, replacement, 1)


def _add_include(path: str, source: str, anchor: str) -> str:
    if "#include <WidePhases.h>" in source or "WidePhases::Timer" in source:
        raise ValueError(f"{path}: source already contains wide phase instrumentation")
    return _replace_once(
        path,
        source,
        anchor,
        anchor + "#include <WidePhases.h>\n",
    )


def _instrument_allocator(path: str, source: str) -> str:
    source = _add_include(path, source, "#include <Common/Allocator.h>\n")
    source = _replace_once(
        path,
        source,
        """        if constexpr (clear_memory)
            buf = __real_calloc(size, 1);
        else
            buf = __real_malloc(size);""",
        """        {
            WidePhases::Timer timer(WidePhases::Op::Alloc, size);
            if constexpr (clear_memory)
                buf = __real_calloc(size, 1);
            else
                buf = __real_malloc(size);
            const int saved_errno = errno;
            timer.finish();
            errno = saved_errno;
        }""",
    )
    source = _replace_once(
        path,
        source,
        "        int res = __real_posix_memalign(&buf, alignment, size);",
        """        int res;
        {
            const int saved_errno = errno;
            WidePhases::Timer timer(WidePhases::Op::Alloc, size);
            res = __real_posix_memalign(&buf, alignment, size);
            timer.finish();
            errno = saved_errno;
        }""",
    )
    source = _replace_once(
        path,
        source,
        "void freeImpl(void * buf)\n{\n    __real_free(buf);\n}",
        """void freeImpl(void * buf, size_t size)
{
    WidePhases::Timer timer(WidePhases::Op::Free, size);
    __real_free(buf);
    const int saved_errno = errno;
    timer.finish();
    errno = saved_errno;
}""",
    )
    source = _replace_once(
        path,
        source,
        "        freeImpl(buf);",
        "        freeImpl(buf, size);",
    )
    source = _replace_once(
        path,
        source,
        "        void * new_buf = __real_realloc(buf, new_size);",
        """        void * new_buf;
        {
            WidePhases::Timer timer(WidePhases::Op::Realloc, new_size);
            new_buf = __real_realloc(buf, new_size);
            const int saved_errno = errno;
            timer.finish();
            errno = saved_errno;
        }""",
    )
    source = _replace_once(
        path,
        source,
        "#include <Common/Allocator.h>\n",
        "#include <Common/Allocator.h>\n#include <cerrno>\n",
    )
    return source


def _instrument_allocator_with_memory_tracking(path: str, source: str) -> str:
    source = _add_include(path, source, "#include <cstdlib>\n")
    source = _replace_once(
        path,
        source,
        "        const int res = __real_posix_memalign(&p, alignment, bytes);",
        """        int res;
        {
            const int saved_errno = errno;
            WidePhases::Timer timer(WidePhases::Op::Alloc, bytes);
            res = __real_posix_memalign(&p, alignment, bytes);
            timer.finish();
            errno = saved_errno;
        }""",
    )
    source = _replace_once(
        path,
        source,
        "        p = __real_malloc(bytes);",
        """        {
            WidePhases::Timer timer(WidePhases::Op::Alloc, bytes);
            p = __real_malloc(bytes);
            const int saved_errno = errno;
            timer.finish();
            errno = saved_errno;
        }""",
    )
    source = _replace_once(
        path,
        source,
        "    __real_free(p);",
        """    WidePhases::Timer timer(WidePhases::Op::Free, bytes);
    __real_free(p);
    const int saved_errno = errno;
    timer.finish();
    errno = saved_errno;""",
    )
    return _replace_once(
        path,
        source,
        "#include <cstdlib>\n",
        "#include <cstdlib>\n#include <cerrno>\n",
    )


def _instrument_aligned_buffer(path: str, source: str) -> str:
    source = _add_include(path, source, "#include <Common/AlignedBuffer.h>\n")
    source = _replace_once(
        path,
        source,
        "    int res = alignedPosixMemalign(&new_buf, alignment, size);",
        """    int res;
    {
        const int saved_errno = errno;
        WidePhases::Timer timer(WidePhases::Op::Alloc, size);
        res = alignedPosixMemalign(&new_buf, alignment, size);
        timer.finish();
        errno = saved_errno;
    }""",
    )
    source = _replace_once(
        path,
        source,
        "    if (buf)\n        alignedFree(buf);",
        """    if (buf)
    {
        WidePhases::Timer timer(WidePhases::Op::Free);
        alignedFree(buf);
        const int saved_errno = errno;
        timer.finish();
        errno = saved_errno;
    }""",
    )
    source = _replace_once(
        path,
        source,
        "#include <Common/AlignedBuffer.h>\n",
        "#include <Common/AlignedBuffer.h>\n#include <cerrno>\n",
    )
    return source


def instrument(path: str, source: str) -> str:
    """Return `source` with timers around its direct allocation primitives.

    Every expected source anchor must occur exactly once. This rejects changed
    ClickHouse implementations instead of silently returning partial coverage.
    """
    if path == "src/Common/Allocator.cpp":
        return _instrument_allocator(path, source)
    if path == "src/Common/AllocatorWithMemoryTracking.cpp":
        return _instrument_allocator_with_memory_tracking(path, source)
    if path == "src/Common/AlignedBuffer.cpp":
        return _instrument_aligned_buffer(path, source)
    raise ValueError(f"unsupported ClickHouse allocation source: {path}")
