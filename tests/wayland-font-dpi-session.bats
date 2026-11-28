#!/usr/bin/env bats
# Tests for wayland-font-dpi-session. Run from the root of the repository:
# bats tests

SCRIPT="$BATS_TEST_DIRNAME/../wayland-font-dpi-session"
UNIT="$BATS_TEST_DIRNAME/../wayland-font-dpi-session.service"

setup() {
    CACHE="$BATS_TEST_TMPDIR/cache"
    STUBS="$BATS_TEST_TMPDIR/stubs"
    GSETTINGS_LOG="$BATS_TEST_TMPDIR/gsettings.log"
    GSETTINGS_FACTOR="$BATS_TEST_TMPDIR/text-scaling-factor"
    SYSTEMCTL_LOG="$BATS_TEST_TMPDIR/systemctl.log"
    USER_ENVIRONMENT="$BATS_TEST_TMPDIR/user-environment"
    DAEMON_LOG="$BATS_TEST_TMPDIR/daemon.log"
    DAEMON_PID=
    mkdir -p "$CACHE" "$STUBS"

    # The environment of the person executing the tests must not decide the
    # result: a COSMIC session or a display-manager USER would cause main to
    # exit early. GSETTINGS_BACKEND=memory keeps the actual gsettings separated
    # from the desktop settings even if the stub below cannot be run, for
    # instance on a noexec TMPDIR.
    export USER=tester XDG_CURRENT_DESKTOP=niri GSETTINGS_BACKEND=memory

    # A stub records the gsettings calls rather than modifying the desktop
    # settings of whoever runs the tests. It keeps the factor in a file,
    # beginning with the schema default, and outputs it in the same manner
    # that gsettings prints a double: 1.465 as 1.4650000000000001, and 1
    # as 1.0. `GSETTINGS_NO_SCHEMA` causes it to fail just as gsettings does
    # when the schema is not installed. It reports the key's range as gsettings
    # does, from 0.5 to 3.0 unless `GSETTINGS_MIN` and `GSETTINGS_MAX` define
    # different bounds, and rejects a factor falling outside that range with the
    # exact message gsettings gives. `GSETTINGS_LOSES_SET` causes set to
    # conclude with status 0 even though the factor never arrives, just as with
    # GSETTINGS_BACKEND=memory, and set writes `GSETTINGS_SET_SAYS` to stderr,
    # where gsettings prints a warning from GLib.
    echo 1.0 > "$GSETTINGS_FACTOR"
    export GSETTINGS_LOG GSETTINGS_FACTOR
    cat > "$STUBS/gsettings" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$GSETTINGS_LOG"
if [ -n "${GSETTINGS_NO_SCHEMA:-}" ]; then
    echo "No such schema “$2”" >&2
    exit 1
fi
min=${GSETTINGS_MIN:-0.5} max=${GSETTINGS_MAX:-3.0}
case "$1" in
    range) echo "range d $min $max" ;;
    get) awk '{ s = sprintf("%.17g", $1); if (s !~ /\./) s = s ".0"; print s }' "$GSETTINGS_FACTOR" ;;
    set)
        if ! awk -v f="$4" -v lo="$min" -v hi="$max" 'BEGIN { exit !(f + 0 >= lo + 0 && f + 0 <= hi + 0) }'; then
            echo "The provided value is outside of the valid range" >&2
            exit 1
        fi
        if [ -n "${GSETTINGS_SET_SAYS:-}" ]; then printf '%s\n' "$GSETTINGS_SET_SAYS" >&2; fi
        if [ -z "${GSETTINGS_LOSES_SET:-}" ]; then printf '%s\n' "$4" > "$GSETTINGS_FACTOR"; fi ;;
esac
STUB
    # The systemctl stub serves the systemd user environment from a file, so
    # the tests never query or change the real user manager.
    printf '#!/bin/sh\necho "$*" >> "%s"\n[ "$*" = "--user show-environment" ] && cat "%s" 2>/dev/null\nexit 0\n' \
        "$SYSTEMCTL_LOG" "$USER_ENVIRONMENT" > "$STUBS/systemctl"
    # logind is responded to by a stub as well, because the session of whoever
    # runs the tests must not decide the result either. It remains ignorant
    # until LOGINCTL_DISPLAY and LOGINCTL_DESKTOP say otherwise, which is the
    # state on a machine without logind and the state in which the environment
    # decides.
    cat > "$STUBS/loginctl" <<'STUB'
#!/bin/sh
case "$*" in
    *show-user*)    printf '%s\n' "${LOGINCTL_DISPLAY:-}" ;;
    *show-session*) printf '%s\n' "${LOGINCTL_DESKTOP:-}" ;;
