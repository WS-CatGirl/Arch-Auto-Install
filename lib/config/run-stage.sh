#!/usr/bin/env bash
#
# lib/config/run-stage.sh - resumable stage runner for stage 2 (stages 11-16).
#
# Stage 2 runs inside the installed system, started by the /root/.bash_profile
# hook that stage 8 installed.  Up to now it called every stage function in one
# go and only then wrote state/stage2.done.  That breaks as soon as a stage has
# to reboot the machine (stage 13 installs the GPU driver and reboots):
#
#   * the reboot happens inside the stage function, so the function never
#     returns and state/stage2.done is never written;
#   * after the reboot the hook sees no stage2.done and starts stage 2 again
#     from the first function, which reboots again - an endless loop.
#
# The fix is a marker per stage: state/<NN>-<short>.done.  A stage that finds
# its own marker skips itself, so the machine can reboot as often as it needs
# to and still make progress.  state/stage2.done keeps its old meaning ("every
# stage finished") and is still written by lib/config/main.sh only.
#
# Two public entry points:
#
#   run_stage <number> <short-name> <function>
#       Call <function> unless state/<NN>-<short>.done already exists, then
#       write the marker.  Returns 0 when the stage ran (or was skipped),
#       returns the function's own non-zero status when the function failed,
#       returns 1 when the marker could not be written.
#
#   stage_mark_done <number> <short-name>
#       Write the marker by hand.  A stage that has to reboot MUST call this
#       BEFORE reboot/die, never after: marking first and rebooting second is
#       what stops the loop.
#
# Contract notes (Plan-Main.md appendix J):
#
#   J-1  values come back through global variables (_RS_MARK), never stdout.
#   J-2  these functions never print to stdout; all messages go to stderr.
#   J-3  log_info/log_ok/log_error from lib/common.sh already write to stderr.
#   J-4  do not call these from inside $(...): they report through the log and
#        through their return status, not through captured text.
#   J-5  every case arm has a *) fallback.
#
# IMPORTANT - run_stage never calls exit and never calls die.
#
#   die would exit the whole dispatcher and skip lib/config/main.sh's
#   _main_config_finish, which is the only writer of state/stage2.done.  The
#   caller decides what a failure means:
#
#       run_stage 11 hardware stage_11_hardware || die "Stage 11 failed."
#
#   Under set -o errexit an unguarded "run_stage ..." that returns non-zero
#   aborts the script as well, so callers should always add the explicit
#   "|| die" to get a readable message instead of a bare non-zero exit.
#
# This file must be sourced AFTER lib/common.sh (it uses log_info/log_ok) and
# AFTER AIT_STAGE2_STATE_DIR is set.  Sourcing it has no other side effect: it
# only defines functions.
#
# shellcheck shell=bash

# ---------------------------------------------------------------------------
# result variables - see appendix J-1
# ---------------------------------------------------------------------------
_RS_MARK=''   # marker path computed by _rs_mark_path

# ---------------------------------------------------------------------------
# private helpers
# ---------------------------------------------------------------------------
# _rs_error <message...>
# log an error through common.sh when it is loaded, otherwise print it here.
# Always stderr (J-3), so a caller capturing stdout sees nothing.
_rs_error() {
    if declare -F log_error >/dev/null 2>&1; then
        log_error "$@"
    else
        printf '[ERROR ] %s\n' "$*" >&2
    fi
}

