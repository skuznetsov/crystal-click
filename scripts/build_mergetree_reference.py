#!/usr/bin/env python3
"""Build the uninstrumented readRows harness against a clean ClickHouse checkout."""
import argparse
import os
from pathlib import Path
import subprocess

from compact_nested_read_rows import SOURCE_REVISION

HARNESS = Path(__file__).resolve().parents[1] / "benchmarks/clickhouse_read_rows"


def build_environment():
    # ClickHouse PreLoad.cmake rejects flags inherited from other builds.
    env = os.environ.copy()
    for key in ("CFLAGS", "CXXFLAGS", "LDFLAGS", "CPPFLAGS"):
        env.pop(key, None)
    return env


def configure(source, build):
    def git(*args):
        return subprocess.check_output(["git", "-C", source, *args], text=True).strip()

    if git("rev-parse", "HEAD") != SOURCE_REVISION:
        raise ValueError(f"expected ClickHouse revision {SOURCE_REVISION}")
    changes = git("status", "--porcelain", "--ignore-submodules=none")
    if changes:
        raise ValueError(f"use a clean ClickHouse tree with unmodified submodules. First change: {changes.splitlines()[0]}")
    build.mkdir(parents=True, exist_ok=False)
    subprocess.run([
        "cmake", "-S", source, "-B", build, "-G", "Ninja",
        f"-DCMAKE_PROJECT_ClickHouse_INCLUDE={HARNESS / 'register.cmake'}",
        "-DCMAKE_BUILD_TYPE=Release", "-DCLICKHOUSE_READ_ROWS_PROFILE=OFF",
        "-DENABLE_LIBRARIES=OFF", "-DENABLE_TESTS=OFF", "-DENABLE_BENCHMARKS=OFF",
        "-DENABLE_THINLTO=OFF", "-DENABLE_RUST=OFF", "-DENABLE_JEMALLOC=OFF",
        "-DENABLE_EMBEDDED_COMPILER=OFF",
        f"-DCMAKE_C_COMPILER={os.environ.get('CC', 'clang')}",
        f"-DCMAKE_CXX_COMPILER={os.environ.get('CXX', 'clang++')}",
    ], check=True, env=build_environment())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="pinned checkout with dependencies")
    parser.add_argument("build", type=Path, help="new out-of-tree build directory")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--configure-only", action="store_true")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    source, build = args.source.absolute(), args.build.absolute()
    if build.resolve().is_relative_to(source.resolve(strict=True)):
        parser.error("keep the build outside the ClickHouse checkout")
    configure(source, build)
    if not args.configure_only:
        subprocess.run(["cmake", "--build", build, "--target", "clickhouse-read-rows",
                        "--parallel", str(args.jobs)], check=True, env=build_environment())
        print((build / "read_rows/clickhouse-read-rows").resolve(strict=True))


if __name__ == "__main__":
    main()