esac
exit 0
STUB
    chmod +x "$STUBS/gsettings" "$STUBS/systemctl" "$STUBS/loginctl"
    PATH="$STUBS:$PATH"
}

teardown() {
    # Signal only processes in the daemon's process group whose command line
    # names this test's cache, so that a reused PID can never take unrelated
    # processes with it.
    if [[ -n $DAEMON_PID ]]; then
        pkill -g "$DAEMON_PID" -f "$CACHE" 2>/dev/null || true
    fi
}

# Replaces display-info just as wayland-display-info does: write a
# temporary file, then rename it over the cache file.
publish() {
    printf '%s' "$1" > "$CACHE/display-info.tmp"
    mv "$CACHE/display-info.tmp" "$CACHE/display-info"
}

# Runs a command with the session script sourced and its cache diverted to
# the test directory. The timeout turns a main that keeps running, for
# instance after a broken early exit, into a failure rather than a hanging
# suite.
session() {
    # shellcheck disable=SC2016
    timeout 10 bash -c 'source "$1"; CACHE_DIR=$2; CACHE_FILE=$2/display-info; DESKTOP_WAIT_SECONDS=${TEST_DESKTOP_WAIT:-2}; "${@:3}"' \
        _ "$SCRIPT" "$CACHE" "$@"
}

# Starts the daemon within its own process group, ensuring that teardown
# also terminates the inotifywait it spawns. Arguments are a command prefix
# such as `env -u`.
start_daemon() {
    # shellcheck disable=SC2016
    "$@" setsid bash -c 'source "$1"; CACHE_DIR=$2; CACHE_FILE=$2/display-info; DESKTOP_WAIT_SECONDS=${TEST_DESKTOP_WAIT:-2}; main' \
        _ "$SCRIPT" "$CACHE" > "$DAEMON_LOG" 2>&1 3>&- &
    DAEMON_PID=$!
}

daemon_exited() {
    local state
    state=$(ps -o stat= -p "$DAEMON_PID" 2>/dev/null) || true
    [[ -z $state || $state == Z* ]]
}

wait_until() {
    local _
    for _ in {1..50}; do
        "$@" && return 0
        sleep 0.1
    done
    return 1
}

applied() {
    grep -qx "set org.gnome.desktop.interface text-scaling-factor $1" "$GSETTINGS_LOG" 2>/dev/null
}

# Inserts a placeholder ahead of inotifywait that pauses for the given
# number of seconds before launching the actual process, mirroring how watch
# initialization can be delayed on a heavily loaded machine. A daemon
# reading display-info before its watch is established misses every
# replacement during that time.
slow_inotifywait() {
    local real
    real=$(type -P inotifywait)
    printf '#!/bin/sh\nsleep %s\nexec "%s" "$@"\n' "$1" "$real" > "$STUBS/inotifywait"
    chmod +x "$STUBS/inotifywait"
}

# Acts as a substitute for inotifywait when the maximum number of inotify
# watches allowed per user has been exhausted, and then fails, producing the
# same messages that the real one outputs in that case.
exhausted_inotify_watches() {
    cat > "$STUBS/inotifywait" <<'STUB'
#!/bin/sh
for dir; do :; done
echo "Setting up watches." >&2
echo "Failed to watch $dir; upper limit on inotify watches reached!" >&2
echo "Please increase the amount of inotify watches allowed per user via \`/proc/sys/fs/inotify/max_user_watches'." >&2
exit 1
STUB
    chmod +x "$STUBS/inotifywait"
}

# Acts as a substitute for inotifywait that sets up its watch and then
# terminates, conveying the message the genuine version outputs when reading
# from inotify results in end-of-file.
inotifywait_ending_after_setup() {
    cat > "$STUBS/inotifywait" <<'STUB'
#!/bin/sh
echo "Setting up watches." >&2
echo "Watches established." >&2
echo "Inotify reported end-of-file.  Possibly too many events occurred at once." >&2
exit 1
STUB
    chmod +x "$STUBS/inotifywait"
}

# Inserts a placeholder before inotifywait that announces the watch has been
# established using different wording than "Watches established.", in
# anticipation of a later release. It creates $WATCH_READY at that instant,
# enabling a test to determine from when onward an event is reported.
reworded_inotifywait() {
    local real
    real=$(type -P inotifywait)
    WATCH_READY="$BATS_TEST_TMPDIR/watch-ready"
    cat > "$STUBS/inotifywait" <<STUB
#!/bin/sh
"$real" "\$@" 2>&1 | while IFS= read -r line; do
    if [ "\$line" = "Watches established." ]; then
        echo "All watches are in place."
        : > "$WATCH_READY"
    else
        printf '%s\n' "\$line"
    fi
done
STUB
    chmod +x "$STUBS/inotifywait"
}