# _rs_mark_path <number> <short-name>
# Compute the marker path into _RS_MARK.  Returns 2 (and logs why) when an
# argument is unusable; there is no silent fallback path.
_rs_mark_path() {
    local number="${1:-}"
    local short="${2:-}"
    local num=''

    _RS_MARK=''

    case "$number" in
        ''|*[!0-9]*)
            _rs_error "run-stage: bad stage number '${number}'; expected 1-2 digits."
            return 2
            ;;
    esac
    if [[ ${#number} -gt 2 ]]; then
        _rs_error "run-stage: bad stage number '${number}'; expected 1-2 digits."
        return 2
    fi

    case "$short" in
        ''|*[!a-z0-9-]*)
            _rs_error "run-stage: bad stage short name '${short}'; expected [a-z0-9-]."
            return 2
            ;;
    esac

    if [[ -z ${AIT_STAGE2_STATE_DIR:-} ]]; then
        _rs_error 'run-stage: AIT_STAGE2_STATE_DIR is empty; cannot place the .done marker.'
        return 2
    fi

    printf -v num '%02d' "$((10#$number))"
    _RS_MARK="${AIT_STAGE2_STATE_DIR}/${num}-${short}.done"
    return 0
}

# _rs_write_mark <marker> <function>
# Write the marker atomically: mktemp next to the target, fill it, mv -f over
# the target.  A crash leaves either no marker (stage runs again) or a complete
# one, never a torn file.  Returns non-zero when any step fails - the caller
# must not pretend the stage finished.
_rs_write_mark() {
    local mark="$1"
    local func="$2"
    local dir=''
    local tmp=''
    local stamp=''

    dir="$(dirname -- "$mark")"
    if ! mkdir -p -- "$dir" 2>/dev/null; then
        _rs_error "run-stage: cannot create the state directory ${dir}."
        return 1
    fi

    if ! tmp="$(mktemp "${mark}.XXXXXX" 2>/dev/null)"; then
        _rs_error "run-stage: cannot create a temporary file next to ${mark} (read-only state directory?)."
        return 1
    fi

    stamp="$(date -Iseconds 2>/dev/null || date '+%Y-%m-%d %H:%M:%S')"
    if ! printf 'stage-done\nwhen: %s\nfunction: %s\npid: %s\n' \
        "$stamp" "$func" "$$" >"$tmp"; then
        rm -f -- "$tmp" 2>/dev/null || true
        _rs_error "run-stage: cannot write ${tmp}."
        return 1
    fi

    if ! mv -f -- "$tmp" "$mark" 2>/dev/null; then
        rm -f -- "$tmp" 2>/dev/null || true
        _rs_error "run-stage: cannot move ${tmp} to ${mark}."
        return 1
    fi

    return 0
}

# ---------------------------------------------------------------------------
# public entry points
# ---------------------------------------------------------------------------
# run_stage <number> <short-name> <function>
run_stage() {
    local number="${1:-}"
    local short="${2:-}"
    local func="${3:-}"
    local mark=''
    local rc=0

    if (( $# != 3 )); then
        _rs_error "run-stage: usage: run_stage <number> <short-name> <function> (got $# argument(s))."
        return 2
    fi

    _rs_mark_path "$number" "$short" || return $?
    mark="$_RS_MARK"

    if [[ -e $mark ]]; then
        log_info "Stage ${number} (${func}) already done, skipping."
        return 0
    fi

    if ! declare -F "$func" >/dev/null 2>&1; then
        _rs_error "Stage ${number}: function '${func}' is not defined (missing module?); refusing to mark it done."
        return 1
    fi

    log_info "Stage ${number} (${func}) starting."

    # The "|| rc=$?" guard also keeps set -o errexit from killing the
    # dispatcher here: we want to log our own message and return the status.
    rc=0
    "$func" || rc=$?

    case "$rc" in
        0)
            ;;
        *)
            _rs_error "Stage ${number} (${func}) failed with status ${rc}; the marker was not written, so the next run retries it."
            return "$rc"
            ;;
    esac

    if ! _rs_write_mark "$mark" "$func"; then
        _rs_error "Stage ${number} (${func}) finished but ${mark} could not be written; treating the stage as failed."
        return 1
    fi

    log_ok "Stage ${number} (${func}) finished; ${mark} written."
    return 0
}

# stage_mark_done <number> <short-name>
# Same marker, written without running anything.  Call this before reboot/die.
stage_mark_done() {
    local number="${1:-}"
    local short="${2:-}"
    local mark=''

    if (( $# != 2 )); then
        _rs_error "run-stage: usage: stage_mark_done <number> <short-name> (got $# argument(s))."
        return 2
    fi

    _rs_mark_path "$number" "$short" || return $?
    mark="$_RS_MARK"

    if [[ -e $mark ]]; then
        log_info "Stage ${number} (${short}) is already marked done (${mark})."
        return 0
    fi

    if ! _rs_write_mark "$mark" 'stage_mark_done'; then
        _rs_error "Stage ${number} (${short}) could not be marked done."
        return 1
    fi

    log_ok "Stage ${number} (${short}) marked done before the reboot (${mark})."
    return 0
}
