#!/usr/bin/env bash
# Run make targets side by side and print each one's output whole, in argument order.
# Every target runs to its end; the exit code is non-zero if any of them failed.
set -u
[ "$#" -gt 0 ] || { echo "usage: run-parallel.sh <make target>..." >&2; exit 2; }

logs=$(mktemp -d) || exit 1
pids=()
trap 'rm -rf "$logs"' EXIT
trap 'kill "${pids[@]}" 2>/dev/null; exit 130' INT TERM

for target in "$@"; do
  "${MAKE:-make}" --no-print-directory "$target" >"$logs/$target" 2>&1 &
  pids+=("$!")
done

failed=""
i=0
for target in "$@"; do
  wait "${pids[$i]}" || failed="$failed $target"
  cat "$logs/$target"
  i=$((i + 1))
done

[ -z "$failed" ] || { echo "FAILED:$failed" >&2; exit 1; }
