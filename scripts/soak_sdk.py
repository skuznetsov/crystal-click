#!/usr/bin/env python3
"""Run the SDK soak against disposable, pinned ClickHouse servers.

The default is a 30-minute concurrent run. Shorter runs are labeled smoke.
The workload emits JSON lines on stdout and is checked independently through
the ClickHouse CLI. No server state or compiler cache survives the run.
"""
from __future__ import annotations

import argparse
import contextlib
import json
import math
import os
import platform
from pathlib import Path
import re
import selectors
import socket
import statistics
import subprocess
import sys
import tempfile
import time

from check_native_client import ROOT, Server, resolve_binary, server_config

PINNED_CRYSTAL = "1.21.0"
PINNED_FAMILIES = {"26.9", "26.11", "27.1"}
FULL_DURATION = 1800
COUNTERS = ("native_queries", "http_queries", "insert_batches", "insert_rows", "cancellations")
BATCH_ROWS = 256
MAX_LINE = 65536


def command_output(command: list[str], timeout: float = 15) -> str:
    result = subprocess.run(command, capture_output=True, text=True, timeout=timeout)
    if result.returncode:
        raise RuntimeError(f"{Path(command[0]).name} exited {result.returncode}: {result.stderr[:2000]}")
    return result.stdout.strip()


def version_from(output: str, kind: str) -> str:
    pattern = r"Crystal\s+(\d+\.\d+\.\d+)" if kind == "crystal" else r"version\s+(\d+\.\d+\.\d+\.\d+)"
    match = re.search(pattern, output, re.IGNORECASE)
    if not match:
        raise ValueError(f"Cannot identify {kind} version")
    return match.group(1)


def family(version: str) -> str:
    return ".".join(version.split(".")[:2])


def check_versions(crystal: str, servers: list[str], duration: int, platform_name: str | None = None) -> str:
    families = [family(v) for v in servers]
    platform_name = sys.platform if platform_name is None else platform_name
    pinned = (platform_name == "linux" and crystal == PINNED_CRYSTAL
              and len(families) == len(PINNED_FAMILIES) and set(families) == PINNED_FAMILIES)
    if duration < FULL_DURATION:
        return "smoke" if pinned else "custom-smoke"
    return "full" if pinned else "custom"


def http_port(excluded: set[int]) -> int:
    while True:
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        if port not in excluded:
            return port


def make_server(binary: Path, base: Path) -> tuple[Server, int]:
    server = Server(binary, base)
    port = http_port({server.tcp, server.tls})
    def config(base: Path, tcp: int, tls: int) -> str:
        return server_config(base, tcp, tls).replace("</clickhouse>", f"  <http_port>{port}</http_port>\n</clickhouse>")
    server.config_factory = config
    return server, port


def rss_mib(pid: int) -> float | None:
    # ps reports resident set size in KiB on both Linux and macOS.
    result = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True,
                            text=True, timeout=3)
    if result.returncode or not result.stdout.strip():
        return None
    return int(result.stdout.strip()) / 1024


def finite_number(value: object) -> bool:
    return type(value) in (int, float) and math.isfinite(value) and value >= 0


