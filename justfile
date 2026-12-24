# ash_a2a root justfile — fleet Justfile law: per-lane modules live in justfile.d/,
# one import line per module, unique variable prefixes per module (bare ROOT := in
# two modules collides at parse).
#
# Lane J1-ash_a2a (ultracode fan-out, 2026-12-16) converted the hand-executed bash
# of the v26.12.15 fleet wave (sealed-baseline gates + FM_BURNIN_8H burn-in audits,
# receipts under ~/receipts/v26.12.15/) into justfile.d/40-ash-a2a-gates.just.
import 'justfile.d/40-ash-a2a-gates.just'
