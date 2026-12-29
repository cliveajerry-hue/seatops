#!/usr/bin/env bash
# Deletes the main database pod once while the laptop books a new seat about twice a second.
# Then compares every answer with the database. Needs the hardened setup. A DEV check with one run.
# Writes results/phase2-failover.txt and the answers in results/phase2-failover.tsv.
set -euo pipefail
cd "$(dirname "$0")"
. ./results.sh
out=results/phase2-failover.txt log=results/phase2-failover.tsv
primary() { kc -n lastseat get cluster db -o 'jsonpath={.status.currentPrimary}'; }
stamp() { date -u +%H:%M:%SZ; }
[ "$(kc get namespace lastseat -o 'jsonpath={.metadata.labels.setup}')" = hardened ] || { echo "Start the hardened setup first" >&2; exit 1; }

book_seats() { # columns: start (ms since 1970), seat, status, seconds, booking
  local seat began
  for ((seat = 101; seat <= 500; seat++)); do
    [ ! -e "$log.stop" ] || break
    began=$(date +%s%3N)
    api POST /bookings "$token" -d "{\"seat_id\":$seat}"
    printf '%s\t%s\t%s\t%s\t%s\n' "$began" "$seat" "$status" "$seconds" "$([ "$status" = 201 ] && field id || echo -)" >>"$log"
    sleep 0.3
  done
}

{
  header "Phase 2 failover check. DEV check with one run, not a final result."
  echo "Load: one booking at a time from the laptop, a new seat each time, 0.3 s apart"
  login="{\"email\":\"failover-$RANDOM@example.com\",\"password\":\"$(openssl rand -hex 12)\"}"
  api POST /auth/register "" -d "$login"
  api POST /auth/login "" -d "$login"
  token=$(field access_token)
  [ "$status" = 200 ] || { echo "BAD RUN: login gave $status"; exit 1; }
  before=$(db 'SELECT count(*) FROM bookings')
  old=$(primary)
  : >"$log"
  rm -f "$log.stop"
  trap 'touch "$log.stop"' EXIT
  echo
  echo "$(stamp) main database pod: $old, bookings before the load: $before"
  book_seats & load=$!
  sleep 10
  deleted=$(date +%s%3N)
  kc -n lastseat delete pod "$old" --wait=false
  echo "$(stamp) deleted $old"
  for _ in {1..150}; do new=$(primary); [ "$new" = "$old" ] || break; sleep 1; done
  echo "$(stamp) main database pod: $new"
  sleep 25
  touch "$log.stop"
  wait "$load"
  rm -f "$log.stop"
  trap - EXIT # it would make the file again
  kc -n lastseat wait --for=condition=Ready cluster/db --timeout=180s
  echo "$(stamp) copies ready: $(kc -n lastseat get cluster db -o 'jsonpath={.status.readyInstances}')"
  echo "standbys now: $(db "SELECT string_agg(application_name || ' ' || state || ' ' || sync_state, ', ') FROM pg_stat_replication")"
  echo
  echo "== answers"
  cut -f3 "$log" | sort | uniq -c | awk '{print "status " $2 ": " $1}'
  awk -F'\t' -v deleted="$deleted" '
    $3 != 201 { if (first == "") first = $1; last = $1 + $4 * 1000; next }
    first != "" && back == "" && $1 >= last { back = $1 }
    END { if (first == "") print "no request failed"
          else printf "first failed request %.1f s after the delete, bookings back %.1f s after the delete\n", (first - deleted) / 1000, (back - deleted) / 1000 }' "$log"
  echo
  echo "== compared with the database"
  db 'SELECT seat_id, id FROM bookings WHERE seat_id > 100 ORDER BY seat_id' | tr '|' '\t' >"$log.db"
  awk -F'\t' '
    NR == FNR { saved[$1] = $2; next }
    $3 == 201 { ok++; if (saved[$2] != $5) lost++; next }
    { unknown++; if ($2 in saved) unknown_saved++ }
    END { printf "confirmed: %d, of which missing in the database: %d\n", ok, lost
          printf "no clear answer: %d, of which saved anyway: %d\n", unknown, unknown_saved
          exit lost > 0 }' "$log.db" "$log" || echo "RESULT: LOST BOOKINGS"
  rm -f "$log.db"
  echo "seats with two active bookings: $(db "SELECT count(*) FROM (SELECT 1 FROM bookings WHERE status = 'active' GROUP BY seat_id HAVING count(*) > 1) d")"
  echo "bookings from before the load that are still there: $(db "SELECT count(*) FROM bookings WHERE seat_id <= 100") of $before"
} | tee "$out"
