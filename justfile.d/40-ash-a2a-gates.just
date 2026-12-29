# 40-ash-a2a-gates.just — Lane J1-ash_a2a sealed-baseline gates for /Users/sac/ash_a2a.
#
# Fleet Justfile law: all variables carry the unique module prefix A2A_ (a bare
# ROOT := in two imported modules collides at parse).
#
# Source: the hand-executed bash of the v26.12.15 fleet wave (sealed-baseline
# gates + FM_BURNIN_8H burn-in audits; receipts under ~/receipts/v26.12.15/,
# head 0098bca frozen). Commands are converted verbatim — underlying commands
# are not improved or rewritten; only assertion/capture glue is added where a
# recipe must gate or capture a value.

# Hermetic env prefix, verbatim from the v26.12.15 fleet wave session bash.
A2A_HERMETIC := 'env -i HOME="$HOME" LANG=C.UTF-8 PATH="$HOME/.asdf/installs/elixir/1.20.4-otp-29/bin:$HOME/.asdf/installs/erlang/29.1.1/bin:/opt/homebrew/bin:/usr/bin:/bin"'

# v26.12.15 fleet wave (hand-run): converge dependencies under the local-deps
# pin before any sealed-baseline gate.
converge:
    {{A2A_HERMETIC}} ASH_A2A_LOCAL_DEPS=1 mix deps.get

# v26.12.15 fleet wave (hand-run): the exact sealed-baseline gate — full mix
# test under the hermetic env.
gate-hermetic:
    {{A2A_HERMETIC}} ASH_A2A_LOCAL_DEPS=1 mix test

# v26.12.15 fleet wave (hand-run): five-wave courts subset
# (03+06+07+11+13+15). Pass FILE=<path> to run one file instead.
gate-courts FILE='':
    if [ -n "{{FILE}}" ]; then {{A2A_HERMETIC}} mix test "{{FILE}}"; else {{A2A_HERMETIC}} mix test test/courts/03_langsec_wire_quarantine_court_test.exs test/courts/06_task_store_statemachine_court_test.exs test/courts/07_lease_handover_reactor_court_test.exs test/courts/11_chaos_let_it_crash_court_test.exs test/courts/13_semantic_court_test.exs test/courts/15_consequence_kernel_court_test.exs; fi

# v26.12.15 fleet wave (hand-run): test-file ratchet — the sealed baseline
# pins 24 *_test.exs files under test/ (matching test_policy.toml).
ratchet:
    test "$(find test -name '*_test.exs' | wc -l | tr -d ' ')" -eq 24

# v26.12.15 fleet wave (hand-run): restore mix.lock after sealed-baseline
# runs that touched the lock.
restore-lock:
    git restore mix.lock

# v26.12.15 fleet wave (hand-run, FM_BURNIN_8H): checkpoint audit grep trio —
# checkpoints (^iteration), FAIL count (gated to 0, receipt failures=0), and
# the burn-in process-alive check. Audit dir: ~/receipts/v26.12.15/FM_BURNIN_8H/.
burnin-audit:
    @echo "checkpoints(^iteration) = $(grep -c '^iteration' "$HOME/receipts/v26.12.15/FM_BURNIN_8H/checkpoints.toml")"
    @echo "FAIL = $(grep -c FAIL "$HOME/receipts/v26.12.15/FM_BURNIN_8H/burnin.log")"
    @test "$(grep -c FAIL "$HOME/receipts/v26.12.15/FM_BURNIN_8H/burnin.log")" -eq 0
    @if ps -p "$(cat "$HOME/receipts/v26.12.15/FM_BURNIN_8H/PID.txt")" > /dev/null 2>&1; then echo "burnin pid $(cat "$HOME/receipts/v26.12.15/FM_BURNIN_8H/PID.txt") alive"; else echo "burnin pid $(cat "$HOME/receipts/v26.12.15/FM_BURNIN_8H/PID.txt") not alive (FINISHED marker: $(test -f "$HOME/receipts/v26.12.15/FM_BURNIN_8H/FINISHED" && echo present || echo absent))"; fi
