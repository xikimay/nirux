#!/usr/bin/env bash
# Runs the tests with one xctest process per test class, several classes at
# a time. Each test isolates its own state (temporary folders, environment,
# its own pasteboard and defaults suite), so classes need not wait for each
# other: a serial `swift test` spent ten of the CI's thirteen minutes on them.
#
# Usage, after `swift build --build-tests`:
#   scripts/run-tests.sh [workers]
#   scripts/run-tests.sh --only <file of Module.Class lines>
#   scripts/run-tests.sh --repeat <runs> <Module.Class>...
# Workers: two per CPU, six at most (six on the CI's three cores took 2.5
# minutes; eight made tests that time themselves fail). Fails when a class
# fails, crashes or runs past NIRUX_TESTS_CLASS_TIMEOUT (600 s), or when
# fewer tests ran than `swift test list` names. Warns when all classes take
# longer than NIRUX_TESTS_BUDGET seconds, if set.
#
# --repeat is the flake gate of a new or reworked class: each run of it is
# its own process, as in the suite, and the runs go beside the heaviest
# classes, so they meet the load the suite puts on them.
set -euo pipefail

# The macOS crash report of process $1, started when file $2 was written: what
# stopped it, and the stack of the thread it stopped on. A trap in C code or in
# libdispatch prints nothing itself. The report comes up to 30 s after the crash.
print_crash_report() {
    local reports="$HOME/Library/Logs/DiagnosticReports" deadline=$((SECONDS + 60)) report
    while true; do
        while IFS= read -r report; do
            # Two JSON values, a header and the report; unreadable while it is written.
            jq -rs --argjson pid "$1" '.[1] | select(.pid == $pid)
                | .usedImages as $images | .threads[.faultingThread] as $thread
                | "Crash report: \(.termination.indicator // .exception.signal), \($thread.queue // $thread.name // "a thread without a name")",
                  (.asi // {} | to_entries[] | "  \(.key): \(.value | join(" "))"),
                  ($thread.frames[:40][] | "    \($images[.imageIndex].name)  \(.symbol // .imageOffset | tostring | .[:160])"
                      + if .sourceLine then "  \(.sourceFile):\(.sourceLine)" else "" end)' "$report" 2>/dev/null || true
        done < <(find "$reports" -name 'xctest-*.ips' -newer "$2" 2>/dev/null) | grep . && return
        if [[ $SECONDS -ge $deadline ]]; then break; fi
        sleep 1
    done
    echo "No crash report of process $1 in $reports."
}

# One class, run by a worker below. xargs, bash and perl are protected
# binaries, whose launch drops DYLD_* variables: they travel under other
# names, and perl sets them again, then becomes xctest with an alarm, so a
# class that hangs fails with its log instead of the job at its timeout.
if [[ "${1:-}" == --class ]]; then
    class="$2"
    log="$NIRUX_TESTS_WORK/$class.log"
    # A repeated class runs as Module.Class#N.
    filter="${class%%#*}"
    if [[ -n "${NIRUX_TESTS_PROFILES:-}" ]]; then
        export LLVM_PROFILE_FILE="$NIRUX_TESTS_PROFILES/$class.%p.profraw"
    fi
    start=$SECONDS
    status=0
    pid_file="$NIRUX_TESTS_WORK/$class.pid"
    run_xctest() {
        perl -e '$ENV{DYLD_FRAMEWORK_PATH} = $ENV{NIRUX_TESTS_FRAMEWORK_PATH};
        $ENV{DYLD_LIBRARY_PATH} = $ENV{NIRUX_TESTS_LIBRARY_PATH};
        open my $pid, ">", shift or die "open: $!\n"; print $pid $$; close $pid;
        alarm shift; exec { $ARGV[0] } @ARGV or die "exec $ARGV[0]: $!\n"' \
            "$pid_file" "$NIRUX_TESTS_CLASS_TIMEOUT" "$NIRUX_TESTS_XCTEST" -XCTest "$filter" "$NIRUX_TESTS_BUNDLE"
    }
    if [[ ${NIRUX_STREAM_TEST_ERRORS:-} == 1 ]]; then
        # xctest writes to the log, not a pipe: a process a test leaves running
        # inherits its output and would hold a pipe, and so the class, open. A
        # follower prints the class's first source error as it lands.
        : > "$log" # before the follower opens it
        NSUnbufferedIO=YES run_xctest > "$log" 2>&1 &
        xctest=$!
        perl -e '
            my ($log, $xctest) = @ARGV;
            open my $in, "<", $log or die "open $log: $!\n";
            while (1) {
                my $running = kill 0, $xctest;
                while (<$in>) {
                    if (!/\n\z/ && $running) { seek $in, -length $_, 1; last }
                    if (/:\d+(?::\d+)?: error: /) { chomp; print "$_\n"; exit }
                }
                exit unless $running;
                seek $in, 0, 1;
                select undef, undef, undef, 0.1;
            }' "$log" "$xctest" &
        follower=$!
        wait "$xctest" || status=$?
        wait "$follower" || true
    else
        run_xctest > "$log" 2>&1 || status=$?
    fi
    # 128 + SIGALRM.
    if [[ $status -eq 142 ]]; then
        echo "Stopped after ${NIRUX_TESTS_CLASS_TIMEOUT}s." >> "$log"
    elif [[ $status -gt 128 ]]; then
        print_crash_report "$(cat "$pid_file")" "$pid_file" >> "$log" 2>&1 || true
    fi
    elapsed=$((SECONDS - start))
    echo "$elapsed $class" >> "$NIRUX_TESTS_WORK/times"
    if [[ $status -eq 0 ]]; then
        echo "passed $class (${elapsed}s)"
    else
        echo "$class" >> "$NIRUX_TESTS_WORK/failed"
        echo "FAILED $class (${elapsed}s, exit $status)"
    fi
    exit 0
fi

if [[ -n "${NIRUX_TESTS_BUDGET:-}" && ! $NIRUX_TESTS_BUDGET =~ ^[0-9]+$ ]]; then
    echo "::error::NIRUX_TESTS_BUDGET is a number of seconds, not '$NIRUX_TESTS_BUDGET'"
    exit 1
fi

repeat=0
only=""
if [[ "${1:-}" == --only ]]; then
    only="${2:-}"
    if [[ ! -f $only ]]; then
        echo "usage: $0 --only <file of Module.Class lines>" >&2
        exit 2
    fi
    only="$(CDPATH='' cd -- "$(dirname -- "$only")" && pwd)/$(basename -- "$only")"
    set --
elif [[ "${1:-}" == --repeat ]]; then
    repeat="${2:-}"
    gated=("${@:3}")
    if [[ ! $repeat =~ ^[1-9][0-9]*$ || ${#gated[@]} -eq 0 ]]; then
        echo "usage: $0 --repeat <runs> <Module.Class>..." >&2
        exit 2
    fi
    set --
fi

cpus=$(sysctl -n hw.activecpu)
workers="${1:-$((cpus * 2 < 6 ? cpus * 2 : 6))}"
script="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/$(basename -- "$0")"
cd "$(dirname "$script")/.."

work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/nirux-tests.XXXXXX")"
trap 'rm -rf "$work"' EXIT
touch "$work/failed" "$work/times"

swift test list --skip-build > "$work/listed"
# XCTest names only: anything else (a Swift Testing test) would never run.
if grep -vE '^[A-Za-z0-9_]+\.[A-Za-z0-9_]+/[A-Za-z0-9_]+$' "$work/listed" | grep . > "$work/unknown"; then
    echo "::error::swift test list names tests this script can't run:"
    cat "$work/unknown"
    exit 1
fi
mv "$work/listed" "$work/list"
if [[ ! -s "$work/list" ]]; then
    echo "::error::swift test list named no test"
    exit 1
fi
sed -E 's#/.*##' "$work/list" | sort -u > "$work/classes"
if [[ -n $only ]]; then
    sort -u "$only" > "$work/requested"
    comm -23 "$work/requested" "$work/classes" > "$work/unknown"
    if [[ ! -s "$work/requested" || -s "$work/unknown" ]]; then
        echo "Empty selection or unknown class. Running the whole suite."
    else
        awk -F/ 'FILENAME == ARGV[1] { selected[$0] = 1; next } $1 in selected' \
            "$work/requested" "$work/list" > "$work/selected"
        mv "$work/selected" "$work/list"
        mv "$work/requested" "$work/classes"
    fi
fi

if [[ $repeat -gt 0 ]]; then
    printf '%s\n' "${gated[@]}" | awk '!seen[$0]++' > "$work/gated"
    if grep -vxF -f "$work/classes" "$work/gated" > "$work/unknown"; then
        echo "::error::no test class named $(paste -sd' ' "$work/unknown")"
        exit 1
    fi
    for (( run = 1; run <= repeat; run++ )); do
        sed "s/$/#$run/" "$work/gated"
    done > "$work/runs"
    # A run of the gated classes before each of the six heaviest other
    # classes (scripts/test-class-times.txt), then the rest of the runs.
    cut -d' ' -f2 scripts/test-class-times.txt | grep -xF -f "$work/classes" | grep -vxF -f "$work/gated" | head -6 > "$work/heavy" || true
    paste -d'\n' "$work/runs" "$work/heavy" | grep . > "$work/entries"
    # Each entry runs its class's tests once.
    expected=$(awk 'FILENAME == ARGV[1] { sub(/\/.*/, ""); tests[$0]++; next }
        { class = $0; sub(/#.*/, "", class); total += tests[class] } END { print total + 0 }' "$work/list" "$work/entries")
else
    # The longest classes first (scripts/test-class-times.sh), so the last
    # to start are short and no worker is left running a long one alone. A
    # class with no time yet may be long: it starts with them.
    awk 'FILENAME == ARGV[1] { seconds[$2] = $1; next } { print ($1 in seconds ? seconds[$1] : 999999), $1 }' \
        scripts/test-class-times.txt "$work/classes" | sort -k1,1nr -k2,2 | cut -d' ' -f2 > "$work/entries"
    expected=$(wc -l < "$work/list" | tr -d ' ')
fi
echo "$expected tests in $(wc -l < "$work/entries" | tr -d ' ') class runs, $workers at a time"

# What `swift test` sets for xctest on macOS.
platform="$(xcrun --sdk macosx --show-sdk-platform-path)/Developer"
xctest="$(xcrun --sdk macosx --find xctest)"
bundle="$(swift build --show-bin-path)/NiruxPackageTests.xctest"
export NO_COLOR=1 SWIFT_TESTING_ENABLED=0
export NIRUX_TESTS_FRAMEWORK_PATH="$platform/Library/Frameworks"
export NIRUX_TESTS_LIBRARY_PATH="$platform/usr/lib"
export NIRUX_TESTS_XCTEST="$xctest" NIRUX_TESTS_BUNDLE="$bundle" NIRUX_TESTS_WORK="$work"
export NIRUX_TESTS_CLASS_TIMEOUT="${NIRUX_TESTS_CLASS_TIMEOUT:-600}"

status=0
start=$SECONDS
# A worker always exits 0: xargs failing means one was killed.
xargs -P "$workers" -n 1 bash "$script" --class < "$work/entries" || {
    echo "::error::a worker stopped early (xargs exit $?)"
    status=1
}
elapsed=$((SECONDS - start))
echo "All classes done in ${elapsed}s"
if [[ -n "${NIRUX_TESTS_BUDGET:-}" ]]; then
    summary="Tests: ${elapsed}s, budget ${NIRUX_TESTS_BUDGET}s"
    if [[ $elapsed -gt $NIRUX_TESTS_BUDGET ]]; then
        echo "::warning::$summary"
    fi
    echo "$summary" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
fi

# A class that crashed has no summary, and one whose worker never ran no log.
executed=0
while read -r class; do
    log="$work/$class.log"
    # The last summary is the whole run's: "Executed 12 tests, with …".
    count=$({ grep -E 'Executed [0-9]+ tests?' "$log" 2>/dev/null || true; } | tail -1 | sed -E 's/.*Executed ([0-9]+) tests?.*/\1/')
    executed=$((executed + ${count:-0}))
    if ! grep -qxF "$class" "$work/failed"; then
        echo "::group::$class"
        cat "$log" 2>/dev/null || echo "(no log)"
        echo "::endgroup::"
    fi
done < "$work/entries"

echo "Slowest classes:"
{ sort -rn "$work/times" | head -15 | sed 's/^/  /'; } || true

if [[ -s "$work/failed" ]]; then
    while read -r class; do
        echo
        echo "=== $class failed:"
        cat "$work/$class.log" 2>/dev/null || echo "(no log)"
    done < "$work/failed"
    echo
    echo "Failures:"
    grep -h ': error: ' "$work"/*.log 2>/dev/null || true
    status=1
fi
if [[ $repeat -gt 0 ]]; then
    while read -r class; do
        echo "$class: $((repeat - $(grep -c "^$class#" "$work/failed" || true))) of $repeat runs passed"
    done < "$work/gated"
fi
if [[ $executed -ne $expected ]]; then
    echo "::error::$executed tests ran out of $expected listed"
    status=1
fi
echo "Executed $executed of $expected tests, $(wc -l < "$work/failed" | tr -d ' ') classes failed"
exit $status
