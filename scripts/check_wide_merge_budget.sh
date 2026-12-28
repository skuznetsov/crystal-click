#!/usr/bin/env bash
# Run one measurement phase in a fresh cgroup v2, including its children.
set -euo pipefail
if (( $# == 0 )); then
    echo "usage: $0 command [argument ...]" >&2
    exit 2
fi
exec systemd-run --user --scope --quiet \
    -p MemoryMax=8000000000 -p MemorySwapMax=0 bash -c '
    set -euo pipefail
    cg="/sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup)"
    test "$(cat "$cg/memory.max")" = 8000000000
    test "$(cat "$cg/memory.swap.max")" = 0
    echo "enforced memory.max=8000000000 memory.swap.max=0"
    date -u
    result=0
    /usr/bin/time -f "max_rss_kib=%M wall_seconds=%e cpu_user=%U cpu_sys=%S" "$@" || result=$?
    date -u
    echo "peak_bytes=$(cat "$cg/memory.peak") swap_bytes=$(cat "$cg/memory.swap.current")"
    cat "$cg/memory.events"
    test "$(cat "$cg/memory.swap.current")" = 0
    if grep -Eq "^oom(_kill|_group_kill)? [1-9]" "$cg/memory.events"; then
        exit 1
    fi
    exit "$result"
' bash "$@"
