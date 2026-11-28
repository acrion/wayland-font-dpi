#!/usr/bin/env bats
# Tests for wayland-font-dpi, the root service that writes /etc/environment.
# Run from the root of the repository: bats tests

SCRIPT="$BATS_TEST_DIRNAME/../wayland-font-dpi"

setup() {
    CACHE="$BATS_TEST_TMPDIR/cache"
    STUBS="$BATS_TEST_TMPDIR/stubs"
    CONFIG="$BATS_TEST_TMPDIR/environment"
    SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
    SERVICE_LOG="$BATS_TEST_TMPDIR/service.log"
    SERVICE_PID=
    mkdir -p "$CACHE" "$STUBS"
    printf 'EDITOR=vim\n' > "$CONFIG"

    # Propagation into a running session proceeds via loginctl and sudo. The
    # stubs report a single session belonging to the invoking user and
    # record the sudo call without running it, so the tests never interact
    # with a real systemd user manager.
    printf '#!/bin/sh\necho "  1 %s %s seat0 tty2"\n' "$(id -u)" "$(id -un)" > "$STUBS/loginctl"
    printf '#!/bin/sh\necho "$*" >> "%s"\n' "$SUDO_LOG" > "$STUBS/sudo"
    chmod +x "$STUBS/loginctl" "$STUBS/sudo"
    PATH="$STUBS:$PATH"
}

teardown() {
    # Signal only processes in the service's process group whose command line
    # names this test's cache, so that a reused PID can never take unrelated
    # processes with it.
    if [[ -n $SERVICE_PID ]]; then
        pkill -g "$SERVICE_PID" -f "$CACHE" 2>/dev/null || true
    fi
}

# Replaces display-info just as wayland-display-info does: write a
# temporary file, then rename it over the cache file.
publish() {
    printf '%s' "$1" > "$CACHE/display-info.tmp"
    mv "$CACHE/display-info.tmp" "$CACHE/display-info"
}

# Runs a command with the service script sourced, redirecting its cache and
# environment file to the test directory.
root_service() {
    # shellcheck disable=SC2016
    timeout 10 bash -c 'source "$1"; CACHE_DIR=$2; CACHE_FILE=$2/display-info; CONFIG_FILE=$3; "${@:4}"' \
        _ "$SCRIPT" "$CACHE" "$CONFIG" "$@"
}

# Starts the service within its own process group, ensuring that teardown
# also terminates the inotifywait it spawns.
start_service() {
    # shellcheck disable=SC2016
    setsid bash -c 'source "$1"; CACHE_DIR=$2; CACHE_FILE=$2/display-info; CONFIG_FILE=$3; main' \
        _ "$SCRIPT" "$CACHE" "$CONFIG" > "$SERVICE_LOG" 2>&1 3>&- &
    SERVICE_PID=$!
}

wait_until() {
    local _
    for _ in {1..50}; do
        "$@" && return 0
        sleep 0.1
    done
    return 1
}

# Inserts a placeholder ahead of inotifywait that pauses for the given
# number of seconds before launching the actual process, mimicking the delay
# that can occur when establishing a watch on a heavily loaded machine. A
# service that reads display-info before the watch is established misses
# every replacement during that time.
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
# terminates, emitting the message the genuine version outputs when reading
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

# Inserts a placeholder before inotifywait that announces the established
# watch using different wording than "Watches established.", in anticipation
# of a later release. It creates $WATCH_READY at that instant, enabling a
# test to determine from when onward an event is reported.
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

@test "writes the scaling of the display with the most pixels and propagates it" {
    printf 'EDITOR=vim\nQT_FONT_DPI=120\n' > "$CONFIG"
    publish $'DP-3 105.51 1920 1080\nDP-5 140.68 5120 2160\n'

    run root_service process_display_info

    [[ $status -eq 0 ]]
    grep -qx 'QT_SCALE_FACTOR=1.465' "$CONFIG"
    grep -qx 'EDITOR=vim' "$CONFIG"
    run ! grep -q '^QT_FONT_DPI=' "$CONFIG"
    [[ -s $SUDO_LOG ]]
}

