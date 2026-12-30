# Compares the answers from load.js with the bookings in the database and prints the result of one test.
# First file: booking id, seat, user and status from the database, with tabs. Second file: the log of load.js.
# Needs -v seconds (how long A and B booked) and -v late (how much later C asked).
# Optional: -v failed_at (when the failure was asked for, ms since 1970), -v off_from and -v off_until (while the node was off),
# and -v none=1 (nothing was broken, so nothing may fail).
# Failures, the check before the failure and the recovery time use users A and B only, by the start of each request.
# C asks for a seat later, so C is reported apart. Lost and double bookings count all three.
# Exit code 1 means a BAD RUN: the numbers must not be used.
function bad(why) { if (!(why in said)) print "BAD RUN: " why; said[why] = 1; is_bad = 1 }

BEGIN { RATE = 2; SLOW = 10; IN_A_ROW = 60; FS = "\t" }

FILENAME == ARGV[1] {
  rows++
  if ($4 == "active") { active[$2]++; if (active[$2] == 2) sold_twice[$2] = 1 }
  saved[$2, $3] = $1
  if ($4 != "active") inactive[$2, $3] = 1
  next
}

NF != 8 || $1 !~ /^[ABC]$/ { bad("the log has a line that load.js did not write"); next }

{
  user = $1; seat = $2; start = $3; status = $4; took = $5; id = $6
  if ((user, seat) in seen) bad("a request is in the log twice")
  seen[user, seat] = 1
  sent[user]++
  if (seat > last_seat) last_seat = seat
  if (status == "OLD") { bad("a login was more than 14 minutes old, so a request was not sent"); next }
  # A 404 can also come from Traefik when no app pod is left. Only LastSeat's own answer means the test is broken.
  if (status ~ /^4/ && status != 409 && $8 == "app") bad("LastSeat answered " status ", so the test itself is broken")

  is_ab = user != "C"
  if (is_ab) {
    begins[seat] = start
    offset = start - (seat - 1) * 1000 / RATE
    if (earliest == "" || offset < earliest) earliest = offset
    if (latest == "" || offset > latest) latest = offset
  }
  ok = (status == 201 || status == 409) && took <= SLOW
  if (!ok) {
    failures[is_ab]++
    if (none) bad("a request failed with nothing broken")
    if (is_ab) {
      broken[seat] = 1
      if (failed_at != "" && start < failed_at) bad("a request failed before the failure")
      if (off_until != "" && start >= off_until) after_on++
    }
    kind = status == "000" ? "no answer, k6 error " $7 : "status " status
    count[kind]++
    if (!(kind in shortest) || took < shortest[kind]) shortest[kind] = took
    if (took > longest[kind]) longest[kind] = took
  }

  if (status == 201) {
    confirmed[is_ab]++
    told[seat]++
    if (told[seat] == 2) sold_twice[seat] = 1
    if (is_ab) sold[seat]++
    if (saved[seat, user] != id || (seat, user) in inactive) lost++
    explained[seat, user] = 1
  } else if (status == 409) {
    refused[is_ab]++
    refused_seat[seat] = 1
  } else {
    unknown++
    if ((seat, user) in saved) unknown_saved++
    explained[seat, user] = 1
  }
}

END {
  seats = seconds * RATE
  for (s = 1; s <= seats; s++)
    if (!(("A", s) in seen) || !(("B", s) in seen) || !(("C", s) in seen)) { bad("k6 skipped or lost requests"); break }
  if (last_seat > seats) bad("k6 sent more seats than planned")
  if (latest - earliest > 1000) bad("k6 started a request more than a second late")
  for (key in saved) if (!(key in explained)) { bad("the database has a booking that no request explains"); break }

  for (s = 1; s <= seats; s++) {
    if (broken[s] || sold[s] != 1) {
      unsold++
      if (first == "" && (off_until == "" || begins[s] < off_until)) first = begins[s]
      if (recovered != "" && !(off_until != "" && begins[s] >= off_until)) again++
      run = 0
    } else if (first != "" && recovered == "" && (off_until == "" || begins[s] < off_until)) {
      if (++run == 1) run_start = begins[s]
      if (run == IN_A_ROW) recovered = run_start
    }
  }
  if (none && unsold) bad("a seat was not sold right with nothing broken")
  if (failed_at != "" && first != "" && first < failed_at) bad("a seat was not sold right before the failure")
  for (s in refused_seat) if (!active[s]) nobody++
  for (s in sold_twice) twice++

  print "requests by A and B: " sent["A"] + sent["B"] + 0
  print "failed requests: " failures[1] + 0
  print "confirmed: " confirmed[1] + 0 ", refused: " refused[1] + 0
  print "seats not sold right the first time: " unsold + 0 " of " seats
  if (failed_at != "" && first != "") printf "first failure after the command: %.1f s\n", (first - failed_at) / 1000
  if (first == "" && unsold) print "recovery time: nothing failed while the node was off, but " unsold " seats after it was switched on"
  else if (first == "") print "recovery time: not needed, nothing failed"
  else if (recovered != "") printf "recovery time: %.1f s%s\n", (recovered - first) / 1000, again ? ", but " again " more seats failed later" : ""
  else if (off_until != "") printf "recovery time: NOT RECOVERED, not back while the node was off for %.1f minutes\n", (off_until - off_from) / 60000
  else printf "recovery time: NOT RECOVERED in the %.1f s that A and B went on booking\n", (begins[seats] - first) / 1000
  if (off_until != "") print "failed requests after the node was switched on: " after_on + 0
  print "user C, " late " s later: " sent["C"] + 0 " requests, " confirmed[0] + 0 " confirmed, " refused[0] + 0 " refused, " failures[0] + 0 " failed"
  print "bookings in the database: " rows + 0
  print "lost bookings: " lost + 0
  print "double bookings: " twice + 0
  print "unknown bookings: " unknown + 0 ", of which saved: " unknown_saved + 0
  print "refused although nobody has the seat: " nobody + 0
  fflush() # or the sorted lines could come first
  for (kind in count) printf "all three users, failed with %s: %d, took %.1f to %.1f s\n", kind, count[kind], shortest[kind], longest[kind] | "sort"
  close("sort")
  printf "latest start against the clock: %d ms\n", latest - earliest
  exit is_bad
}