class Events:
    """Validate the workload protocol and require useful forward progress."""
    def __init__(self, duration: int):
        self.duration = duration
        self.started = False
        self.summary: dict | None = None
        self.last: dict | None = None
        self.progress_events = 0
        self.last_advance = {key: time.monotonic() for key in COUNTERS}

    def accept(self, line: bytes, now: float) -> bool:
        try:
            event = json.loads(line)
        except (ValueError, UnicodeError) as exc:
            raise ValueError("Invalid workload JSON") from exc
        if not isinstance(event, dict):
            raise ValueError("Workload event must be an object")
        kind = event.get("event")
        if event.get("duration_s") != self.duration:
            raise ValueError("Workload duration does not match requested duration")
        if self.summary is not None:
            raise ValueError("Workload emitted data after summary")
        if kind == "start":
            if self.started:
                raise ValueError("Duplicate start")
            self.started = True
            self.last_advance = {key: now for key in COUNTERS}
            return False
        if not self.started or kind not in ("progress", "summary"):
            raise ValueError(f"Unexpected workload event: {kind!r}")
        elapsed = event.get("elapsed_s")
        if not finite_number(elapsed):
            raise ValueError("Invalid workload elapsed time")
        for key in COUNTERS:
            if type(event.get(key)) is not int or event[key] < 0:
                raise ValueError(f"Invalid workload counter: {key}")
        if event["insert_rows"] != event["insert_batches"] * BATCH_ROWS:
            raise ValueError("Insert row and batch counters disagree")
        # Each of four native fibers sleeps 100 ms after a query. HTTP and
        # insert each sleep 1 s, and cancellation sleeps 30 s after success.
        # Reject impossible counts even if the JSON counters agree internally.
        upper = {"native_queries": 4 * (int(elapsed * 10) + 1),
                 "http_queries": int(elapsed) + 1, "insert_batches": int(elapsed) + 1,
                 "cancellations": int(elapsed / 30) + 1}
        if any(event[key] > limit for key, limit in upper.items()):
            raise ValueError("Workload counters exceed the timed workload bounds")
        if self.last:
            if elapsed < self.last["elapsed_s"] or any(event[k] < self.last[k] for k in COUNTERS):
                raise ValueError("Workload counters or elapsed time moved backwards")
        for key in COUNTERS:
            if event[key] > (self.last[key] if self.last else 0):
                self.last_advance[key] = now
        self.last = event
        if kind == "progress":
            self.progress_events += 1
            return False
        if elapsed < self.duration - 1:
            raise ValueError(f"Workload ended early at {elapsed}s")
        if any(event[k] <= 0 for k in COUNTERS):
            raise ValueError("Summary must include successful native, HTTP, insert and cancellation work")
        if self.duration >= 15 and not self.progress_events:
            raise ValueError("No progress heartbeat before summary")
        latency = event.get("latency_ms")
        if not isinstance(latency, dict) or set(latency) != {"native", "http", "insert", "cancel"}:
            raise ValueError("Missing latency summary")
        for operation, stats in latency.items():
            if not isinstance(stats, dict) or not all(finite_number(stats.get(k)) for k in ("p95", "p99", "max")):
                raise ValueError(f"Invalid latency summary for {operation}")
            # Percentiles are rounded-up millisecond histogram bounds.
            if not stats["p95"] <= stats["p99"] <= math.ceil(stats["max"]):
                raise ValueError(f"Unordered latency summary for {operation}")
        self.summary = event
        return True


def verify_rows(server: Server, rows: int) -> dict:
    actual = server.client(
        "SELECT count(), uniqExact(id), min(id), max(id), "
        "countIf(tag != concat('v', toString(id))) FROM soak FORMAT TSVRaw"
    )
    expected = f"{rows}\t{rows}\t0\t{rows - 1}\t0"
    if actual != expected:
        raise ValueError(f"Independent ClickHouse readback mismatch: got {actual!r}, expected {expected!r}")
    return {"count": rows, "uniq_exact": rows, "min": 0, "max": rows - 1, "bad_tags": 0}


def rss_gate(samples: list[dict], duration: int, peak_limit: float, drift_limit: float) -> dict:
    if not samples:
        raise ValueError("No client RSS samples")
    warmup = min(60, duration / 4)
    window = min(30, duration / 4)
    baseline = [s["mib"] for s in samples if warmup <= s["elapsed_s"] < warmup + window]
    tail = [s["mib"] for s in samples if duration - window <= s["elapsed_s"] <= duration + 1]
    if len(baseline) < 2 or len(tail) < 2:
        raise ValueError(f"Insufficient RSS samples for warmup and tail windows ({len(baseline)}, {len(tail)})")
    peak = max(s["mib"] for s in samples)
    base = statistics.median(baseline)
    end = statistics.median(tail)
    drift = end - base
    result = {"peak_mib": peak, "baseline_median_mib": base, "tail_median_mib": end,
              "drift_mib": drift, "warmup_s": warmup, "window_s": window,
              "baseline_samples": len(baseline), "tail_samples": len(tail)}
    if peak > peak_limit or drift > drift_limit:
        raise ValueError(f"Client RSS exceeded threshold: {result}")
    return result


def check_progress(events: Events, now: float, version: str) -> None:
    if events.summary is None:
        for key, advanced in events.last_advance.items():
            timeout = 60 if key == "cancellations" else 30
            if now - advanced > timeout:
                raise TimeoutError(f"Client for ClickHouse {version} stopped progressing {key}")


