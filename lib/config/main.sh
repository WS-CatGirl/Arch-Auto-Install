#!/usr/bin/env bash
#
# lib/config/main.sh - stage 2 dispatcher.
#
# Runs inside the installed system as
#   /var/lib/arch-auto-install/lib/config/main.sh
# and is started by the /root/.bash_profile hook that stage 8 installed on
# tty1 (Plan-Main.md stage 8, item 7):
#
#   [ -f /var/lib/arch-auto-install/state/stage2.done ] || bash .../lib/config/main.sh
#
# That hook already holds a kernel flock on state/.lock, so this file must not
# take the same lock again (flock is per open file description, a second
# non-blocking attempt from the same login would fail).  It also must never
# write a "stage2.running" style file: stage 13 reboots the machine and would
# leave it behind, which is exactly why stage 8 asserts on ".running".
#
# Stage 2 covers Plan-Main.md stages 11-16 plus the finish_stage2 cleanup.
# Adding a stage means one entry in AIT_CONFIG_STAGES plus one in
# AIT_CONFIG_FUNCS below (the two lists are cross-checked before anything runs).
#
# Every stage runs through run_stage (lib/config/run-stage.sh), which keeps a
# state/<NN>-<short>.done marker per stage.  That is what makes stage 2
# resumable across the reboot stage 13 performs: a stage whose marker exists is
# skipped on the next boot, while state/stage2.done is still written only when
# every stage returned 0.
#
# Coding contract (Plan-Main.md appendix J): every message goes to stderr via
# lib/common.sh, values come back through global variables, every case has a
# *) arm.  Runtime text is pure ASCII (appendix C: the TTY has no CJK fonts).

set -o errexit -o nounset -o pipefail

# ---------------------------------------------------------------------------
# locations
# ---------------------------------------------------------------------------
# AIT_STAGE2_ROOT can be overridden by the test harness (TestEnv) so the whole
# dispatcher can be exercised against a temporary tree.  Every other path is
# derived from it, never hard-coded.
AIT_STAGE2_ROOT="${AIT_STAGE2_ROOT:-/var/lib/arch-auto-install}"
AIT_STAGE2_STATE="${AIT_STAGE2_ROOT}/state"
# AIT_STAGE2_STATE_DIR is the name lib/config/run-stage.sh uses for the same
# directory.  It is an alias, not a second location: the per-stage markers must
# live next to stage2.done so one directory tells the whole story.
export AIT_STAGE2_STATE_DIR="${AIT_STAGE2_STATE}"
AIT_STAGE2_DONE="${AIT_STAGE2_STATE}/stage2.done"
AIT_STAGE2_LOG_DIR="${AIT_STAGE2_ROOT}/log"

# The state and log directories are created by _main_config below, not here:
# "arch-config verify" is a read-only health check and must not create a single
# directory or log file before it exits (Plan-Main.md "arch-config verify").

# ---------------------------------------------------------------------------
# shared helpers
# ---------------------------------------------------------------------------
# lib/common.sh is copied next to us by stage 9 (it lives in lib/, this file in
# lib/config/).  A missing helper library means the payload copy was incomplete;
# say so instead of dying on "log_info: command not found".
if [[ ! -r "${AIT_STAGE2_ROOT}/lib/common.sh" ]]; then
    printf '[ERROR ] %s\n' \
        "Missing ${AIT_STAGE2_ROOT}/lib/common.sh; the stage 9 payload copy was incomplete." >&2
    exit 1
fi
# shellcheck source=../../lib/common.sh
. "${AIT_STAGE2_ROOT}/lib/common.sh"

# ---------------------------------------------------------------------------
# resumable stage runner
# ---------------------------------------------------------------------------
# run_stage / stage_mark_done only define functions; see run-stage.sh for why a
# per-stage marker is needed at all.  It is sourced before the stage modules so
# a module may call stage_mark_done() before it reboots the machine.
if [[ ! -r "${AIT_STAGE2_ROOT}/lib/config/run-stage.sh" ]]; then
    die "Missing ${AIT_STAGE2_ROOT}/lib/config/run-stage.sh; the stage 9 payload copy was incomplete."
fi
# shellcheck source=run-stage.sh
. "${AIT_STAGE2_ROOT}/lib/config/run-stage.sh"