# Prints the value that the user unit assigns to the key $2 within its
# section [$1], one line per assignment, and produces nothing when the
# section leaves the key unset. As systemd does, it ignores whitespace at the
# start and end of a line and around the `=`.
unit_setting() {
    awk -v section="[$1]" -v key="$2" '
        { sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "") }
        /^\[/ { inside = ($0 == section); next }
        inside && (eq = index($0, "=")) {
            name = substr($0, 1, eq - 1); sub(/[[:space:]]+$/, "", name)
            value = substr($0, eq + 1); sub(/^[[:space:]]+/, "", value)
            if (name == key) print value
        }
    ' "$UNIT"
}

# Prints the time span $1 in seconds. It understands only a whole number of
# seconds, with or without the `s` unit, which is how the user unit expresses
# its time spans; any other format causes the test to fail rather than being
# misread.
seconds() {
    if [[ $1 =~ ^([0-9]+)s?$ ]]; then
        echo "${BASH_REMATCH[1]}"
    else
        echo "time span not understood: '$1'" >&2
        return 1
    fi
}

# Prints the exit statuses specified by the user unit in
# RestartPreventExitStatus=, separated by spaces: systemd does not restart the
# daemon after any of them, regardless of what Restart= specifies. Repeated
# assignments are merged, as systemd does. Only numeric statuses are recognized,
# which is how the unit lists them; a status name, a signal name, or an empty
# assignment, following which systemd forgets the previously assigned statuses,
# results in the test failing instead of being misread.
restart_prevented() {
    local value more statuses=()
    while IFS= read -r value; do
        if [[ ! $value =~ ^[0-9]+([[:space:]]+[0-9]+)*$ ]]; then
            echo "exit statuses not understood: '$value'" >&2
            return 1
        fi
        read -ra more <<< "$value"
        statuses+=("${more[@]}")
    done < <(unit_setting Service RestartPreventExitStatus)
    echo "${statuses[*]}"
}

@test "applies the text-scaling factor of the display with the most pixels" {
    publish $'DP-3 105.51 1920 1080\nDP-5 140.68 5120 2160\n'

    run session apply_scale

    [[ $status -eq 0 ]]
    applied 1.465
    [[ $output == *"<5>Applied GTK text-scaling factor 1.465"* ]]
}

# Releases of wayland-display-info up to 1.0.9 rewrite display-info with
# every hotplug event, including monitor standby cycles occurring every few
# seconds, and each rewrite set the factor anew and reported it as applied,
# even though it had not changed. Later releases replace the file only when
# its content changes, yet a pass frequently arrives at the factor already
# in effect: the first one after login, and another one following a change
# to a different output. gsettings returns 1.465 as 1.4650000000000001,
# meaning the two values never match when compared as text.
@test "an unchanged factor is neither set again nor reported as applied" {
    publish $'DP-5 140.68 5120 2160\n'
    session apply_scale
    publish $'DP-5 140.68 5120 2160\n'

    run session apply_scale

    [[ $status -eq 0 ]]
    [[ $output == *"<6>GTK text-scaling factor 1.465 already set"* ]]
    [[ $output != *"Applied"* ]]
    [[ $(grep -c '^set ' "$GSETTINGS_LOG") -eq 1 ]]
}

# The factor is computed to three decimal places, meaning the comparison
# must distinguish between two factors that differ solely in the final
# digit. 1.465 and 1.466 agree when rounded or truncated to two decimal
# places, and a comparison at that level of precision would keep the old
# factor and report it as already set.
@test "a factor that differs only in the third decimal place is set and reported as applied" {
    publish $'DP-5 140.68 5120 2160\n'
    session apply_scale
    publish $'DP-5 140.75 5120 2160\n'

    run session apply_scale

    [[ $status -eq 0 ]]
    applied 1.466
    [[ $output == *"<5>Applied GTK text-scaling factor 1.466"* ]]
}

# The package does not depend on gsettings-desktop-schemas, which provides the
# key, and without it gsettings get fails. With `set -e` enabled, an unguarded
# read would end the daemon at every event and trigger systemd to restart it.
# Without a current factor, there is no reference point for comparison, so
# setting the new one is still attempted. Lacking the schema, gsettings set
# fails too, so what this test can check is that the attempt is made and that
# the daemon keeps running.
@test "setting is still attempted when the current factor cannot be read, and the daemon keeps running" {
    publish $'DP-5 140.68 5120 2160\n'

    GSETTINGS_NO_SCHEMA=1 run session apply_scale

    [[ $status -eq 0 ]]
    applied 1.465
}

