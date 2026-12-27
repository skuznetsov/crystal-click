#!/usr/bin/env python3
"""Build opt-in profiling executables without changing either pinned checkout."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shlex
import subprocess

import benchmark_wide_ownership as ownership
import mergetree_types as matrix
from mergetree_types import require

ROOT = Path(__file__).resolve().parents[1]
HARNESS = ROOT / "benchmarks/clickhouse_read_rows"
PROFILE_SOURCES = ("wide_phase_build", "wide_phase_compression", "wide_phase_allocations", "benchmark_wide_phases")


def fingerprint():
    return matrix.fingerprint([ownership.source_fingerprint(), matrix.digest(HARNESS / "WidePhases.h"),
                               *(matrix.digest(ROOT / "scripts" / (s + ".py")) for s in PROFILE_SOURCES)])


def replace_once(text, anchor, value):
    require(text.count(anchor) == 1, f"missing or ambiguous instrumentation site: {anchor}")
    return text.replace(anchor, value)


def crystal_source():
    # Reuse the exact ordinary loop, including sink creation, all timing
    # boundaries and the full ordered byte check. Only profile the into path.
    text = ownership.PROBE.read_text()
    # The diagnostic is a single synchronous reader. Keep its active worker
    # across any scheduler handoff, including file opens. Never install this
    # probe-only override in the SDK or a concurrent benchmark.
    text = replace_once(text, 'require "crystal-click"', '''require "crystal-click"

module CrystalClick::ReadRowsProfile
  @@phase_worker : Worker? = nil

  def self.current_worker? : Worker?
    @@phase_worker
  end

  def self.measure_phase(worker : Worker, &)
    raise "concurrent phase measurement" if @@phase_worker
    begin
      @@phase_worker = worker
      yield
    ensure
      @@phase_worker = nil
    end
  end
end''')
    fields = ("checksum_ns", "checksum_calls", "lz4_ns", "lz4_calls", "transport_ns",
              "io_lifecycle_ns", "mmap_calls", "munmap_calls")
    types = ", ".join(f"{f}: {'Int64' if f.endswith('_ns') else 'UInt64'}" for f in fields)
    values = ", ".join(f"{f}: worker.{f}" for f in fields)
    text = replace_once(text, "heap_bytes: UInt64)", f"heap_bytes: UInt64, {types})")
    text = replace_once(text, "heap_bytes: final.heap_size}", "heap_bytes: final.heap_size, " + values + "}")
    text = replace_once(text, "      initial_bytes = GC.stats.total_bytes",
                        "      worker = CrystalClick::ReadRowsProfile::Worker.new(0)\n"
                        "      initial_bytes = GC.stats.total_bytes")
    call = 'reader.read_numeric_mark_range_into(column, 0, reader.mark_count, values)'
    text = replace_once(text, call, "CrystalClick::ReadRowsProfile.measure_phase(worker) { " + call + " }")
    return replace_once(text, "    reuse = mode.starts_with?", '    raise "profile requires into" unless mode == "into"\n'
                        '    reuse = mode.starts_with?')


def build_crystal(out):
    probe = out / "wide_profile.cr"
    probe.write_text(crystal_source())
    path = matrix.run_command(["crystal", "env", "CRYSTAL_PATH"], cwd=ROOT).strip()
    env = dict(os.environ, CRYSTAL_PATH=str(ROOT / "src") + os.pathsep + path)
    subprocess.run(["crystal", "build", "--release", "-Dread_rows_profile", probe, "-o", out / "probe"],
                   cwd=ROOT, env=env, check=True)


def harness_source():
    source = (HARNESS / "read_rows.cpp").read_text()
    before, matrix_body = source.split("void scanMatrixOnce(")
    body, after = matrix_body.split("int runMatrix(")
    body = replace_once(body, "    const auto read_started = Clock::now();",
                        "    WidePhases::Counters phases;\n    WidePhases::Scope scope(phases);\n"
                        "    const auto read_started = Clock::now();")
    body = replace_once(body, "    const UInt64 read_ns = elapsedNanoseconds(read_started);",
                        "    const UInt64 read_ns = elapsedNanoseconds(read_started);\n    scope.stop();")
    body = replace_once(body, "    if (reuse_before)\n", "    phases.write(std::cout);\n    if (reuse_before)\n")
    return '#include <WidePhases.h>\n' + before + "void scanMatrixOnce(" + body + "int runMatrix(" + after


def new_source(source):
    # Time the allocation attempt inside libc++ rather than replacing global
    # operator new/delete. Forwarding array and sized overloads count once.
    for alloc in ("std::malloc(size)", "std::__libcpp_aligned_alloc(static_cast<std::size_t>(alignment), size)"):
        call = "while ((p = " + alloc + ") == nullptr)"
        source = replace_once(source, call,
                              "while ((p = [&] { WidePhases::Timer timer(WidePhases::Op::NewAlloc, size); "
                              "return " + alloc + "; }()) == nullptr)")
    for free in ("std::free(ptr);", "std::__libcpp_aligned_free(ptr);"):
        source = replace_once(source, free, "WidePhases::Timer timer(WidePhases::Op::NewFree); " + free)
    return '#include <WidePhases.h>\n' + source


def run(cwd, *cmd):
    return subprocess.check_output(cmd, cwd=cwd, text=True)


def compile_one(lines, build, out, path, text):
    matches = [line for line in lines if line.endswith("/" + path) and " -c " in line]
    require(len(matches) == 1, f"need one compile command for {path}")
    args = shlex.split(matches[0])
    source = Path(args[-1])
    start = next(i for i, x in enumerate(args) if Path(x).name.startswith("clang++"))
    require(args[-2] == "-c" and "-MD" in args and source.is_absolute(), "unexpected Ninja compile command")
    command = args[start:args.index("-MD")]
    name = out / source.name
    obj = out / (source.name + ".o")
    name.write_text(text)
    origin = HARNESS if path == "read_rows.cpp" else source.parent
    subprocess.run([*command, "-iquote", str(origin), "-I" + str(HARNESS),
                    "-o", obj, "-c", name], cwd=build, check=True)
    print("Compiled", path, flush=True)
    return str(obj)


def reader_source(source, methods):
    for method, op in methods.items():
        signature = method + "("
        require(source.count(signature) == 1, f"missing or ambiguous reader method: {method}")
        start = source.index(signature)
        body = source.index("\n{\n", start) + 3
        require(source[body-4:body] == ")\n{\n", f"unexpected reader method: {method}")
        source = source[:body] + f"    WidePhases::Timer phase_timer(WidePhases::Op::{op});\n" + source[body:]
    return '#include <WidePhases.h>\n' + source


def source_files(ch, revision):
    import wide_phase_allocations as allocation
    import wide_phase_compression as compression

    require(run(ch, "git", "rev-parse", "HEAD").strip() == revision, "wrong ClickHouse source revision")
    files = {"read_rows.cpp": harness_source()}
    for module in (compression, allocation):
        for path in module.PATHS:
            files[path] = module.instrument(path, run(ch, "git", "show", revision + ":" + path))
    for filename, methods in (
        ("MergeTreeReaderWide", {"readRows": "Reader", "deserializePrefixForAllColumns": "Prefix",
                                 "getStream": "Stream", "readData": "Data"}),
        ("MergeTreeReaderStream", {"init": "Init"}),
    ):
        path = f"src/Storages/MergeTree/{filename}.cpp"
        files[path] = reader_source(run(ch, "git", "show", revision + ":" + path),
                                    {filename + "::" + name: op for name, op in methods.items()})
    stream = "src/Storages/MergeTree/MergeTreeReaderStream.cpp"
    estimate = "    auto [max_mark_range_bytes, sum_mark_range_bytes] = estimateMarkRangeBytes(all_mark_ranges);"
    files[stream] = replace_once(files[stream], estimate,
                                 "    WidePhases::Timer estimate_timer(WidePhases::Op::Estimate);\n"
                                 + estimate + "\n    estimate_timer.finish();")
    factory = "    auto build_read_buffer = [&]() -> std::unique_ptr<ReadBufferFromFileBase>\n    {\n"
    files[stream] = replace_once(files[stream], factory,
                                 factory + "        WidePhases::Timer pipeline_timer(WidePhases::Op::Pipeline);\n")
    llvm = "contrib/llvm-project"
    llvm_pin = run(ch, "git", "rev-parse", revision + ":" + llvm).strip()
    lib = "libcxx/src/new.cpp"
    files[llvm + "/" + lib] = new_source(run(ch / llvm, "git", "show", llvm_pin + ":" + lib))
    return files


def link_command(lines, out, objects):
    # Precede the static archives with the instrumented objects. Keep the
    # original link flags, registrations and library order from the plain build.
    args = shlex.split(lines[-1])
    require(args[:2] == [":", "&&"] and args[-2:] == ["&&", ":"], "unexpected Ninja link command")
    args = args[2:-2]
    indices = [i for i, name in enumerate(args) if name.endswith("/read_rows.cpp.o")]
    require(len(indices) == 1 and args.count("-o") == 1 and "src/libdbms.a" in args, "expected static dbms harness")
    args[args.index("-o") + 1] = str(out / "clickhouse-read-rows")
    args[indices[0]:indices[0]+1] = objects
    return args


def lean_objects(objects):
    import wide_phase_allocations as allocation

    excluded = {Path(p).name + ".o" for p in allocation.PATHS} | {"new.cpp.o"}
    result = [p for p in objects if Path(p).name not in excluded]
    require(len(result) + len(excluded) == len(objects), "missing allocation objects")
    return result


def link_lean(lines, build, out, objects):
    # This second binary has the same decoder and reader probes, but leaves the
    # allocator and libc++ untouched. Zero allocation counters are unavailable.
    lean = out / "lean"
    lean.mkdir()
    subprocess.run(link_command(lines, lean, lean_objects(objects)), cwd=build, check=True)


def build_cpp(ch, build, out, series, jobs):
    revision = matrix.SOURCE_REVISIONS[series]
    cache = (build / "CMakeCache.txt").read_text().splitlines()
    root = next(x.split("=", 1)[1] for x in cache if x.startswith("CMAKE_HOME_DIRECTORY:"))
    require(Path(root).resolve() == ch and "CMAKE_BUILD_TYPE:STRING=Release" in cache, "wrong CMake tree")
    require(not run(ch, "git", "status", "--porcelain", "--untracked-files=no", "--ignore-submodules=none").strip(),
            "use a clean pinned checkout")
    lines = run(build, "ninja", "-t", "commands", "clickhouse-read-rows").splitlines()
    require(not any("CLICKHOUSE_READ_ROWS_PROFILE=1" in line for line in lines), "use an unprofiled build")
    files = source_files(ch, revision)
    with ThreadPoolExecutor(jobs) as pool:
        objects = list(pool.map(lambda x: compile_one(lines, build, out, *x), files.items()))
    subprocess.run(link_command(lines, out, objects), cwd=build, check=True)
    link_lean(lines, build, out, objects)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="mode", required=True)
    modes.add_parser("crystal").add_argument("--output", type=Path, required=True)
    cpp = modes.add_parser("cpp")
    cpp.add_argument("--clickhouse", type=Path, required=True)
    cpp.add_argument("--build-dir", type=Path, required=True)
    cpp.add_argument("--output", type=Path, required=True)
    cpp.add_argument("--source", choices=matrix.SOURCE_REVISIONS, required=True)
    cpp.add_argument("--jobs", type=int, default=3)
    args = parser.parse_args()
    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=False)
    if args.mode == "crystal":
        build_crystal(out)
    else:
        build_cpp(args.clickhouse.resolve(strict=True), args.build_dir.resolve(strict=True), out, args.source, args.jobs)


if __name__ == "__main__":
    main()
