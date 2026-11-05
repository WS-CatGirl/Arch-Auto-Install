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
# Stage 2 covers Plan-Main.md stages 11-16.  Only 11 and 12 exist so far;
# stages 13-16 are added by appending to AIT_CONFIG_FUNCS below.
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
AIT_STAGE2_DONE="${AIT_STAGE2_STATE}/stage2.done"
AIT_STAGE2_LOG_DIR="${AIT_STAGE2_ROOT}/log"

mkdir -p "$AIT_STAGE2_STATE" "$AIT_STAGE2_LOG_DIR"

# Duplicate every log line into a file inside the new system.  lib/common.sh
# keeps this copy file-only, so it never interferes with stdout capture (J-3).
: "${AIT_LOG_FILE:=${AIT_STAGE2_LOG_DIR}/stage2.log}"
export AIT_LOG_FILE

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
# stage modules
# ---------------------------------------------------------------------------
# Every lib/config/stage-*.sh is sourced; the order comes from AIT_CONFIG_FUNCS
# below, not from the glob, so file names stay free-form.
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

# ---------------------------------------------------------------------------
# dispatcher
# ---------------------------------------------------------------------------
# Append stage_13_*, stage_14_*, ... here as they land.  A name that has no
# matching function is a hard error: silently skipping a stage would leave the
# new system half configured while stage2.done still claims success.
AIT_CONFIG_FUNCS=(
    stage_11_hardware
    stage_12_network
)

# _main_config_finish - write state/stage2.done atomically.
# Only called after every function above returned 0, so the hook in
# /root/.bash_profile never sees a half-finished stage 2.
_main_config_finish() {
    local tmp="${AIT_STAGE2_DONE}.tmp.$$"
    local stamp=''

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
}

_main_config() {
    local fn=''
    local total=${#AIT_CONFIG_FUNCS[@]}

    if (( total == 0 )); then
        die 'AIT_CONFIG_FUNCS is empty; stage 2 has nothing to do.'
    fi

    if [[ -f $AIT_STAGE2_DONE ]]; then
        log_ok "Stage 2 already finished (${AIT_STAGE2_DONE} exists); nothing to do."
        return 0
    fi

    printf '\n' >&2
    log_info "Stage 2: initialise the installed system (${total} stage(s))"

    for fn in "${AIT_CONFIG_FUNCS[@]}"; do
        if ! declare -F "$fn" >/dev/null 2>&1; then
            die "Stage 2 function '${fn}' is not implemented yet (missing module under ${AIT_STAGE2_MODULE_DIR})."
        fi
        "$fn"
    done

    _main_config_finish
}

_main_config "$@"