# gsettings set used to run with `2>/dev/null || true`, and the journal recorded
# "Applied" following every attempt, even those rejected by gsettings: without
# the schema, or for a factor outside the range of the key. A reader then saw a
# factor reported as applied that was never in effect, and found nothing
# explaining why.
@test "a factor gsettings refuses is reported as a warning with its message, and the daemon keeps running" {
    publish $'DP-5 140.68 5120 2160\n'

    GSETTINGS_NO_SCHEMA=1 run session apply_scale

    [[ $status -eq 0 ]]
    [[ $output == *"<4>Could not set GTK text-scaling factor 1.465: No such schema “org.gnome.desktop.interface” (line: DP-5 140.68 5120 2160)"* ]]
    [[ $output != *"Applied"* ]]
}

# gsettings set ends with status 0 even though the factor never arrives,
# whether using GSETTINGS_BACKEND=memory or dconf when it fails to commit the
# change. Its status by itself would indicate the factor as applied; only upon
# reading it back does one discover that the old factor remains in effect.
@test "a factor that does not arrive although gsettings set succeeds is reported as a warning" {
    publish $'DP-5 140.68 5120 2160\n'

    GSETTINGS_LOSES_SET=1 run session apply_scale

    [[ $status -eq 0 ]]
    [[ $output == *"<4>Could not set GTK text-scaling factor 1.465: gsettings set ended with status 0, but gsettings get returns 1.0 (line: DP-5 140.68 5120 2160)"* ]]
    [[ $output != *"Applied"* ]]
}

# Without a session bus, gsettings set ends with status 0, the factor fails to
# arrive, and the only indication of why is the warning GLib prints. GLib starts
# it with an empty line, as shown below. If passed along unchanged, the warning
# would take a journal entry of its own, lacking the priority of the daemon's
# message, and the daemon's entry would terminate with a colon.
@test "a warning gsettings prints across several lines stays in the entry of the daemon's warning" {
    publish $'DP-5 140.68 5120 2160\n'

    GSETTINGS_LOSES_SET=1 GSETTINGS_SET_SAYS=$'\n(process:4711): dconf-WARNING **: 18:17:33.766: failed to commit changes to dconf: Cannot autolaunch D-Bus without X11 $DISPLAY' \
        run session apply_scale

    [[ $status -eq 0 ]]
    [[ $output == "<4>Could not set GTK text-scaling factor 1.465: (process:4711): dconf-WARNING **: 18:17:33.766: failed to commit changes to dconf: Cannot autolaunch D-Bus without X11 \$DISPLAY; gsettings set ended with status 0, but gsettings get returns 1.0 (line: DP-5 140.68 5120 2160)" ]]
}

# The key's range extends up to 3.0, whereas a 13- or 14-inch panel with a width
# of 3840 pixels results in a factor ranging from approximately 3.28 to 3.63.
# gsettings refused such a value, yet the daemon still reported it as applied.
@test "a factor above the range of the key is capped to its maximum, and the message names the computed one" {
    publish $'eDP-1 337.93 3840 2400\n'

    run session apply_scale

    [[ $status -eq 0 ]]
    applied 3.0
    [[ $output == *"<5>Applied GTK text-scaling factor 3.0 (computed 3.520, capped to the key's range 0.5 to 3.0)"* ]]
}

# The key's range starts at 0.5, and a 65-inch television with a resolution
# of 1920 by 1080 pixels yields 0.353. bc prints the computed factor
# excluding its leading zero.
@test "a factor below the range of the key is capped to its minimum" {
    publish $'HDMI-A-1 33.89 1920 1080\n'

    run session apply_scale

    [[ $status -eq 0 ]]
    applied 0.5
    [[ $output == *"<5>Applied GTK text-scaling factor 0.5 (computed .353, capped to the key's range 0.5 to 3.0)"* ]]
}

# The range includes its bounds, and gsettings accepts a factor of exactly 3.000
# or .500. The daemon detects a capped factor through a change in its text,
# meaning a factor positioned at a bound must come back as computed: substituted
# with the bound as gsettings prints it, 3.0 or 0.5, it would be reported as
# capped even though the capping had no effect.
@test "a factor exactly on a bound of the range is not reported as capped" {
    publish $'eDP-1 288.00 3840 2160\n'

    run session apply_scale

    [[ $output == "<5>Applied GTK text-scaling factor 3.000 (line: eDP-1 288.00 3840 2160)" ]]

    publish $'HDMI-A-1 48.00 1920 1080\n'

    run session apply_scale

    [[ $output == "<5>Applied GTK text-scaling factor .500 (line: HDMI-A-1 48.00 1920 1080)" ]]
}

