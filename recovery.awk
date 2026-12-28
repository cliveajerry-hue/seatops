# Reads a probe.sh log and prints the failures and the recovery time.
# Recovery runs from the start of the first failed request to the start of 30 good requests in a row.
BEGIN { FS = "\t" }
{
  good = ($3 == 200 && $5 == 0)
  if (NR == 1) { clock = $2 - $1 * 1000 }
  late = $2 - clock - $1 * 1000
  if (late > max_late) max_late = late
  if ($1 != NR - 1) missing = 1

  if (!good) {
    failed++
    if ($5 == 28) timeouts++
    if (first == "") { first = $2; first_number = $1 }
    if (recovered != "") later++
    run = 0
  } else if (first != "" && recovered == "") {
    if (++run == 1) run_start = $2
    if (run == 30) recovered = run_start
  }
}
END {
  if (NR == 0 || missing) { print "BAD RUN: requests are missing from the log"; exit 1 }
  printf "requests sent: %d\n", NR
  printf "failed: %d, of which timeouts: %d\n", failed, timeouts
  if (first == "") print "recovery: not needed, nothing failed"
  else if (recovered == "") print "recovery: NOT RECOVERED, no 30 good requests in a row"
  else printf "recovery: %.1f s\n", (recovered - first) / 1000
  printf "failed after that recovery: %d\n", later
  printf "latest start against the clock: %d ms\n", max_late
}
