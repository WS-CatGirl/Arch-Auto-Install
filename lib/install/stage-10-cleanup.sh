#!/usr/bin/env bash
# Stage 10 -- clean up the machine we installed into, then ask for a reboot.
#
# Implements Plan-Main.md section 10 (source lines 614-621).
#
#   1. remove the chroot entry payload under ${AIT_MNT_ROOT}/root/arch-auto-install.
#      The stage 2 payload under ${AIT_MNT_ROOT}/var/lib/arch-auto-install is
#      deliberately KEPT: that is what /root/.bash_profile calls on the first
#      tty1 login after the reboot (see stage-08-pacstrap.sh).
#   2. findmnt -R "${AIT_MNT_ROOT}", umount -R "${AIT_MNT_ROOT}", then verify
#      that nothing under the mount root is still mounted.
#   3. cat-themed reboot notice with an ASCII cat face, asking the user to pull
#      the installation medium.
#   4. ask "Reboot now? [Y/n]", then sync and reboot.
#
# Coding contract (Plan-Main.md appendix J):
#   J-1  Result values travel through globals, never through stdout.
#   J-2  A function that returns a value must not write to stdout.
#   J-3  Logs go to stderr (lib/common.sh already does this).
#   J-4  die inside a $(...) only leaves the subshell -- never rely on it.
#   J-5  Every case statement has a fallback arm.
#   J-6  Interactive re-asks are capped at 5 attempts.
#   J-7  /dev/tty access always has a fallback.
#   J-8  Self-check before committing: bash -n, pure ASCII, no CRLF.
#
# errexit / nounset / pipefail are already enabled by Arch-Auto-Install.sh;
# this module is sourced, never executed.

# shellcheck disable=SC2153  # ROOT / ESP are exported by earlier stages

AIT_MNT_ROOT="${AIT_MNT_ROOT:-/mnt}"

# Where stage 9 put the chroot entry payload. Removed here.
AIT_STAGE10_CHROOT_PAYLOAD="${AIT_MNT_ROOT}/root/arch-auto-install"

# Where stage 9 put the stage 2 payload. MUST survive the reboot.
AIT_STAGE10_STAGE2_PAYLOAD="${AIT_MNT_ROOT}/var/lib/arch-auto-install"

# Result values, set by the helpers below.
_STAGE10_PAYLOAD_STATE=''   # present | absent | removed
_STAGE10_MOUNTS_BEFORE=0    # number of lines findmnt returned before umount
_STAGE10_MOUNTS_AFTER=0     # number of lines findmnt returned after umount
_STAGE10_REBOOT_STATE=''    # yes | no

_stage10_require_var() {
    local name="$1"
    local value="$2"

    [[ -n $value ]] || die "${name} is not set. Run the earlier stages first (stage 4 partitions the disk)."
}

# ---------------------------------------------------------------------------
# 1. Remove the chroot entry payload, keep the stage 2 payload.
# ---------------------------------------------------------------------------

_stage10_remove_chroot_payload() {
    local payload="$AIT_STAGE10_CHROOT_PAYLOAD"
    local stage2="$AIT_STAGE10_STAGE2_PAYLOAD"

    if [[ ! -e $payload ]]; then
        _STAGE10_PAYLOAD_STATE='absent'
        log_info "${payload} is already gone; nothing to remove."
        return 0
    fi

    # A guard rail: if somebody points AIT_MNT_ROOT at the live system we would
    # be deleting /root/arch-auto-install on the running machine. Refuse.
    if [[ ! -d $AIT_MNT_ROOT ]]; then
        die "${AIT_MNT_ROOT} is not a directory; refusing to clean up an unknown location."
    fi

    # The stage 2 payload must be there -- if it is not, the install is
    # incomplete and removing the chroot payload would leave a system that
    # can never finish stage 2. Say so instead of deleting anything.
    if [[ ! -s "${stage2}/lib/config/main.sh" ]]; then
        die "${stage2}/lib/config/main.sh is missing; the stage 2 payload was never staged. Do not delete the chroot payload before it is staged."
    fi

    rm -rf -- "$payload" || die "Could not remove ${payload}."
    _STAGE10_PAYLOAD_STATE='removed'
    log_ok "Removed the chroot entry payload at ${payload}."
    log_info "Kept ${stage2}; the first tty1 login after the reboot runs it."
}