# The capped factor is what gsettings holds afterwards. Compared to the
# factor as computed, it would differ at each pass on a panel such as the one
# below, and the factor would be set anew and reported as applied each time.
@test "a capped factor already in effect is neither set again nor reported as applied" {
    publish $'eDP-1 337.93 3840 2400\n'
    session apply_scale
    publish $'eDP-1 337.93 3840 2400\n'

    run session apply_scale

    [[ $status -eq 0 ]]
    [[ $output == *"<6>GTK text-scaling factor 3.0 (computed 3.520, capped to the key's range 0.5 to 3.0) already set"* ]]
    [[ $output != *"Applied"* ]]
    [[ $(grep -c '^set ' "$GSETTINGS_LOG") -eq 1 ]]
}

# A factor that has been capped can fail to arrive just like any other, for
# instance when dconf is unable to commit it without a session bus. The
# warning then names both the computed factor and the range, as the other two
# messages do. Without those details, it would name 3.0 for a panel that
# yields 3.520, and a reader of the journal would be unable to determine the
# origin of the 3.0.
@test "the warning about a capped factor that cannot be set names the computed one" {
    publish $'eDP-1 337.93 3840 2400\n'

    GSETTINGS_LOSES_SET=1 run session apply_scale

    [[ $status -eq 0 ]]
    [[ $output == *"<4>Could not set GTK text-scaling factor 3.0 (computed 3.520, capped to the key's range 0.5 to 3.0): gsettings set ended with status 0, but gsettings get returns 1.0 (line: eDP-1 337.93 3840 2400)"* ]]
}

# The range is retrieved via gsettings range instead of being written into the
# daemon, ensuring the daemon adheres to whichever schema is currently
# installed. The stub reports 0.5 to 3.0, the range defined in
# gsettings-desktop-schemas, unless GSETTINGS_MIN and GSETTINGS_MAX specify
# alternative bounds, so bounds written into the daemon would pass every other
# test. Both bounds differ from 0.5 and 3.0 here, and the message names both.
@test "a factor is capped to the range gsettings reports for the key" {
    publish $'eDP-1 337.93 3840 2400\n'

    GSETTINGS_MIN=1.0 GSETTINGS_MAX=2.0 run session apply_scale

    [[ $status -eq 0 ]]
    applied 2.0
    [[ $output == *"<5>Applied GTK text-scaling factor 2.0 (computed 3.520, capped to the key's range 1.0 to 2.0)"* ]]
}

# The range is read from the schema, so without the schema there is no range to
# cap to. The factor is then tried as computed, and the attempt fails with the
# warning from gsettings, rather than being capped to bounds the daemon would
# have to assume.
@test "a factor is not capped when the range of the key cannot be read" {
    publish $'eDP-1 337.93 3840 2400\n'

    GSETTINGS_NO_SCHEMA=1 run session apply_scale

    [[ $status -eq 0 ]]
    applied 3.520
    [[ $output == *"<4>Could not set GTK text-scaling factor 3.520: No such schema “org.gnome.desktop.interface”"* ]]
}

# wayland-display-info writes an empty display-info when no output is enabled,
# e.g. after `niri msg output <name> off` for every output. apply_scale used to
# return 1 there, `set -e` ended the daemon, and systemd restarted it every
# three seconds as long as the outputs stayed off.
@test "an empty display-info succeeds without touching the scaling" {
    publish ''

    run session apply_scale

    [[ $status -eq 0 ]]
    [[ ! -e $GSETTINGS_LOG ]]
}

@test "the daemon keeps running across an empty display-info" {
    publish $'DP-5 140.68 5120 2160\n'
    start_daemon
    wait_until applied 1.465

    publish ''
    wait_until grep -q 'no enabled output' "$DAEMON_LOG"

    # Only a daemon that survived the empty file can apply the next one.
    publish $'DP-3 105.51 1920 1080\n'
    wait_until applied 1.099
}