def stop_process(proc: subprocess.Popen) -> None:
    if proc.poll() is None:
        with contextlib.suppress(ProcessLookupError):
            # The Crystal worker has no children. Signal the owned process
            # directly, including on hosts that restrict process-group signals.
            proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            with contextlib.suppress(ProcessLookupError):
                proc.kill()
            proc.wait(timeout=5)
    if proc.stdout:
        proc.stdout.close()


def run_clients(probe: Path, instances: list[tuple[Server, int, dict]], base: Path,
                duration: int, peak_limit: float, drift_limit: float) -> None:
    workers = []
    period = min(2.0, max(0.1, duration / 12))
    try:
        with selectors.DefaultSelector() as selector:
            for index, (server, http, report) in enumerate(instances):
                stderr_path = base / f"client-{index}.stderr"
                start = time.monotonic()
                with stderr_path.open("wb") as err:
                    proc = subprocess.Popen([str(probe), str(server.tcp), str(http), str(duration)],
                                            stdout=subprocess.PIPE, stderr=err, start_new_session=True)
                worker = {"proc": proc, "start": start, "events": Events(duration), "buffer": bytearray(),
                          "next_sample": start, "samples": [], "report": report, "server": server,
                          "stderr": stderr_path, "closed": False}
                workers.append(worker)
                os.set_blocking(proc.stdout.fileno(), False)
                selector.register(proc.stdout, selectors.EVENT_READ, worker)
            next_log = time.monotonic() + 60
            while not all(w["closed"] for w in workers):
                now = time.monotonic()
                if now >= next_log:
                    for w in workers:
                        last = w["events"].last
                        if last and w["samples"]:
                            print(f'{w["server"].version} {last["elapsed_s"]:.0f}s '
                                  f'Native={last["native_queries"]} HTTP={last["http_queries"]} '
                                  f'rows={last["insert_rows"]} cancelled={last["cancellations"]} '
                                  f'RSS={w["samples"][-1]["mib"]:.2f} MiB', flush=True)
                    next_log = now + 60
                for w in workers:
                    if w["closed"]:
                        continue
                    server, proc = w["server"], w["proc"]
                    if server.proc.poll() is not None:
                        raise RuntimeError(f"ClickHouse {server.version} exited during soak")
                    if now - w["start"] > duration + 45:
                        raise TimeoutError(f"Client for ClickHouse {server.version} exceeded deadline")
                    check_progress(w["events"], now, server.version)
                    if now >= w["next_sample"] and proc.poll() is None:
                        value = rss_mib(proc.pid)
                        if value is not None:
                            w["samples"].append({"elapsed_s": round(time.monotonic() - w["start"], 4),
                                                 "mib": value})
                            if value > peak_limit:
                                raise ValueError(f"Client RSS {value:.1f} MiB exceeds {peak_limit} MiB")
                        w["next_sample"] = time.monotonic() + period
                for key, _ in selector.select(timeout=min(period, 0.25)):
                    w = key.data
                    chunk = os.read(key.fd, 65536)
                    if not chunk:
                        selector.unregister(key.fileobj)
                        if w["buffer"]:
                            raise ValueError("Unterminated workload JSON line")
                        w["closed"] = True
                        proc, events = w["proc"], w["events"]
                        code = proc.wait(timeout=10)
                        if code or events.summary is None:
                            detail = w["stderr"].read_text(errors="replace")[:4096]
                            raise RuntimeError(f"Client for ClickHouse {w['server'].version} failed ({code}): {detail}")
                        if time.monotonic() - w["start"] < duration - 1:
                            raise ValueError("Client exited before the requested wall-clock duration")
                        report = w["report"]
                        report["summary"] = events.summary
                        report["progress_events"] = events.progress_events
                        report["rss_samples"] = w["samples"]
                        report["rss"] = rss_gate(w["samples"], duration, peak_limit, drift_limit)
                        continue
                    w["buffer"].extend(chunk)
                    while b"\n" in w["buffer"]:
                        line, _, rest = w["buffer"].partition(b"\n")
                        w["buffer"] = bytearray(rest)
                        if len(line) > MAX_LINE:
                            raise ValueError("Workload JSON line too large")
                        w["events"].accept(bytes(line), time.monotonic())
                    if len(w["buffer"]) > MAX_LINE:
                        raise ValueError("Workload JSON line too large")
            for w in workers:
                w["report"]["readback"] = verify_rows(w["server"], w["events"].summary["insert_rows"])
                w["report"]["status"] = "passed"
    finally:
        for w in workers:
            w["report"].setdefault("rss_samples", w["samples"])
            w["report"].setdefault("progress_events", w["events"].progress_events)
            if w["events"].last is not None:
                w["report"].setdefault("last_event", w["events"].last)
            stop_process(w["proc"])


