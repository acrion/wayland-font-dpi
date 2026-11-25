#!/usr/bin/env bats
# Tests for wayland-font-dpi-session. Run from the root of the repository:
# bats tests

SCRIPT="$BATS_TEST_DIRNAME/../wayland-font-dpi-session"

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
    # when the schema is not installed.
    echo 1.0 > "$GSETTINGS_FACTOR"
    export GSETTINGS_LOG GSETTINGS_FACTOR
    cat > "$STUBS/gsettings" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$GSETTINGS_LOG"
if [ -n "${GSETTINGS_NO_SCHEMA:-}" ]; then
    echo "No such schema “$2”" >&2
    exit 1
fi
case "$1" in
    get) awk '{ s = sprintf("%.17g", $1); if (s !~ /\./) s = s ".0"; print s }' "$GSETTINGS_FACTOR" ;;
    set) printf '%s\n' "$4" > "$GSETTINGS_FACTOR" ;;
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

reprocessed() {
    local n
    n=$(grep -c 'display-info changed' "$DAEMON_LOG" 2>/dev/null) || true
    echo "${n:-0}"
}

# The daemon only notices changes once its inotifywait has begun
# monitoring, which happens shortly after its first pass. Publish again
# until it reacts.
publish_until_reprocessed() {
    local before _
    before=$(reprocessed)
    for _ in {1..20}; do
        publish "$1"
        for _ in {1..5}; do
            (( $(reprocessed) > before )) && return 0
            sleep 0.1
        done
    done
    return 1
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

    publish_until_reprocessed ''
    wait_until grep -q 'no enabled output' "$DAEMON_LOG"

    # Only a daemon that survived the empty file can apply the next one.
    publish_until_reprocessed $'DP-3 105.51 1920 1080\n'
    wait_until applied 1.099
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