# The daemon read display-info and started inotifywait only afterwards,
# meaning a replacement during that interval went unnoticed.
# wayland-display-info up to 1.0.9 rewrote the file at the next hotplug event
# regardless; starting from 1.0.10, it replaces the file solely when the
# content changes, and the old factor then stayed until the next real change.
# An inotifywait requiring a second to establish its watch, which can
# occur on a heavily loaded machine, widens that window sufficiently for a
# replacement right after the first pass to always fall within it.
@test "a replacement right after the first pass is applied, however slowly the watch starts" {
    slow_inotifywait 1
    publish $'DP-5 140.68 5120 2160\n'
    start_daemon
    wait_until applied 1.465

    publish $'DP-3 105.51 1920 1080\n'

    wait_until applied 1.099
}

# Waiting for the watch hinges on the precise phrasing of "Watches
# established.", which the inotifywait manual displays in its examples but does
# not promise. A later release that words it differently would hold the daemon
# back before its first pass, and every event line, including the file name,
# would be forwarded to the journal. The first event demonstrates equally well
# that the watch has been established.
@test "the first event ends the wait for a watch announced in other words" {
    reworded_inotifywait
    publish $'DP-5 140.68 5120 2160\n'
    start_daemon
    wait_until test -e "$WATCH_READY"

    # Any new file in the cache directory makes the first event. Unlike a
    # replacement of display-info, which starts a second pass, it is followed
    # solely by the first pass.
    touch "$CACHE/unrelated"

    wait_until applied 1.465
    [[ $(< "$DAEMON_LOG") != *"$CACHE/ "* ]]
}

# inotifywait runs without the -q flag, as only then does it report that its
# watch has been established, and its stderr is merged into the event stream.
# What it conveys there regarding a watch it fails to set up must still make it
# to the journal: all programs of a user that watch files share the inotify
# watches allowed per user, and once they are exhausted, this complaint is the
# sole indication of why the scaling no longer follows the displays.
@test "inotifywait's complaint about a watch it cannot set up reaches the journal" {
    exhausted_inotify_watches
    publish $'DP-5 140.68 5120 2160\n'

    run session main

    [[ $output == *"Failed to watch $CACHE; upper limit on inotify watches reached!"* ]]
}

# inotifywait used to run with the -q flag, which kept its routine messages
# from the journal. Without -q, it announces on each start that it is setting
# up its watch and that the watch has been established; unlike a complaint
# regarding a watch it cannot set up, neither message provides any useful
# information to a reader of the journal.
@test "a normal start writes nothing from inotifywait to the journal" {
    publish $'DP-5 140.68 5120 2160\n'
    start_daemon
    wait_until applied 1.465

    [[ $(< "$DAEMON_LOG") != *"Setting up watches."* ]]
    [[ $(< "$DAEMON_LOG") != *"Watches established."* ]]
}

# A daemon whose attempt to set up a watch failed read display-info once and
# ended with exit status 0, and systemd did not list it as having failed.
# Apart from inotifywait's complaint, the journal did not say that the
# scaling would no longer follow the displays.
@test "a watch that cannot be set up is reported as an error and fails the daemon" {
    exhausted_inotify_watches
    publish $'DP-5 140.68 5120 2160\n'

    run session main

    [[ $status -ne 0 ]]
    [[ $output == *"<3>inotifywait has ended – display-info is no longer watched"* ]]
}

# A daemon whose watch could not be set up concluded with status 1, just as one
# whose watch has ended does, so Restart=on-failure restarted it, and every
# start encountering the same root cause, such as the inotify watches allowed
# per user being exhausted, failed once more and wrote the identical error to
# the journal. The start limit ends such a run only when every start fails
# within nine seconds, and a start may initially wait DESKTOP_WAIT_SECONDS for a
# desktop. With a status of its own, which the unit lists in
# RestartPreventExitStatus=, systemd does not restart the daemon for this cause
# at all, regardless of how long the start took.
@test "a watch that cannot be set up fails the daemon with a status the unit does not restart" {
    exhausted_inotify_watches
    publish $'DP-5 140.68 5120 2160\n'

    run session main

    local prevented
    prevented=$(restart_prevented)
    [[ " $prevented " == *" $status "* ]]
}

# Since its stderr is merged into the event stream, the event loop ignores what
# inotifywait writes once its watch is established: solely a fatal error, such
# as "Inotify reported end-of-file.  Possibly too many events occurred at
# once.", followed by termination. The daemon then ended with status 0, which
# Restart=on-failure does not catch, and the journal no longer said why the
# scaling stopped following the displays.
@test "an inotifywait that ends is reported as an error and fails the daemon" {
    inotifywait_ending_after_setup
    publish $'DP-5 140.68 5120 2160\n'

    run session main

    [[ $status -eq 1 ]]
    [[ $output == *"<3>inotifywait has ended – display-info is no longer watched"* ]]
}