def write_report(path: Path, report: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent,
                                     prefix=f".{path.name}.", delete=False) as f:
        tmp = Path(f.name)
        json.dump(report, f, indent=2, allow_nan=False)
        f.write("\n")
    try:
        os.replace(tmp, path)
    finally:
        with contextlib.suppress(FileNotFoundError):
            tmp.unlink()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", action="append", type=Path, required=True,
                        help="ClickHouse executable, repeated once per version")
    parser.add_argument("--crystal", default="crystal", help="Crystal compiler executable")
    parser.add_argument("--duration", type=int, default=FULL_DURATION, help="Workload seconds, default 1800")
    parser.add_argument("--rss-peak-mib", type=float, default=128)
    parser.add_argument("--rss-drift-mib", type=float, default=16)
    parser.add_argument("--require-full", action="store_true",
                        help="Fail unless running Linux, Crystal 1.21.0 and all three families for at least 1800s")
    parser.add_argument("--report", type=Path, required=True, help="JSON report path, also written on failure")
    args = parser.parse_args()
    if args.duration < 5 or not finite_number(args.rss_peak_mib) or not finite_number(args.rss_drift_mib):
        parser.error("duration must be at least 5s and RSS limits must be finite and nonnegative")
    report = {"status": "failed", "duration_s": args.duration,
              "rss_limits_mib": {"peak": args.rss_peak_mib, "drift": args.rss_drift_mib},
              "platform": sys.platform, "machine": platform.machine(), "kernel": platform.release(), "servers": []}
    try:
        compiler = resolve_binary(args.crystal)
        compiler_output = command_output([str(compiler), "--version"])
        compiler_version = version_from(compiler_output, "crystal")
        binaries = [p.resolve(strict=True) for p in args.clickhouse]
        versions = [version_from(command_output([str(p), "--version"]), "clickhouse") for p in binaries]
        report["crystal_version"] = compiler_version
        report["crystal_version_output"] = compiler_output
        report["run_kind"] = check_versions(compiler_version, versions, args.duration)
        if args.require_full and report["run_kind"] != "full":
            raise ValueError("The requested configuration does not qualify for a full run")
        with tempfile.TemporaryDirectory(prefix="sdk-soak-") as temp, contextlib.ExitStack() as stack:
            base = Path(temp)
            probe = base / "sdk_soak"
            env = os.environ.copy()
            env["CRYSTAL_CACHE_DIR"] = str(base / "crystal-cache")
            built = subprocess.run([str(compiler), "build", "--release", "benchmarks/sdk_soak.cr",
                                    "-o", str(probe)], cwd=ROOT, env=env, capture_output=True,
                                   text=True, timeout=600)
            if built.returncode:
                raise RuntimeError(f"Crystal build failed: {built.stderr[:4096]}")
            instances = []
            for index, (binary, version) in enumerate(zip(binaries, versions)):
                entry = {"binary_version": version, "status": "failed"}
                report["servers"].append(entry)
                server, http = make_server(binary, base / f"server-{index}")
                stack.enter_context(server)
                entry["server_version"] = server.version
                if server.version != version:
                    raise ValueError(f"Server version {server.version} differs from binary {version}")
                server.client("CREATE TABLE soak (id UInt64, tag String) ENGINE=Memory")
                instances.append((server, http, entry))
            print(f"Running {report['run_kind']} SDK soak for {args.duration}s on {versions}", flush=True)
            run_clients(probe, instances, base, args.duration, args.rss_peak_mib, args.rss_drift_mib)
        report["status"] = "passed"
    except (Exception, KeyboardInterrupt) as exc:
        report["error"] = f"{type(exc).__name__}: {exc}"
        print(report["error"], file=sys.stderr, flush=True)
    finally:
        write_report(args.report, report)
    print(f"{report['status']}: {args.report}", flush=True)
    return 0 if report["status"] == "passed" else 1


if __name__ == "__main__":
    raise SystemExit(main())
