#!/usr/bin/env bash
# Books seats over HTTPS in the setup that is running, and writes a result file.
# Run it right after ./seatops.sh setup, because it expects untouched test data.
# Usage: ./lastseat_check.sh FILE
set -euo pipefail
cd "$(dirname "$0")"
. ./results.sh
out=${1:?name the result file}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

expect() { # WHAT STATUS, checks the last answer
  local verdict=ok
  [ "$status" = "$2" ] || { verdict="FAILED, expected $2"; touch "$tmp/failed"; }
  printf '%-58s %s  %5.2f s  %s\n' "$1" "$status" "$seconds" "$verdict"
}
same() { # WHAT ACTUAL EXPECTED
  local verdict=ok
  [ "$2" = "$3" ] || { verdict="FAILED, expected $3"; touch "$tmp/failed"; }
  printf '%-58s %s  %s\n' "$1" "$2" "$verdict"
}
sign_in() { # EMAIL, registers and logs in, then sets token
  local login
  login="{\"email\":\"$1\",\"password\":\"$(openssl rand -hex 12)\"}"
  api POST /auth/register "" -d "$login"; expect "$1 registers" 201
  api POST /auth/login "" -d "$login"; expect "$1 logs in" 200
  token=$(field access_token)
}
confirm() { api POST "/seats/$2/confirm" "$1" -H "Idempotency-Key: $3"; } # TOKEN SEAT KEY
counts() { db "SELECT (SELECT count(*) FROM users) || ' users, ' || (SELECT count(*) FROM bookings) || ' bookings, ' || (SELECT count(*) FROM seats WHERE NOT taken AND held_by IS NULL) || ' free seats'"; }

node_memory() {
  ./seatops.sh ssh "$1" free -m | awk -v node="seatops-$1" '/^Mem:/ {printf "%s: used %d, available %d, total %d\n", node, $3, $7, $2}'
}

{
  header "Phase 2 booking check. DEV check, not a final result."
  echo "LastSeat setup: $(kc get namespace lastseat -o 'jsonpath={.metadata.labels.setup}')"
  echo
  echo "== what runs where"
  kc -n lastseat get pods -o wide --no-headers | awk '$3 == "Running" {print $1, $2, $7}' | column -t
  kc -n lastseat get pods -o 'jsonpath={range .items[*].status.containerStatuses[*]}{.name}{" "}{.imageID}{"\n"}{end}' | sort -u
  echo "PostgreSQL $(db 'SHOW server_version'), shared_buffers $(db 'SHOW shared_buffers'), synchronous_commit $(db 'SHOW synchronous_commit')"
  echo "synchronous_standby_names: $(db 'SHOW synchronous_standby_names')"
  echo "standbys: $(db "SELECT string_agg(application_name || ' ' || state || ' ' || sync_state, ', ' ORDER BY application_name) FROM pg_stat_replication")"
  echo "app database connections: $(db "SELECT count(*) FROM pg_stat_activity WHERE usename = 'lastseat'")"
  kc -n lastseat get pdb -o 'custom-columns=DISRUPTION BUDGET:.metadata.name,MIN:.spec.minAvailable,MAX DOWN:.spec.maxUnavailable,ALLOWED NOW:.status.disruptionsAllowed'
  echo
  echo "== the same in both setups"
  kc -n kube-system get pods -l k8s-app=kube-dns -o wide --no-headers | awk '{print "DNS", $1, $3, $7}'
  echo "DNS copy used by each node: $(kc -n kube-system get endpointslice -l k8s-app=kube-dns -o 'jsonpath={range .items[*].endpoints[*]}{.nodeName}{" asks the copy for "}{.hints.forNodes[*].name}{", "}{end}')"
  kc -n cnpg-system get pods -o wide --no-headers | awk '{print "operator", $1, $3, $7}'
  echo
  echo "== bookings over https://$HOST"
  same "clean test data" "$(counts)" "0 users, 0 bookings, 500 free seats"
  sign_in ann@example.com; ann=$token
  sign_in bob@example.com; bob=$token
  api POST /seats/1/hold "$ann"; expect "Ann holds seat 1" 201
  api POST /seats/1/hold "$bob"; expect "Bob tries to hold seat 1" 409
  api POST /bookings "$bob" -d '{"seat_id":1}'; expect "Bob tries to book seat 1" 409
  confirm "$ann" 1 ann-1; expect "Ann confirms seat 1" 201; booking=$(field id)
  confirm "$ann" 1 ann-1; expect "Ann sends the same confirm again" 201
  same "it is still the same booking" "$(field id)" "$booking"
  api POST /bookings "$bob" -d '{"seat_id":1}'; expect "Bob tries to book seat 1 again" 409
  api DELETE "/bookings/$booking" "$bob"; expect "Bob tries to cancel Ann's booking" 404
  api DELETE "/bookings/$booking" "$ann"; expect "Ann cancels her booking" 204
  api POST /bookings "$bob" -d '{"seat_id":1}'; expect "Bob books seat 1, which is free again" 201
  same "active bookings of seat 1 in the database" "$(db "SELECT string_agg(u.email, ', ') FROM bookings b JOIN users u ON u.id = b.user_id WHERE seat_id = 1 AND status = 'active'")" "bob@example.com"
  echo
  echo "== command_timeout=5: a confirm while psql holds the row lock of seat 2 for 15 seconds"
  api POST /seats/2/hold "$ann"; expect "Ann holds seat 2" 201
  db "BEGIN; SELECT 'locked' FROM seats WHERE id = 2 FOR UPDATE; SELECT pg_sleep(15); COMMIT" >"$tmp/lock" & lock=$!
  for _ in {1..20}; do
    [ "$(db "SELECT count(*) FROM pg_stat_activity WHERE query LIKE 'BEGIN; SELECT ''locked''%' AND wait_event = 'PgSleep'")" != 1 ] || break
  done
  confirm "$ann" 2 ann-2; expect "Ann confirms seat 2, which is locked" 500
  same "it took 5 to 7 seconds" "$(awk -v s="$seconds" 'BEGIN {print (s >= 5 && s < 7) ? "yes" : "no"}')" yes
  api POST /seats/3/hold "$ann"; expect "the next request, a hold of seat 3" 201
  same "psql still holds the lock" "$(db "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'PgSleep'")" 1
  same "bookings of seat 2 after the timeout" "$(db 'SELECT count(*) FROM bookings WHERE seat_id = 2')" 0
  wait "$lock"
  confirm "$ann" 2 ann-2; expect "Ann confirms seat 2 after the lock is gone" 201
  echo
  echo "== memory in MB, just after the bookings"
  each_node node_memory
  kc top pods -n lastseat --containers | tr -d '\r'
  kc top pods -n cnpg-system | tr -d '\r'
  kc -n kube-system top pods -l k8s-app=kube-dns | tr -d '\r'
  echo
  if [ -e "$tmp/failed" ]; then echo "RESULT: BAD RUN, see FAILED above"; else echo "RESULT: every check passed"; fi
} | tee "$out"
[ ! -e "$tmp/failed" ]