# A watch that has ended was previously established, and a new start may set it
# up again, for instance after inotify reported end-of-file, potentially due to
# an excessive number of events occurring simultaneously. Its status must
# therefore be distinct from that of a watch that could not be set up and must
# remain outside RestartPreventExitStatus=, ensuring that Restart=on-failure
# triggers the daemon's restart following its termination.
@test "an inotifywait that ends fails the daemon with a status the unit restarts" {
    inotifywait_ending_after_setup
    publish $'DP-5 140.68 5120 2160\n'

    run session main

    local prevented
    prevented=$(restart_prevented)
    [[ $status -ne 0 ]]
    [[ " $prevented " != *" $status "* ]]
    [[ $(unit_setting Service Restart) == on-failure ]]
}

# A daemon that fails on every start, for example because its watch ends
# immediately after being set up, was repeatedly restarted every three seconds
# indefinitely, generating an error in the journal each time. systemd refuses a
# start only when the number of starts within StartLimitIntervalSec exceeds
# StartLimitBurst, and the unit left that interval at systemd's default of ten
# seconds. With RestartSec=3s, the sixth start occurs no earlier than fifteen
# seconds after the first, so a new interval had always begun before the limit
# could be reached. For a part of the limit where the unit does not set its own
# values, the test assumes systemd's defaults of ten seconds and five starts.
# It also computes as though a failing start took no time. The limit is
# reached only as long as a start fails within nine seconds, since five starts,
# each followed by the three seconds of RestartSec, must fit within the sixty
# seconds of StartLimitIntervalSec.
@test "a daemon that fails immediately at every start reaches the start limit" {
    local burst interval restart
    burst=$(unit_setting Unit StartLimitBurst)
    interval=$(unit_setting Unit StartLimitIntervalSec)
    interval=$(seconds "${interval:-10}")
    restart=$(seconds "$(unit_setting Service RestartSec)")

    (( ${burst:-5} * restart < interval ))
}

# systemd reads both settings of the start limit in [Unit]. In [Service], where
# StartLimitBurst previously resided, it recognizes that key solely as a legacy
# alias, and it ignores StartLimitIntervalSec there while issuing a warning,
# meaning that an interval configured alongside the burst would have produced
# no effect. Upon reaching the limit, the daemon stays failed. As long as the
# user manager continues to run, it also refuses the start initiated by a login
# within the minute following the first failed start (start-limit-hit), and
# only a later login, or `systemctl --user reset-failed` followed by a new
# start, brings the daemon back.
@test "the start limit allows five starts per minute and is set in [Unit]" {
    [[ $(unit_setting Unit StartLimitIntervalSec) == 60 ]]
    [[ $(unit_setting Unit StartLimitBurst) == 5 ]]
    [[ -z $(unit_setting Service StartLimitIntervalSec) ]]
    [[ -z $(unit_setting Service StartLimitBurst) ]]
}

# unit_setting used to read only `Key=value` from the start of a line, whereas
# systemd additionally disregards whitespace around the `=`. A
# `StartLimitBurst = 100` added to [Service] thus passed the check that the key
# is absent there, even though systemd would apply it and the start limit could
# never be reached. The shipped unit does not use this spelling, so a sample
# unit stands in.
@test "unit_setting ignores whitespace around the equals sign" {
    UNIT="$BATS_TEST_TMPDIR/sample.service"
    printf '[Unit]\nStartLimitBurst=5\n\n[Service]\nStartLimitBurst = 100\n' > "$UNIT"

    [[ $(unit_setting Service StartLimitBurst) == 100 ]]
}

# systemd reads an indented section header and an indented assignment in the
# same manner as lines beginning in the first column, so an indented
# StartLimitBurst=100 under [Service] escaped the same check.
@test "unit_setting ignores indentation" {
    UNIT="$BATS_TEST_TMPDIR/sample.service"
    printf '[Unit]\nStartLimitBurst=5\n\n  [Service]\n\tStartLimitBurst=100\n' > "$UNIT"

    [[ $(unit_setting Service StartLimitBurst) == 100 ]]
}

@test "a DPI of inf keeps the scaling and warns" {
    publish $'HDMI-A-1 inf 3840 2160\n'

    run session apply_scale

    [[ $status -eq 0 ]]
    [[ $output == *"<4>display-info has no usable DPI value"* ]]
    [[ ! -e $GSETTINGS_LOG ]]
}

@test "a DPI of zero keeps the scaling and warns" {
    publish $'HDMI-A-1 0.00 3840 2160\n'

    run session apply_scale

    [[ $status -eq 0 ]]
    [[ $output == *"<4>display-info has no usable DPI value"* ]]
    [[ ! -e $GSETTINGS_LOG ]]
}