# ---------------------------------------------------------------------------
# stage modules
# ---------------------------------------------------------------------------
# Every lib/config/stage-*.sh is sourced; the call order comes from
# AIT_CONFIG_STAGES below, not from the glob, so file names stay free-form.
AIT_STAGE2_MODULE_DIR="${AIT_STAGE2_ROOT}/lib/config"
_shopt_saved=''
if shopt -q nullglob; then
    _shopt_saved='yes'
else
    shopt -s nullglob
fi
for _ait_stage2_module in "${AIT_STAGE2_MODULE_DIR}"/stage-*.sh; do
    if [[ ! -r $_ait_stage2_module ]]; then
        continue
    fi
    # shellcheck disable=SC1090
    . "$_ait_stage2_module"
done
if [[ -z $_shopt_saved ]]; then
    shopt -u nullglob
fi
unset _ait_stage2_module _shopt_saved

# finish-stage2.sh is not a stage module: it is the dispatcher's own last step
# (Plan-Main.md "finish_stage2"), so the stage-*.sh glob above does not pick it
# up.  It is optional on purpose - a payload without it still writes
# stage2.done, it just keeps the one-shot autologin hook.
if [[ -r "${AIT_STAGE2_ROOT}/lib/config/finish-stage2.sh" ]]; then
    # shellcheck source=finish-stage2.sh
    . "${AIT_STAGE2_ROOT}/lib/config/finish-stage2.sh"
fi

# verify.sh defines run_verify, the read-only health check behind
# "arch-config verify".  Optional like finish-stage2.sh: an older payload still
# runs stage 2, it just cannot answer the verify subcommand.
if [[ -r "${AIT_STAGE2_ROOT}/lib/config/verify.sh" ]]; then
    # shellcheck source=verify.sh
    . "${AIT_STAGE2_ROOT}/lib/config/verify.sh"
fi

# ---------------------------------------------------------------------------
# dispatcher
# ---------------------------------------------------------------------------
# Two lists, deliberately kept in sync:
#
#   AIT_CONFIG_STAGES - the call order, "<number>:<short-name>:<function>".
#                       The number names the marker, the short name is its
#                       readable part (13-gpu.done, 14-snapshot.done, ...).
#   AIT_CONFIG_FUNCS  - the flat list of function names.  Stage 9 greps this
#                       list (AIT_STAGE9_STAGE2_PAYLOAD check) to prove the
#                       dispatcher it copied knows every stage module, so it
#                       has to keep existing even though the loop below walks
#                       AIT_CONFIG_STAGES instead.
#
# _main_config_check_lists dies when the two drift apart, so a stage added to
# only one of them can never be skipped silently.
AIT_CONFIG_STAGES=(
    '11:hardware:stage_11_hardware'
    '12:network:stage_12_network'
    '13:gpu:stage_13_gpu'
    '14:snapshot:stage_14_snapshot'
    '15:github520:stage_15_github520'
    '16:desktop:stage_16_desktop'
)

AIT_CONFIG_FUNCS=(
    stage_11_hardware
    stage_12_network
    stage_13_gpu
    stage_14_snapshot
    stage_15_github520
    stage_16_desktop
)

# result variables for _main_config_stage_entry (appendix J-1)
_MAIN_STAGE_NUMBER=''
_MAIN_STAGE_SHORT=''
_MAIN_STAGE_FUNC=''

# _main_config_stage_entry <number>:<short-name>:<function>
# Split one AIT_CONFIG_STAGES entry into the three globals above.
_main_config_stage_entry() {
    local entry="$1"
    local rest=''

    _MAIN_STAGE_NUMBER=''
    _MAIN_STAGE_SHORT=''
    _MAIN_STAGE_FUNC=''

    case "$entry" in
        *:*:*)
            _MAIN_STAGE_NUMBER="${entry%%:*}"
            rest="${entry#*:}"
            _MAIN_STAGE_SHORT="${rest%%:*}"
            _MAIN_STAGE_FUNC="${rest#*:}"
            ;;
        *)
            die "Malformed AIT_CONFIG_STAGES entry '${entry}'; expected <number>:<short-name>:<function>."
            ;;
    esac
}

