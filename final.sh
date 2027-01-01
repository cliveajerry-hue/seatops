#!/usr/bin/env bash
# Runs the final rounds: every failure test in basic, then every one in hardened, and again. The rules are in PLAN.md.
# A bad run stays in results/ and is repeated right away, at most 3 times in total. A round only starts if it can end before
# DEADLINE, and so does a repeat. Writes one line per run to results/phase4-rounds.txt.
# Nothing in this folder may be edited or committed until it says "ended", because every run names the commit.
# Usage: ./final.sh DEADLINE, a time like 2027-01-01T17:30:00Z. TRIAL=1 runs one short round with two tests.
set -euo pipefail
cd "$(dirname "$0")"
. ./results.sh

deadline=$(date -d "${1:?when must it be done}" +%s)
rounds=3 repeats=3 round_minutes=150 prefix=phase4 tests=(none app-crash db-crash app-node db-node)
if [ "${TRIAL:-}" = 1 ]; then rounds=1 repeats=0 round_minutes=40 prefix=trial tests=(none db-node); fi
out=results/$prefix-rounds.txt
git diff --quiet HEAD -- . ':!results' || { echo "Stopped: commit the changes first, every run names the commit" >&2; exit 1; }
[ ! -e "$out" ] || { echo "Stopped: $out exists, so these rounds already ran" >&2; exit 1; }
say() { echo "$*" | tee -a "$out"; }
healthy_again() { # a drop of the home internet must not end the night, so about 30 minutes
  for _ in {1..6}; do if wait_healthy; then return 0; fi; done
  return 1
}

header "Order of the runs, $rounds rounds planned, at most $repeats repeats." | tee "$out"
for ((round = 1; round <= rounds; round++)); do
  if ((EPOCHSECONDS + round_minutes * 60 > deadline)); then say "round $round not started: not enough time"; break; fi
  for setup in basic hardened; do
    for t in "${tests[@]}"; do
      while :; do
        ./failure_test.sh "$setup" "$t" || say "round $round: the script of the next line ended with an error" # its file says if the run counts
        file=$(find results -name "$prefix-$setup-$t-[0-9]*.txt" | sort -V | tail -1)
        result=$(sed -n 's/^RESULT: //p' "$file")
        say "round $round: $file $result"
        healthy_again || { say "stopped: the cluster did not come back"; exit 1; }
        [ "$result" != valid ] || break
        if ((repeats == 0)); then say "not repeated: no repeats left"; break; fi
        if ((EPOCHSECONDS + 25 * 60 > deadline)); then say "not repeated: not enough time"; break; fi
        repeats=$((repeats - 1))
        say "repeated, $repeats repeats left"
      done
    done
  done
done
say "ended: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
