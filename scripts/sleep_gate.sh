#!/usr/bin/env bash
# Fail-closed sleep gate: every Process.sleep in lib/ (and sa2a_crypto/lib) needs an adjacent
# `# SLEEP-CLASS: SCHEDULING` or `# SLEEP-CLASS: POLL-STEP` annotation
# (same line, or within the 3 preceding lines). Exit 1 on violations, 2 on tool/root error.
set -euo pipefail
command -v rg >/dev/null 2>&1 || { echo "sleep_gate: rg missing, refusing to fake-pass"; exit 2; }
if [ "${1:-}" = "--self-test" ]; then
  # Non-vacuity: every sleep spelling placed unannotated in a temp tree MUST be refused,
  # and the same spellings annotated MUST pass. Anything else exits 1 (VACUOUS GATE).
  tmp=$(mktemp -d) || exit 2
  trap 'rm -rf "$tmp"' EXIT
  mkdir -p "$tmp/lib"
  for spelling in 'Process.sleep(5)' 'Process.sleep 5' ':timer.sleep(5)' ':timer.sleep 5' \
    'x = Process.sleep 5' 'Enum.each(l, &Process.sleep/1)'; do
    printf 'defmodule T do\n  def f do\n    %s\n  end\nend\n' "$spelling" > "$tmp/lib/t.ex"
    if bash "$0" "$tmp" >/dev/null 2>&1; then
      echo "sleep_gate self-test: VACUOUS GATE, accepted unannotated: $spelling"; exit 1
    fi
    printf 'defmodule T do\n  def f do\n    # SLEEP-CLASS: SCHEDULING\n    %s\n  end\nend\n' \
      "$spelling" > "$tmp/lib/t.ex"
    if ! bash "$0" "$tmp" >/dev/null 2>&1; then
      echo "sleep_gate self-test: refused annotated: $spelling"; exit 1
    fi
  done
  echo "sleep_gate self-test: ok"; exit 0
fi
ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
[ -d "$ROOT/lib" ] || { echo "sleep_gate: missing lib root $ROOT/lib, refusing to fake-pass"; exit 2; }
roots=("$ROOT/lib")
if [ -d "$ROOT/sa2a_crypto/lib" ]; then roots+=("$ROOT/sa2a_crypto/lib"); fi
out=$(mktemp) || exit 2
trap 'rm -f "$out"' EXIT
if rg -n --no-heading '^\s*[^#\s].*(Process|:timer)\.sleep[( ]|&(Process|:timer)\.sleep/1|^\s*(Process|:timer)\.sleep' "${roots[@]}" --glob '*.ex' > "$out"; then
  rc=0
else
  rc=$?
fi
if [ "$rc" -gt 1 ]; then echo "sleep_gate: rg failed (exit $rc), refusing to fake-pass"; exit 2; fi
bad=0
while IFS=: read -r file line _rest; do
  start=$(( line > 3 ? line - 3 : 1 ))
  snippet=$(sed -n "${start},${line}p" "$file")
  if ! rg -q 'SLEEP-CLASS: (SCHEDULING|POLL-STEP)' <<<"$snippet"; then
    echo "UNANNOTATED: $file:$line"
    bad=$((bad + 1))
  fi
done < "$out"
if [ "$bad" -gt 0 ]; then echo "sleep_gate: $bad unannotated Process.sleep site(s)"; exit 1; fi
echo "sleep_gate: clean"