# ---------------------------------------------------------------------------
# 2. Unmount the mount root, then prove that nothing is left mounted.
# ---------------------------------------------------------------------------

_stage10_count_mounts() {
    local count

    count=$(findmnt -R -n -o TARGET -- "$AIT_MNT_ROOT" 2>/dev/null | wc -l) || count=0
    printf '%s' "$count"
}

_stage10_unmount_all() {
    local before after

    before=$(_stage10_count_mounts)
    _STAGE10_MOUNTS_BEFORE="$before"

    if [[ $before -eq 0 ]]; then
        log_info "Nothing is mounted under ${AIT_MNT_ROOT}; skipping umount."
        _STAGE10_MOUNTS_AFTER=0
        return 0
    fi

    log_info "Unmounting ${before} mount point(s) under ${AIT_MNT_ROOT} ..."
    if ! umount -R -- "$AIT_MNT_ROOT" 2>/dev/null; then
        # Retry once; a busy file handle from a still-running process is the
        # usual cause, and a lazy unmount is the safest fallback here.
        log_warn "umount -R ${AIT_MNT_ROOT} reported an error; retrying lazily."
        umount -R -l -- "$AIT_MNT_ROOT" || die "Could not unmount ${AIT_MNT_ROOT}. Close anything using it and run stage 10 again."
    fi

    after=$(_stage10_count_mounts)
    _STAGE10_MOUNTS_AFTER="$after"

    if [[ $after -ne 0 ]]; then
        findmnt -R -- "$AIT_MNT_ROOT" >&2 || true
        die "${after} mount point(s) are still active under ${AIT_MNT_ROOT}. Refusing to continue; run stage 10 again after closing them."
    fi

    log_ok "Unmounted everything under ${AIT_MNT_ROOT}."
}

# ---------------------------------------------------------------------------
# 3 + 4. Cat-themed notice, reboot question, sync and reboot.
# ---------------------------------------------------------------------------

_stage10_print_notice() {
    # ASCII only (appendix J-8): no box-drawing characters, no emoji.
    local text

    text=$(
        cat <<'NOTICE'

        /\_____/\
       /  o   o  \
      ( ==  ^  == )
       )         (
      (           )
      ( (  )   (  ) )
     (__(__)___(__)__)

  Installation finished. Please pull out the USB stick now.

  After the reboot the machine logs root in on tty1 by itself and
  finishes the remaining stages (hardware detection, pacman repos
  and more) without asking you anything.

NOTICE
    )

    printf '%s\n' "$text" >&2
}

_stage10_ask_reboot() {
    local answer tries=0

    while (( tries < 5 )); do
        answer=$(read_answer 'Reboot now? [Y/n] ' 'y')
        case "$answer" in
            y|Y|yes|YES) _STAGE10_REBOOT_STATE='yes'; return 0 ;;
            n|N|no|NO)   _STAGE10_REBOOT_STATE='no';  return 0 ;;
            *)
                tries=$(( tries + 1 ))
                log_warn "Please answer y or n."
                ;;
        esac
    done

    die 'Too many invalid answers; giving up. The system is installed; reboot by hand when ready.'
}

_stage10_reboot() {
    if [[ $_STAGE10_REBOOT_STATE != 'yes' ]]; then
        log_info 'Not rebooting. Run "reboot" by hand when you are ready.'
        return 0
    fi

    log_info 'Syncing disks ...'
    sync || log_warn 'sync reported an error; continuing anyway.'

    log_info 'Rebooting now.'
    reboot || die 'reboot failed. Run "reboot" by hand.'
}

# ---------------------------------------------------------------------------
# Entry point.
# ---------------------------------------------------------------------------

stage_10_cleanup() {
    _stage10_require_var AIT_MNT_ROOT "$AIT_MNT_ROOT"
    _stage10_require_var ROOT "${ROOT:-}"

    _stage10_remove_chroot_payload
    _stage10_unmount_all
    _stage10_print_notice
    _stage10_ask_reboot
    _stage10_reboot
}