# wayland-display-info releases up to 1.0.9 rewrite display-info on every
# hotplug event, including standby cycles of monitors that repeat every few
# seconds, and the service rewrote /etc/environment and called sudo each
# time, even when no changes had occurred. Subsequent versions update the
# file only when the content changes, yet a pass often reaches the content
# already in place: the first one after boot or login, and another when a
# different output changes.
@test "leaves an unchanged environment file alone and does not propagate again" {
    publish $'DP-5 140.68 5120 2160\n'
    root_service process_display_info
    local before
    before=$(stat -c '%i %y' "$CONFIG")
    rm -f "$SUDO_LOG"
    publish $'DP-5 140.68 5120 2160\n'

    run root_service process_display_info

    [[ $status -eq 0 ]]
    [[ $output == *"already up to date"* ]]
    [[ $(stat -c '%i %y' "$CONFIG") == "$before" ]]
    [[ ! -e $SUDO_LOG ]]
}

@test "rewrites the environment file when the selected display changes" {
    publish $'DP-5 140.68 5120 2160\n'
    root_service process_display_info

    publish $'DP-3 105.51 1920 1080\n'
    run root_service process_display_info

    [[ $status -eq 0 ]]
    grep -qx 'QT_SCALE_FACTOR=1.099' "$CONFIG"
    [[ $(grep -c '^QT_SCALE_FACTOR=' "$CONFIG") -eq 1 ]]
}

# The service read display-info and started inotifywait only afterwards,
# allowing a replacement during that interval to go undetected.
# wayland-display-info up to 1.0.9 still rewrote the file at the next hotplug
# event; from 1.0.10 onward it replaces the file solely when its content
# changes, and /etc/environment thus retained the old scaling until the next
# actual modification. An inotifywait requiring a second to establish its
# watch, as may occur on a heavily loaded system, enlarges that window
# sufficiently for a replacement right after the first pass to always fall
# within it.
@test "a replacement right after the first pass is written, however slowly the watch starts" {
    slow_inotifywait 1
    publish $'DP-5 140.68 5120 2160\n'
    start_service
    wait_until grep -qx 'QT_SCALE_FACTOR=1.465' "$CONFIG"

    publish $'DP-3 105.51 1920 1080\n'

    wait_until grep -qx 'QT_SCALE_FACTOR=1.099' "$CONFIG"
}

# The service's wait for the watch hinges on the precise phrasing of "Watches
# established.", which the inotifywait manual demonstrates in its examples but
# does not promise. A later release that words it differently would hold the
# service before its first pass, and every event line, including the file
# name, would be forwarded to the journal. The first event shows just as well
# that the watch is in place.
@test "the first event ends the wait for a watch announced in other words" {
    reworded_inotifywait
    publish $'DP-5 140.68 5120 2160\n'
    start_service
    wait_until test -e "$WATCH_READY"

    # Any new file added to the cache directory makes the first event. In
    # contrast to a replacement of display-info, which starts a second pass,
    # this is followed only by the first pass, ensuring that the end of the
    # test cannot cut a second pass short and leave its copy of the
    # environment file behind.
    touch "$CACHE/unrelated"

    wait_until grep -qx 'QT_SCALE_FACTOR=1.465' "$CONFIG"
    [[ $(< "$SERVICE_LOG") != *"$CACHE/ "* ]]
}

# inotifywait runs without the -q flag, as only then does it report that its
# watch has been established, and its stderr is merged into the event stream.
# What it conveys there regarding a watch it fails to set up must still arrive
# at the journal: all programs belonging to a user that watch files share the
# inotify watches allowed per user, and once these are exhausted, this message
# becomes the sole indication of why /etc/environment no longer follows the
# displays.
@test "inotifywait's complaint about a watch it cannot set up reaches the journal" {
    exhausted_inotify_watches
    publish $'DP-5 140.68 5120 2160\n'

    run root_service main

    [[ $output == *"Failed to watch $CACHE; upper limit on inotify watches reached!"* ]]
}

