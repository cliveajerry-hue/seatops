# Reads the probe.sh logs of two websites that were asked at the same time, once a second, and says if the laptop was online.
# One website can have a problem of its own, so only seconds in which both failed count against the run.
# Needs -v seconds, how long A and B booked. Exit code 1 means both failed more than once in a row, or a log is too short.
BEGIN { FS = "\t" }
{ file = FILENAME == ARGV[1] ? 1 : 2 } # not a count of files: an empty log has no lines to count
{ asked[file]++; if ($3 != 200) { bad[file, $1] = 1; failed[file]++ } }
END {
  rows = asked[1] < asked[2] ? asked[1] : asked[2]
  for (i = 0; i < rows; i++) {
    if (bad[1, i] && bad[2, i]) { both++; if (++run > worst) worst = run } else run = 0
  }
  printf "two other websites, asked once a second: %d of %d and %d of %d failed, both at once %d, %d in a row\n", failed[1], asked[1], failed[2], asked[2], both, worst
  exit worst > 1 || rows < seconds
}
