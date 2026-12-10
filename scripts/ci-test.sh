#!/usr/bin/env bash
# Runs the test suite with a time limit. A test that hangs (a keychain prompt nobody can answer on a headless runner,
# a wait that never ends) fails the run after TEST_TIMEOUT seconds and is named, instead of holding CI until the job
# timeout with no output: Swift Testing reports each test as it starts and ends to an event stream, and the tests
# that started and never ended are printed.
#   scripts/ci-test.sh [swift test options…]      TEST_TIMEOUT=300 by default
set -uo pipefail
cd "$(dirname "$0")/.."
limit="${TEST_TIMEOUT:-300}"
events="$(mktemp -t snatch-test-events)"
trap 'rm -f "$events"' EXIT

swift build --build-tests "$@" || exit $?

# The tests run in their own process group. On a timeout the watchdog samples swift test and every process under it
# (the test runner is not always in that group), then stops them all.
perl -e '
  my $limit = shift;
  my $pid = fork() // die "fork: $!";
  if ($pid == 0) { setpgrp(0, 0); exec @ARGV or die "exec: $!"; }
  $SIG{ALRM} = sub {
    # Where every thread of the stuck processes is waiting, before they are stopped.
    my @all = ($pid); for (my $i = 0; $i < @all; $i++) { push @all, split /\s+/, `pgrep -P $all[$i]` }
    for my $p (grep { $_ } @all) {
      next unless $p;
      my $name = `ps -o comm= -p $p`; chomp $name;
      print "::group::threads of $p $name\n"; system("sample", $p, "2", "-mayDie"); print "::endgroup::\n";
    }
    kill "TERM", -$pid, @all; sleep 5; kill "KILL", -$pid, @all; waitpid($pid, 0); exit 124;
  };
  alarm $limit;
  waitpid($pid, 0);
  exit(($? & 127) ? 128 + ($? & 127) : $? >> 8);
' "$limit" swift test --skip-build --experimental-event-stream-output "$events" --experimental-event-stream-version 0 "$@"
status=$?

if [ "$status" -eq 124 ]; then
  echo "::error::the tests did not finish within ${limit}s"
  python3 - "$events" <<'PY'
import json, sys
started, ended, last = {}, set(), []
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    try:
        e = json.loads(line)
    except ValueError:
        continue
    if e.get("kind") != "event":
        continue
    p = e["payload"]
    tid = p.get("testID")
    if p.get("kind") == "testStarted" and tid:
        started[tid] = p["instant"]["since1970"]
    elif p.get("kind") in ("testEnded", "testSkipped") and tid:
        ended.add(tid)
    for m in p.get("messages", []):
        last.append(m.get("text", ""))
hung = [t for t in started if t not in ended]
if not started:
    print("::error::no Swift Testing test started: the hang is before them (test bundle load, XCTest phase or a static initializer)")
for t in hung:
    print(f"::error::still running when stopped: {t}")
print(f"{len(ended)} tests finished, {len(hung)} still running. Last events:")
for m in last[-15:]:
    print("  " + m)
PY
fi
exit "$status"
