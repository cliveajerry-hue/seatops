#!/usr/bin/env bash
# Checks bookings.awk against made-up answers and a made-up database, with every kind of problem it must find.
set -euo pipefail
cd "$(dirname "$0")"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT

# 200 seats in 100 s. A gets every seat, B is refused, C asks 20 s later and is refused. Booking ids are seat + 1000.
good() {
  awk -v OFS='\t' 'BEGIN {
    for (s = 1; s <= 200; s++) {
      t = 1000000 + (s - 1) * 500
      print "A", s, t, 201, 0.4, s + 1000, 0, "app"
      print "B", s, t, 409, 0.4, "-", 1409, "app"
      print "C", s, t + 20000, 409, 0.4, "-", 1409, "app"
      print s + 1000, s, "A", "active" >"'"$dir/db"'"
    }
  }' >"$dir/log"
}
# Changes the answer of one user for seats FROM to TO: status, seconds, booking id, who wrote it.
answer() { # USER FROM TO STATUS SECONDS ID BY
  awk -F'\t' -v OFS='\t' -v u="$1" -v from="$2" -v to="$3" -v st="$4" -v sec="$5" -v id="$6" -v by="$7" \
    '$1 == u && $2 >= from && $2 <= to { $4 = st; $5 = sec; $6 = id; $8 = by } { print }' "$dir/log" >"$dir/new"
  mv "$dir/new" "$dir/log"
}
unsave() { sed -i -E "/^[0-9]+\t$1\t/d" "$dir/db"; } # SEAT
check() { rc=0; out=$(awk -v seconds=100 -v late=20 "$@" -f bookings.awk "$dir/db" "$dir/log") || rc=$?; }
expect() { grep -qxF -- "$1" <<<"$out" || { printf 'expected "%s" in:\n%s\n' "$1" "$out" >&2; exit 1; }; }
valid() { [ "$rc" = 0 ] || { printf 'should be a valid run:\n%s\n' "$out" >&2; exit 1; }; }
invalid() { [ "$rc" = 1 ] || { echo "a bad run was not noticed: $1" >&2; exit 1; }; expect "BAD RUN: $1"; }

good
check; valid
expect "requests by A and B: 400"
expect "failed requests: 0"
expect "confirmed: 200, refused: 200"
expect "recovery time: not needed, nothing failed"
expect "user C, 20 s later: 200 requests, 0 confirmed, 200 refused, 0 failed"
expect "lost bookings: 0"
expect "double bookings: 0"
expect "unknown bookings: 0, of which saved: 0"
expect "refused although nobody has the seat: 0"

# One of each problem. Seat 10 is lost. Seat 20 is lost and sold again to C. A has no answer for seats 30 and 40, and only 40 was saved.
good
unsave 10
unsave 20
answer C 20 20 201 0.4 5000 app
printf '5000\t20\tC\tactive\n' >>"$dir/db"
answer A 30 30 000 45 - -
answer B 30 30 201 0.4 6000 app
unsave 30
printf '6000\t30\tB\tactive\n' >>"$dir/db"
answer A 40 40 500 5.4 - -
check; valid
expect "lost bookings: 2"
expect "double bookings: 1"
expect "unknown bookings: 2, of which saved: 1"
expect "refused although nobody has the seat: 1"
expect "failed requests: 2"
expect "all three users, failed with no answer, k6 error 0: 1, took 45.0 to 45.0 s"
expect "all three users, failed with status 500: 1, took 5.4 to 5.4 s"

# Two active bookings of one seat in the database.
good
answer B 50 50 201 0.4 7000 app
printf '7000\t50\tB\tactive\n' >>"$dir/db"
check; valid
expect "double bookings: 1"
expect "lost bookings: 0"

# A booking that belongs to someone else than the user who was told so counts as lost.
good
sed -i -E 's/^(1010\t10\t)A/\1B/' "$dir/db"
answer B 10 10 500 0.4 - -
check; valid
expect "lost bookings: 1"

# The failure is asked for at seat 101 (50 s in). A and B fail for seats 103 to 112, so recovery takes 5 s.
fails() { good; for s in {103..112}; do unsave "$s"; done; answer A 103 112 500 0.4 - -; answer B 103 112 500 0.4 - -; }
fails
check -v failed_at=1050000; valid
expect "failed requests: 20"
expect "first failure after the command: 1.0 s"
expect "recovery time: 5.0 s"

# C's failures and late answers count apart. C asked for seat 65 at the same time as A and B for seat 105.
# Joined by seat number, C would move the start of the outage back to seat 65, before the failure.
fails
answer C 63 72 500 0.4 - -
check -v failed_at=1050000; valid
expect "failed requests: 20"
expect "recovery time: 5.0 s"
expect "user C, 20 s later: 200 requests, 0 confirmed, 190 refused, 10 failed"