# _main_config_check_lists
# Refuse to start when AIT_CONFIG_STAGES and AIT_CONFIG_FUNCS disagree.
_main_config_check_lists() {
    local i=0
    local entry=''

    if (( ${#AIT_CONFIG_STAGES[@]} != ${#AIT_CONFIG_FUNCS[@]} )); then
        die "AIT_CONFIG_STAGES has ${#AIT_CONFIG_STAGES[@]} entries but AIT_CONFIG_FUNCS has ${#AIT_CONFIG_FUNCS[@]}; add the stage to both lists."
    fi

    for entry in "${AIT_CONFIG_STAGES[@]}"; do
        _main_config_stage_entry "$entry"
        if [[ $_MAIN_STAGE_FUNC != "${AIT_CONFIG_FUNCS[i]}" ]]; then
            die "AIT_CONFIG_STAGES entry '${entry}' does not match AIT_CONFIG_FUNCS[${i}] ('${AIT_CONFIG_FUNCS[i]}')."
        fi
        i=$(( i + 1 ))
    done
}

# _main_config_finish - remove the one-shot hook, then write state/stage2.done.
# Only called after every stage returned 0, so the hook in /root/.bash_profile
# never sees a half-finished stage 2.  Order matters (Plan-Main.md
# "finish_stage2"): clean up first, mark done second, banner last - a banner
# without the marker would announce a finish that can still be re-run.
_main_config_finish() {
    local tmp="${AIT_STAGE2_DONE}.tmp.$$"
    local stamp=''

    # finish_stage2 items 1-3 (optional: an older payload has no such file).
    if declare -F finish_stage2_cleanup >/dev/null 2>&1; then
        finish_stage2_cleanup
    fi

    stamp="$(date -Iseconds 2>/dev/null || date '+%Y-%m-%d %H:%M:%S')"
    printf '%s\n' "$stamp" >"$tmp" \
        || die "Cannot write ${tmp}."
    # mv is atomic inside one directory, so a crash leaves either the old state
    # (missing file = stage 2 runs again) or the new one, never a torn file.
    mv -f "$tmp" "$AIT_STAGE2_DONE" \
        || die "Cannot move ${tmp} to ${AIT_STAGE2_DONE}."

    log_ok "Stage 2 finished; ${AIT_STAGE2_DONE} written (${stamp})."
    log_info 'This file stops the tty1 hook from running stage 2 again.'
    log_info 'Delete it by hand to re-run stage 2.'

    # finish_stage2 item 4: the "all done" banner comes last.
    if declare -F finish_stage2_banner >/dev/null 2>&1; then
        finish_stage2_banner
    fi
}

_main_config() {
    local entry=''
    local total=${#AIT_CONFIG_STAGES[@]}
    local _verify_rc=0

    # "arch-config verify" is the read-only health check (Plan-Main.md section
    # "arch-config verify", checks 1-11).  It runs before the state/log setup on
    # purpose: it asks no question, writes no file and must stay silent when
    # stdout is redirected, so none of the install-only side effects below may
    # happen for it.  An older payload without verify.sh fails loudly instead
    # of pretending the check ran.
    if [[ ${1:-} == verify ]]; then
        if ! declare -F run_verify >/dev/null 2>&1; then
            log_error 'verify.sh is missing from the stage 2 payload; cannot run a health check.'
            exit 1
        fi
        run_verify "$@" || _verify_rc=$?
        exit "$_verify_rc"
    fi

    mkdir -p "$AIT_STAGE2_STATE" "$AIT_STAGE2_LOG_DIR"
    # Duplicate every log line into a file inside the new system.  lib/common.sh
    # keeps this copy file-only, so it never interferes with stdout capture (J-3).
    : "${AIT_LOG_FILE:=${AIT_STAGE2_LOG_DIR}/stage2.log}"
    export AIT_LOG_FILE

    if (( total == 0 )); then
        die 'AIT_CONFIG_STAGES is empty; stage 2 has nothing to do.'
    fi
    _main_config_check_lists

    if [[ -f $AIT_STAGE2_DONE ]]; then
        log_ok "Stage 2 already finished (${AIT_STAGE2_DONE} exists); nothing to do."
        return 0
    fi

    printf '\n' >&2
    log_info "Stage 2: initialise the installed system (${total} stage(s))"

    for entry in "${AIT_CONFIG_STAGES[@]}"; do
        _main_config_stage_entry "$entry"
        # run_stage returns the stage's own status; die here so the message names
        # the stage instead of ending in a bare non-zero exit.
        run_stage "$_MAIN_STAGE_NUMBER" "$_MAIN_STAGE_SHORT" "$_MAIN_STAGE_FUNC" \
            || die "Stage ${_MAIN_STAGE_NUMBER} (${_MAIN_STAGE_SHORT}) failed."
    done

    _main_config_finish
}

_main_config "$@"
