# Exact LZ4 code generation

## Crystal baseline

On ARM64 macOS, Crystal 1.22.3 with LLVM 23.1.8, the release build of
`benchmarks/compact_columnar_mark_probe.cr` at `ea825fc` inlines the exact
decoder into `CrystalClick::LZ4::decode_into`. This is the complete function,
including validation, fallback and exception paths. The static counts below
are not dynamic instruction counts.

Reproduce from a checkout with the commit available

```sh
scratch=$(mktemp -d "$work/emit.XXXXXX")
git archive ea825fc | tar -x -C "$scratch"
mkdir -p "$scratch/tmp" "$scratch/cache"
(cd "$scratch" && TMPDIR="$scratch/tmp" CRYSTAL_CACHE_DIR="$scratch/cache" \
  crystal build --release --emit llvm-ir,asm -o probe benchmarks/compact_columnar_mark_probe.cr)
```

In `probe.ll`, extract the definition beginning
`define ... @"*CrystalClick::LZ4::decode_into<` through its closing brace.
It contains 73 `br`, 29 loads, 18 stores and 10 calls to LLVM memcpy.
In `probe.s`, the corresponding function contains 344 instructions, including
118 branch, call and return instructions. Count instructions between the
function label and `.cfi_endproc`, excluding directives and labels. Counts
include cold paths and may change with compiler versions.

The `0x22` path emits a two-byte literal load/store, a 16-bit distance load
after the store, zero and range checks, a distance-six branch, and for the
non-overlap case a four-byte copy followed by a two-byte copy. The literal
store precedes the distance load because input and output can alias. LLVM
already combines the distance bytes into one load. The fast path checks
remaining input and output margins on each iteration.

## ClickHouse dispatch

At ClickHouse 26.12.4.8, `src/Compression/LZ4_decompress_faster.cpp` selects
among 8-, 16- and 32-byte variants for blocks of at least 32768 output bytes
under default adaptive settings. Smaller blocks use the 8-byte variant, with
short-pair specialization when output is at least 1024 bytes and compressed
payload is at least half the output size. The library-decompression setting
can select a different decoder entirely. The short-pair implementation copies
16 literal bytes and 8+8+2 match bytes under its buffer contract. Those writes
cannot be transplanted to an exact destination without additional bounds and
alias guarantees.

Parsing the generated fixture's `data.bin` frame headers gives the following
eligibility counts under default settings. The payload length is the header's
compressed size minus nine bytes.

| Fixture | Short pairs | Plain 8 | Adaptive |
| --- | ---: | ---: | ---: |
| marks4 | 4 | 0 | 4 |
| marks64 | 64 | 64 | 0 |
| dense64 | 64 | 64 | 0 |

The short-pair frames here are all primary keys (eight bytes per row).
The timed reader selects only `items`. The stage profile checks its frame
count and aggregate bytes. Under the default dispatch both 64-mark
layouts therefore use plain 8. The four large `items` frames are adaptive.
The headers alone cannot identify the chosen adaptive variant.

In plain 8, `ldrb`, `lsr` and `cbz` skip literal handling for any zero
high nibble. Crystal specializes the entire zero token, which also fixes
the match length at four. Counting only match-bearing tokens in `items`,
this covers 6,020 of 19,231 tokens on four marks, 6,064 of 20,338 on
64 marks and 34,743 of 70,970 on dense 64 before fast-loop margin checks.

To reproduce the header classification, run this against each generated part's
`data.bin` file

```sh
python3 - "$part/data.bin" <<'PY'
import collections, pathlib, struct, sys
data = pathlib.Path(sys.argv[1]).read_bytes()
counts = collections.Counter()
pos = 0
while pos < len(data):
    size, output = struct.unpack_from("<II", data, pos + 17)
    assert size >= 9 and pos + 16 + size <= len(data)
    payload = size - 9
    kind = ("adaptive" if output >= 32768 else
            "short pairs" if output >= 1024 and payload >= output // 2 else "plain 8")
    counts[kind] += 1
    pos += 16 + size
print(counts)
PY
```

## ClickHouse object

The pinned source is `4eee6cbf676da4861116da8b739389ae5e73c9a6`.
The release compile command used Clang 23.1.8, `-O3`,
`-march=armv8.2-a+simd+crypto+dotprod+ssbs+rcpc+bf16` and C++23.
The object and optimized IR were compiled separately using the same
`compile_commands.json` entry. With a configured ClickHouse release build
and its generated headers, reproduce the extraction with

```sh
python3 - "$build/compile_commands.json" <<'PY'
import json, pathlib, shlex, subprocess, sys
entries = json.loads(pathlib.Path(sys.argv[1]).read_text())
entry = next(e for e in entries if e["file"].endswith("/Compression/LZ4_decompress_faster.cpp"))
args = iter(entry.get("arguments") or shlex.split(entry["command"]))
flags = []
for arg in args:
    if arg in ("-o", "-MF", "-MT", "-MQ", "-MJ"):
        next(args)
    elif arg not in ("-c", "-MD", "-MMD", "-MP") and not arg.startswith("-Wp,-M"):
        flags.append(arg)
for output, mode in [("ch.o", ["-c"]), ("ch.ll", ["-S", "-emit-llvm"])]:
    subprocess.run(flags + mode + ["-o", str(pathlib.Path(output).resolve())],
                   cwd=entry["directory"], check=True)
PY
llvm-objdump -d --no-show-raw-insn --demangle ch.o > ch.dis
```

| Decoder variant | ARM64 instructions | Branches, calls, returns | IR br / loads / stores / memcpy |
| --- | ---: | ---: | --- |
| 8 plain | 178 | 36 | 32 / 13 / 7 / 0 |
| 8 short pairs | 227 | 42 | 39 / 17 / 10 / 1 |
| 16 adaptive | 99 | 23 | 19 / 7 / 1 / 3 |
| 32 adaptive | 143 | 24 | 22 / 14 / 6 / 8 |

Counts cover each instantiated function, excluding trailing alignment nops
but including internal alignment and cold paths. The short-pair path emits
a 16-bit offset load, a 16-byte vector literal copy, then 8+8+2 match stores.
The 16- and 32-byte variants are candidates for adaptive dispatch, whose
selection requires runtime evidence. Function sizes cannot be compared as
equivalent work per token, and the ClickHouse object and Crystal function
have different calling conventions, safety contracts and error handling.

## Final candidate

The final candidate with `src/crystal_click/lz4.cr` SHA-256
`8ee5d8f5e09adeaa7b4535a10fa2f178c10d11cddec49af367c6865504bdc266`
was built by copying that file into the archived baseline before running the
same release command.

| Complete `decode_into` | Baseline | Final |
| --- | ---: | ---: |
| LLVM branches | 73 | 82 |
| LLVM loads | 29 | 36 |
| LLVM stores | 18 | 23 |
| LLVM memcpy calls | 10 | 12 |
| ARM64 instructions | 344 | 407 |
| ARM64 branches, calls, returns | 118 | 135 |

The final build retains the `0x22` path and adds a token-zero path. The
latter emits two byte loads and an OR for the distance, followed by zero and
range checks. For distance at least four, the copy uses a word load and
store. Static growth includes fallback and exception paths and cannot
establish a timing regression.

The independently compiled ClickHouse object compared byte-for-byte equal
with the CMake-built `LZ4_decompress_faster.cpp.o` using `cmp`.
