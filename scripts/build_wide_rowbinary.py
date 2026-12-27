#!/usr/bin/env python3
"""Build the four numeric A/B executables and record exactly which inputs produced each one."""
import argparse
import json
from pathlib import Path
import subprocess

from mergetree_types import check_binary, digest, fingerprint, host, require, run_command

ROOT = Path(__file__).resolve().parents[1]
BASELINE = "24a1e2005b37676fbe52b9d133174885d04a8e9a"
BASELINE_SRC = "231d9d5ea5db7ca7910ff7aeb9a678cad220b78987eb714f1cb09cb3f800e38a"
PROBES = "9fb1b88a5d05c8f78af0a0e38b95728eb7150d6e664e39c24c9abf8224130ba3"
PROGRAMS = {"typed": "mergetree_wide_numeric.cr", "generic": "mergetree_types.cr"}


def sources(root):
    return fingerprint({str(p.relative_to(root)): digest(p) for p in (root / "src").rglob("*.cr")})


def probes(root):
    files = sorted((root / "benchmarks").glob("mergetree_types*.cr"))
    files.append(root / "benchmarks/mergetree_wide_numeric.cr")
    return fingerprint({p.name: digest(p) for p in files})


def build(baseline, output):
    require(sources(baseline) == BASELINE_SRC and probes(baseline) == probes(ROOT) == PROBES,
            "wrong baseline SDK or changed benchmark programs")
    output.mkdir(parents=True, exist_ok=False)
    manifest = dict(baseline=BASELINE, probes=PROBES, platform=host()["platform"],
                    compiler=run_command(["crystal", "--version"]).strip(), flags=["--release"], builds={})
    for version, tree in (("before", baseline), ("after", ROOT)):
        sdk = sources(tree)
        for name, program in PROGRAMS.items():
            arm = f"{name}_{version}"
            binary = output / arm
            print("Building", arm, flush=True)
            subprocess.run(["crystal", "build", *manifest["flags"], "benchmarks/" + program, "-o", binary],
                           cwd=tree, check=True)
            check_binary(binary, manifest["platform"])
            require(sources(tree) == sdk and probes(tree) == PROBES, "sources changed during build")
            manifest["builds"][arm] = dict(program=program, sdk=sdk, sha256=digest(binary))
    (output / "builds.json").write_text(json.dumps(manifest, indent=2) + "\n")


def verify(manifest, platform, sdk, hashes):
    require(manifest["baseline"] == BASELINE and manifest["probes"] == PROBES
            and manifest["platform"] == platform and manifest["flags"] == ["--release"]
            and manifest["compiler"].startswith("Crystal ") and len(manifest["builds"]) == 4, "wrong build manifest")
    for version, tree in (("before", BASELINE_SRC), ("after", sdk)):
        for name, program in PROGRAMS.items():
            arm = f"{name}_{version}"
            require(manifest["builds"][arm] == dict(program=program, sdk=tree, sha256=hashes[arm]),
                    f"binary does not match build record for {arm}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline-root", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    options = parser.parse_args()
    build(options.baseline_root.resolve(strict=True), options.output.resolve())