# An answer after more than 10 s is a failure, but still a confirmed booking.
good
answer A 103 103 201 12 1103 app
check -v failed_at=1050000; valid
expect "failed requests: 1"
expect "recovery time: 0.5 s"
expect "confirmed: 200, refused: 200"

# 59 good seats are not enough. The outage starts at seat 103 and ends at seat 163 or never.
fails
answer B 113 113 500 0.4 - -
answer B 141 141 500 0.4 - -
check -v failed_at=1050000; valid
expect "recovery time: NOT RECOVERED in the 48.5 s that A and B went on booking"

# The node goes on again at seat 161 (80 s in). Good seats from then on do not count.
fails
check -v failed_at=1050000 -v off_from=1050000 -v off_until=1080000; valid
expect "recovery time: NOT RECOVERED, not back while the node was off for 0.5 minutes"
fails
check -v failed_at=1050000 -v off_from=1050000 -v off_until=1086000; valid
expect "recovery time: 5.0 s"
fails
answer A 190 191 500 0.4 - -
check -v failed_at=1050000 -v off_from=1050000 -v off_until=1086000; valid
expect "recovery time: 5.0 s"
expect "failed requests after the node was switched on: 2"

# Back for 61 seats, then out again. The short recovery time must not stand alone.
good; answer A 103 103 500 0.4 - -; answer A 165 200 500 0.4 - -
check -v failed_at=1050000; valid
expect "recovery time: 0.5 s, but 36 more seats failed later"

# Nothing fails until the node comes back.
good; answer A 190 191 500 0.4 - -
check -v failed_at=1050000 -v off_from=1050000 -v off_until=1086000; valid
expect "recovery time: nothing failed while the node was off, but 2 seats after it was switched on"

# Bad runs.
good; answer C 5 5 500 0.4 - -; check -v none=1; invalid "a request failed with nothing broken"
fails; answer A 50 50 409 0.4 - app; unsave 50; check -v failed_at=1050000; invalid "a seat was not sold right before the failure"
fails; answer B 90 90 500 0.4 - -; check -v failed_at=1050000; invalid "a request failed before the failure"
good; echo "Request Failed" >>"$dir/log"; check; invalid "the log has a line that load.js did not write"
good; sed -i 77d "$dir/log"; check; invalid "k6 skipped or lost requests"
good; answer C 200 200 OLD 0 - -; check; invalid "a login was more than 14 minutes old, so a request was not sent"
good; answer A 5 5 401 0.4 - app; unsave 5; check; invalid "LastSeat answered 401, so the test itself is broken"
good; answer A 5 5 404 0.4 - -; unsave 5; check; valid
good; printf '9999\t300\tA\tactive\n' >>"$dir/db"; check; invalid "the database has a booking that no request explains"
good; awk -F'\t' -v OFS='\t' '$2 == 9 && $1 != "C" { $3 += 1500 } { print }' "$dir/log" >"$dir/new"; mv "$dir/new" "$dir/log"
check; invalid "k6 started a request more than a second late"
: >"$dir/db"; good; : >"$dir/db"; check; valid; expect "lost bookings: 200"

# online.awk: 10 seconds of two websites, one letter per second, g is good and x is failed.
site() { for ((i = 0; i < ${#1}; i++)); do printf '%s\t%s\t%s\t0.1\t0\t-\n' "$i" "$((1000000 + i * 1000))" "$([ "${1:i:1}" = g ] && echo 200 || echo 000)"; done; }
online() { # EXIT_CODE FIRST SECOND LINE
  site "$2" >"$dir/one"; site "$3" >"$dir/two"
  rc=0; out=$(awk -v seconds=10 -f online.awk "$dir/one" "$dir/two") || rc=$?
  [ "$rc" = "$1" ] || { echo "online.awk gave $rc instead of $1 for $2 $3" >&2; exit 1; }
  expect "two other websites, asked once a second: $4"
}
online 0 gggggggggg gggggggggg "0 of 10 and 0 of 10 failed, both at once 0, 0 in a row"
online 0 xxxxxxxxxx gggggggggg "10 of 10 and 0 of 10 failed, both at once 0, 0 in a row" # one website is down
online 0 xxxxxggggg gggggxxxxx "5 of 10 and 5 of 10 failed, both at once 0, 0 in a row" # never at the same time
online 0 gxgxgggggg gxgxgggggg "2 of 10 and 2 of 10 failed, both at once 2, 1 in a row"
online 1 gggxxggggg ggxxxggggg "2 of 10 and 3 of 10 failed, both at once 2, 2 in a row"
online 1 gggg gggggggggg "0 of 4 and 0 of 10 failed, both at once 0, 0 in a row" # the first probe stopped early
: >"$dir/one"; site gggggggggg >"$dir/two"
if awk -v seconds=10 -f online.awk "$dir/one" "$dir/two" >/dev/null; then echo "a website that was never asked was not noticed" >&2; exit 1; fi

echo "bookings_test: ok"
