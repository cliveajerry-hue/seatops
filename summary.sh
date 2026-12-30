#!/usr/bin/env bash
# Puts the results of ./failure_test.sh next to each other. Reads the result files and raw logs and writes results/phase3-summary.txt.
# Recovery time counts every right answer within 10 s as good, so a wait of 9 s does not show there. That is why the waits are here too.
set -euo pipefail
cd "$(dirname "$0")"
value() { sed -n "s/^$2: //p" "$1" | tail -1; } # FILE NAME

{
  echo "Phase 3 summary. DEV checks with one run each, not final results. Written by summary.sh from the files named in the last column."
  echo "FAILED, RECOVERY and the waits: users A and B. LOST, DOUBLE and UNKNOWN: all three users."
  echo "SLOW: right answers that took more than 2 s. LONGEST: the longest wait for a right answer that came within 10 s."
  echo "HUNG: the longest wait of a failed request. k6 gives up after 45 s."
  echo "First 5 s: every request of A and B that started in the first 5 s of the outage, right or wrong. Long ones probably used a connection to the dead node."
  row='%-9s %-7s %-60s %-5s %-8s %-6s %-5s %-7s %-12s %s\n'
  for test in none app-crash db-crash app-node db-node; do
    printf '\n== %s\n' "$test"
    # shellcheck disable=SC2059 # the format is fixed, just above
    printf "$row" SETUP FAILED RECOVERY SLOW LONGEST HUNG LOST DOUBLE UNKNOWN FILE
    for file in results/phase3-{basic,hardened}-"$test"-[0-9]*.txt; do
      [ -e "$file" ] || continue
      [ "$(value "$file" RESULT)" = valid ] || { echo "not used: $file, $(grep -m 1 '^BAD RUN' "$file")"; continue; }
      setup=${file#results/phase3-}
      read -r slow longest hung < <(awk -F'\t' '$1 == "C" { next }
        ($4 == 201 || $4 == 409) && $5 <= 10 { if ($5 > 2) slow++; if ($5 > longest) longest = $5; next }
        $5 > hung { hung = $5 }
        END { printf "%d %.1fs %s\n", slow, longest, hung == "" ? "-" : sprintf("%.1fs", hung) }' "${file%.txt}.tsv")
      # shellcheck disable=SC2059
      printf "$row" "${setup%%-*}" "$(value "$file" 'failed requests')" "$(value "$file" 'recovery time' | sed 's/^NOT RECOVERED, //; s/^not needed, //')" \
        "$slow" "$longest" "$hung" "$(value "$file" 'lost bookings')" "$(value "$file" 'double bookings')" \
        "$(value "$file" 'unknown bookings' | sed 's/, of which saved: / (/; s/$/ saved)/')" "$file"
      [[ $test != *-node ]] || awk -F'\t' '$1 == "C" { next }
        NR == FNR { if (!(($4 == 201 || $4 == 409) && $5 <= 10) && (!first || $3 < first)) first = $3; next }
        $3 >= first && $3 < first + 5000 { n++; if (min == "" || $5 < min) min = $5; if ($5 > max) max = $5 }
        END { printf "          first 5 s: %d requests took %.1f to %.1f s\n", n, min, max }' "${file%.txt}.tsv" "${file%.txt}.tsv"
    done
  done
} | tee results/phase3-summary.txt
