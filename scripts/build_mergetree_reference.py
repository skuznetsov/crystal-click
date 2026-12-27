#!/usr/bin/env python3
"""Build the uninstrumented readRows harness against a clean ClickHouse checkout."""
import argparse
import os
from pathlib import Path
import subprocess

from compact_nested_read_rows import DEFAULT_SOURCE, SOURCE_REVISION, SOURCE_REVISIONS, source_revision

HARNESS = Path(__file__).resolve().parents[1] / "benchmarks/clickhouse_read_rows"


def build_environment():
    # ClickHouse PreLoad.cmake rejects flags inherited from other builds.
    env = os.environ.copy()
    for key in ("CFLAGS", "CXXFLAGS", "LDFLAGS", "CPPFLAGS"):
        env.pop(key, None)
    return env


def configure(source, build, clickhouse_source=DEFAULT_SOURCE, *, jemalloc=False):
    def git(*args):
        return subprocess.check_output(["git", "-C", source, *args], text=True).strip()

    revision = source_revision(clickhouse_source)
    if git("rev-parse", "HEAD") != revision:
        raise ValueError(f"expected ClickHouse revision {revision}")
    changes = git("status", "--porcelain", "--ignore-submodules=none")
    if changes:
        raise ValueError(f"use a clean ClickHouse tree with unmodified submodules. First change: {changes.splitlines()[0]}")
    build.mkdir(parents=True, exist_ok=False)
    subprocess.run([
        "cmake", "-S", source, "-B", build, "-G", "Ninja",
        f"-DCMAKE_PROJECT_ClickHouse_INCLUDE={HARNESS / 'register.cmake'}",
        "-DCMAKE_BUILD_TYPE=Release", "-DCLICKHOUSE_READ_ROWS_PROFILE=OFF",
        "-DENABLE_LIBRARIES=OFF", "-DENABLE_TESTS=OFF", "-DENABLE_BENCHMARKS=OFF",
        "-DENABLE_THINLTO=OFF", "-DENABLE_RUST=OFF",
        "-DENABLE_JEMALLOC=" + ("ON" if jemalloc else "OFF"),
        "-DENABLE_EMBEDDED_COMPILER=OFF", "-DCOMPILER_CACHE=disabled",
        f"-DCMAKE_C_COMPILER={os.environ.get('CC', 'clang')}",
        f"-DCMAKE_CXX_COMPILER={os.environ.get('CXX', 'clang++')}",
    ], check=True, env=build_environment())
    # CMake can disable a requested allocator on an unsupported target.
    config = (build / "includes/configs/config.h").read_text().splitlines()
    expected = f"#define USE_JEMALLOC {int(jemalloc)}"
    if expected not in config:
        raise ValueError(f"unexpected ClickHouse allocator, expected {expected}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="pinned checkout with dependencies")
    parser.add_argument("build", type=Path, help="new out-of-tree build directory")
    parser.add_argument("--clickhouse-source", choices=SOURCE_REVISIONS, default=DEFAULT_SOURCE,
                        help="pinned ClickHouse source to build")
    parser.add_argument("--jemalloc", action="store_true", help="enable ClickHouse's jemalloc build configuration")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--configure-only", action="store_true")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    source, build = args.source.absolute(), args.build.absolute()
    if build.resolve().is_relative_to(source.resolve(strict=True)):
        parser.error("keep the build outside the ClickHouse checkout")
    configure(source, build, args.clickhouse_source, jemalloc=args.jemalloc)
    if not args.configure_only:
        subprocess.run(["cmake", "--build", build, "--target", "clickhouse-read-rows",
                        "--parallel", str(args.jobs)], check=True, env=build_environment())
        print((build / "read_rows/clickhouse-read-rows").resolve(strict=True))


if __name__ == "__main__":
    main()