# The user service might start before the compositor has imported
# XDG_CURRENT_DESKTOP into the systemd user environment. Reading the variable
# with an empty default then let the daemon run and set gsettings under
# COSMIC.
@test "waits for XDG_CURRENT_DESKTOP to be imported and then honours COSMIC" {
    publish $'DP-5 140.68 5120 2160\n'
    start_daemon env -u XDG_CURRENT_DESKTOP TEST_DESKTOP_WAIT=10
    wait_until test -s "$SYSTEMCTL_LOG"

    echo XDG_CURRENT_DESKTOP=COSMIC > "$USER_ENVIRONMENT"

    wait_until daemon_exited
    [[ ! -e $GSETTINGS_LOG ]]
}

@test "applies the scaling when XDG_CURRENT_DESKTOP is not imported in time" {
    publish $'DP-5 140.68 5120 2160\n'

    start_daemon env -u XDG_CURRENT_DESKTOP TEST_DESKTOP_WAIT=1

    wait_until applied 1.465
}

# current_desktop counted its attempts using `_`, which refers to bash's `$_`
# and gets overwritten by every command: `sleep 1` left 1 in it, and the
# subsequent increment turned that into 2, causing a wait exceeding two seconds
# to never conclude. When neither logind nor the user environment reported a
# desktop, the daemon then waited forever instead of proceeding with an empty
# name after DESKTOP_WAIT_SECONDS. The test "applies the scaling when
# XDG_CURRENT_DESKTOP is not imported in time" waits for one second, and at
# that point the loop ended regardless. Each attempt asks the user environment
# once and then sleeps for a second, so the number of attempts equals the
# number of seconds waited.
@test "the wait for a desktop ends after DESKTOP_WAIT_SECONDS, also for more than two seconds" {
    unset XDG_CURRENT_DESKTOP

    TEST_DESKTOP_WAIT=3 run session current_desktop

    [[ $status -eq 0 ]]
    [[ -z $output ]]
    [[ $(grep -c 'show-environment' "$SYSTEMCTL_LOG") -eq 3 ]]
}

# systemd exports USER to user services, but under `set -u` the script must
# not depend on it: without the default it stopped with "USER: unbound
# variable".
@test "starts when USER is not set" {
    publish $'DP-5 140.68 5120 2160\n'

    start_daemon env -u USER

    wait_until applied 1.465
}

@test "exits without touching the scaling under COSMIC" {
    publish $'DP-5 140.68 5120 2160\n'

    XDG_CURRENT_DESKTOP=COSMIC run session main

    [[ $status -eq 0 ]]
    [[ $output == *"scales by itself"* ]]
    [[ ! -e $GSETTINGS_LOG ]]
}

# One systemd user manager serves every session of a user. A COSMIC session
# started from a tty leaves XDG_CURRENT_DESKTOP=COSMIC within it, and the daemon
# of the session currently visible then stopped with exit 0 -- silently, and
# beyond the reach of Restart=on-failure. This occurred on a Ditana workstation
# on 2026-09-16 and left the scaling of the running niri session unattended for
# a day and a half.
@test "the display session decides, not the shared user environment" {
    publish $'DP-5 140.68 5120 2160\n'

    LOGINCTL_DISPLAY=15 LOGINCTL_DESKTOP=niri XDG_CURRENT_DESKTOP=COSMIC start_daemon

    wait_until applied 1.465
}

# logind reports the desktop as the session file spelled it, and
# XDG_CURRENT_DESKTOP may carry several names at once, so neither of the two
# can be compared for equality.
@test "a lower-case COSMIC from logind is honoured" {
    publish $'DP-5 140.68 5120 2160\n'

    LOGINCTL_DISPLAY=15 LOGINCTL_DESKTOP=cosmic XDG_CURRENT_DESKTOP=niri run session main

    [[ $status -eq 0 ]]
    [[ $output == *"scales by itself"* ]]
    [[ ! -e $GSETTINGS_LOG ]]
}

@test "COSMIC among several desktop names is honoured" {
    publish $'DP-5 140.68 5120 2160\n'

    XDG_CURRENT_DESKTOP=COSMIC:GNOME run session main

    [[ $status -eq 0 ]]
    [[ ! -e $GSETTINGS_LOG ]]
}

# A machine lacking logind, and one whose display session is not known yet, has
# to keep working the way it did before.
@test "without logind the user environment still decides" {
    publish $'DP-5 140.68 5120 2160\n'

    XDG_CURRENT_DESKTOP=niri start_daemon

    wait_until applied 1.465
}
