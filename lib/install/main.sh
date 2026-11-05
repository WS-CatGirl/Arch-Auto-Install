#!/usr/bin/env bash
#
# lib/install/main.sh - stage 1 dispatcher (runs inside the Arch Live ISO).
#
# Every stage lives in its own module lib/install/stage-NN-*.sh and defines
# exactly one function named after it (no arguments).  Adding a module needs
# no edit here: all stage-NN-*.sh files are sourced automatically.
#
# See Config/Main/Plan-Main.md stages 0-16 for the behaviour of each step.

AIT_STAGE_FUNCS=(
    stage_00_welcome
    stage_01_detect_os
    stage_02_network
    stage_03_mirror
    stage_04_disk
    stage_05_format
    stage_06_mount
    stage_07_mount
    stage_08_pacstrap
    stage_09_chroot
    stage_10_cleanup
)

_ait_source_stage_modules() {
    local f
    for f in "${AIT_LIB}"/install/stage-*.sh; do
        [[ -r $f ]] || continue
        # shellcheck disable=SC1090
        source "$f"
    done
}

main_install() {
    _ait_source_stage_modules

    local fn
    for fn in "${AIT_STAGE_FUNCS[@]}"; do
        if ! declare -F "$fn" >/dev/null 2>&1; then
            die "Stage function '${fn}' is not implemented yet."
        fi
        "$fn"
    done

    # Stage 10 is the last stage of the live-ISO half: it removes the chroot
    # entry payload, unmounts the target and asks for a reboot.  Stages 11-16
    # run from the *installed* system on the first tty1 login (see
    # lib/config/main.sh), never from here, so reaching this point is success.
    log_ok 'Stage 1 is finished. Stage 2 continues after the reboot.'
}