# inotifywait used to run with the -q flag, which kept its routine
# notifications from the journal. Without -q, it announces on each startup
# that it is setting up its watch and that the watch has been established;
# unlike a complaint regarding a watch it cannot set up, neither line provides
# any useful information to a reader of the journal.
@test "a normal start writes nothing from inotifywait to the journal" {
    publish $'DP-5 140.68 5120 2160\n'
    start_service
    wait_until grep -qx 'QT_SCALE_FACTOR=1.465' "$CONFIG"

    [[ $(< "$SERVICE_LOG") != *"Setting up watches."* ]]
    [[ $(< "$SERVICE_LOG") != *"Watches established."* ]]
}

# A service whose attempt to establish a watch failed read display-info once
# and concluded with exit code 0. Beyond inotifywait's complaint, the
# journal provided no indication that /etc/environment would no longer
# follow the displays, and systemd did not list the service as having
# failed.
@test "a watch that cannot be set up is reported as an error and fails the service" {
    exhausted_inotify_watches
    publish $'DP-5 140.68 5120 2160\n'

    run root_service main

    [[ $status -eq 1 ]]
    [[ $output == *"<3>inotifywait has ended – display-info is no longer watched"* ]]
}

# Since its stderr is merged into the event stream, the event loop ignores what
# inotifywait writes once its watch is established: only a fatal error, such as
# "Inotify reported end-of-file.  Possibly too many events occurred at once.",
# followed by termination. The service then ended with status 0, and the
# journal no longer said why /etc/environment stopped following the displays.
@test "an inotifywait that ends is reported as an error and fails the service" {
    inotifywait_ending_after_setup
    publish $'DP-5 140.68 5120 2160\n'

    run root_service main

    [[ $status -eq 1 ]]
    [[ $output == *"<3>inotifywait has ended – display-info is no longer watched"* ]]
}

# wayland-display-info writes an empty display-info when no output is enabled.
# The service said it was awaiting the file's appearance, despite the file
# already being present.
@test "an empty display-info leaves the environment file alone and reports no enabled output" {
    publish ''

    run root_service process_display_info

    [[ $status -eq 0 ]]
    [[ $output == *"<6>display-info lists no enabled output – keeping $CONFIG"* ]]
    [[ $output != *"Waiting for display-info"* ]]
    [[ $(cat "$CONFIG") == 'EDITOR=vim' ]]
    [[ ! -e $SUDO_LOG ]]
}

# Only a display-info that has not yet come into existence is awaited. The file
# remains missing until wayland-display-info writes it for the first time, for
# example during the initial boot following installation.
@test "a missing display-info is waited for" {
    run root_service process_display_info

    [[ $status -eq 0 ]]
    [[ $output == *"<6>Waiting for display-info to appear"* ]]
    [[ $(cat "$CONFIG") == 'EDITOR=vim' ]]
    [[ ! -e $SUDO_LOG ]]
}

# An output with a physical height of 0 mm made wayland-display-info up to
# 1.0.8 write a DPI of "inf". process_display_info returned 1 on it, so the
# service ended, and because its unit sets no Restart=, it remained stopped
# until the next boot. Until then, /etc/environment no longer followed the
# displays.
@test "a DPI of inf keeps the environment file and warns" {
    publish $'DP-5 140.68 5120 2160\n'
    root_service process_display_info
    local before
    before=$(cat "$CONFIG")
    rm -f "$SUDO_LOG"
    publish $'HDMI-A-1 inf 3840 2160\n'

    run root_service process_display_info

    [[ $status -eq 0 ]]
    [[ $output == *"<4>display-info has no usable DPI value"* ]]
    [[ $(cat "$CONFIG") == "$before" ]]
    [[ ! -e $SUDO_LOG ]]
}
