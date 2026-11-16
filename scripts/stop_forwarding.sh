# shellcheck shell=bash
# Sourced by the long-running scripts (process_blocks.sh, install_app.sh) so that a
# SIGTERM/SIGINT stops them promptly. In a container these scripts run as PID 1,
# where bash has no default SIGTERM disposition, and a foreground psql would neither
# see the signal nor let a trap run until it exited on its own.
#
#   run_stoppable psql ...
#
# runs the command in the background and waits for it. On SIGTERM/SIGINT the command
# gets SIGINT (psql cancels its running statement, so its transaction rolls back, and
# with ON_ERROR_STOP=on exits), then SIGTERM if it is still running after
# STOP_GRACE_SECONDS; once it has exited the script exits 0, as the stop was requested.
# A script whose stopped run is incomplete (an install) sets STOP_FAILS=1 to exit
# 128 + the signal number instead (143 for SIGTERM, 130 for SIGINT). Otherwise
# run_stoppable returns the command's own exit status, so a failure still fails the
# script.

STOP_GRACE_SECONDS=${STOP_GRACE_SECONDS:-5}
STOP_FAILS=${STOP_FAILS:-0}
_stop_requested=0
_stop_status=0
_stoppable_pid=
_stop_watchdog_pid=

_request_stop() {  # exit status of a failing stop (128 + signal number)
    _stop_requested=1
    _stop_status=$1
    [ -n "$_stoppable_pid" ] || return 0
    echo "Stop requested; cancelling the running statement..." >&2
    kill -INT "$_stoppable_pid" 2>/dev/null || true
    # psql only reacts to SIGINT while a statement runs (not while it connects).
    # Detached from the script's output, so a leftover sleep does not hold open a
    # pipe the script's output goes through (process_blocks.sh's LOG_FILE tee).
    ( sleep "$STOP_GRACE_SECONDS"; kill -TERM "$_stoppable_pid" 2>/dev/null ) > /dev/null 2>&1 &
    _stop_watchdog_pid=$!
}

trap '_request_stop 143' TERM
trap '_request_stop 130' INT

_exit_stopped() {
    echo "Stopped on request." >&2
    if [ "$STOP_FAILS" -eq 1 ]; then exit "$_stop_status"; fi
    exit 0
}

run_stoppable() {
    [ "$_stop_requested" -eq 0 ] || _exit_stopped
    "$@" &
    _stoppable_pid=$!
    local rc=0
    # A trapped signal interrupts `wait` (status >128) while the command still runs:
    # wait again until it has exited, so it is never left behind as an orphan.
    wait "$_stoppable_pid" || rc=$?
    while [ "$_stop_requested" -eq 1 ] && kill -0 "$_stoppable_pid" 2>/dev/null; do
        wait "$_stoppable_pid" || true
    done
    _stoppable_pid=
    if [ "$_stop_requested" -eq 1 ]; then
        [ -z "$_stop_watchdog_pid" ] || kill "$_stop_watchdog_pid" 2>/dev/null || true
        _exit_stopped
    fi
    return "$rc"
}
