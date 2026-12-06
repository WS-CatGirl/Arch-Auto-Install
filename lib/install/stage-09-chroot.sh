#!/usr/bin/env bash
#
# lib/install/stage-09-chroot.sh - stage 9 host side: hand the installed system
# over to chroot/chroot-install.sh.
#
# Implements Plan-Main.md section 9 (source lines 429-469), host half:
#   1. verify that ${AIT_MNT_ROOT} really holds an installed system; usr/bin/bash
#      is the cheapest proof that pacstrap finished
#   2. copy the chroot payload to /root/arch-auto-install inside the new system:
#        chroot/chroot-install.sh   the entry point
#        lib/chroot/*.sh            the 09A / 09B / 09C modules
#        lib/common.sh              logging, die, read_answer
#        dependence/*               templates the chroot side reads: 09B renders
#                                   /etc/default/grub from dependence/grub, and
#                                   chroot-09a-base.sh keeps itself in sync with
#                                   dependence/mkinitcpio.conf
#      2-0. dependence/ is copied as a whole directory (AIT_STAGE9_PAYLOAD_DIRS),
#           not file by file: on a real machine this stage shipped without it and
#           09B died inside arch-chroot with "Cannot find dependence/grub"
#      2-1. cp -a, never rsync: rsync is not in the pacstrap package list
#      2-2. /root/arch-auto-install is the ONE canonical path; chroot-install.sh
#           resolves its own repository first, so both sides agree without an
#           environment variable
#   3. arch-chroot <root> /bin/bash /root/arch-auto-install/chroot/chroot-install.sh
#      3-1. the exit status decides the stage; on failure the last lines of the
#           transcript are printed, otherwise the only symptom is "stage 9
#           failed" with no clue
#      3-2. arch-chroot inherits stdin/stdout/stderr straight from this
#           terminal - no pipe, no tee.  Wrapping it in "2>&1 | tee" turned both
#           descriptors into pipes, so [[ -t 2 ]] inside the chroot was false and
#           every colour disappeared on a real machine.  The transcript is kept
#           by the chroot itself (AIT_LOG_FILE under the new system's /var/log)
#           and its tail is printed, through log_error, when the run fails
#      3-3. stdin is inherited on purpose: the chroot asks for the host name
#           once, and it must reach the terminal the user is looking at
#   4. copy the real stage 2 payload to /var/lib/arch-auto-install/lib, because
#      the hook in /root/.bash_profile (written by stage 8) runs
#      /var/lib/arch-auto-install/lib/config/main.sh on every tty1 login:
#        lib/config/main.sh             the stage 2 dispatcher
#        lib/config/run-stage.sh        the per-stage marker helper
#        lib/config/stage-11-*.sh       the stage 2 modules
#        lib/config/stage-12-*.sh
#        lib/config/stage-14-*.sh
#        lib/common.sh                  logging, die, read_answer
#      4-1. the copy happens with cp -a and is idempotent, exactly like the
#           chroot payload above
#      4-2. every module is syntax checked with bash -n before the stage is
#           declared successful, so a typo is caught here instead of on the
#           first reboot into the installed system
#      4-3. /var/lib/arch-auto-install is a different tree from
#           /root/arch-auto-install: stage 8 already put a snapshot there, and
#           this stage refreshes its lib/ subtree
#
# Coding contract (Plan-Main.md appendix J): values come back through global
# variables (_CH9H_*), no function writes diagnostics to stdout, every case has
# a *) arm, every /dev/tty write goes through a helper with a stderr fallback.
# Runtime text is pure ASCII (appendix C: the TTY has no CJK fonts).
#
# errexit / nounset / pipefail are already enabled by Arch-Auto-Install.sh;
# this module is sourced, never executed.

# shellcheck disable=SC2153  # AIT_ROOT / AIT_MNT_ROOT are exported earlier

AIT_MNT_ROOT="${AIT_MNT_ROOT:-/mnt}"

# Where the chroot payload lives inside the new system.  chroot-install.sh is
# started from this very directory, so it resolves AIT_REPO_ROOT to it.
AIT_STAGE9_DEST="${AIT_MNT_ROOT}/root/arch-auto-install"
AIT_STAGE9_ENTRY='/root/arch-auto-install/chroot/chroot-install.sh'

# Stage 8 copied the whole repository to /var/lib/arch-auto-install; the stage 2
# hook in /root/.bash_profile points at the dispatcher below it.
AIT_STAGE9_STAGE2_DEST="${AIT_MNT_ROOT}/var/lib/arch-auto-install"
AIT_STAGE9_CONFIG_DIR="${AIT_STAGE9_STAGE2_DEST}/lib/config"
AIT_STAGE9_CONFIG_MAIN="${AIT_STAGE9_CONFIG_DIR}/main.sh"

# Files that must exist in the chroot payload before the chroot is entered.
AIT_STAGE9_PAYLOAD=(
    chroot/chroot-install.sh
    lib/chroot/chroot-09a-base.sh
    lib/chroot/chroot-09b-boot.sh
    lib/chroot/chroot-09c-users.sh
    lib/common.sh
)

# Whole directories that must be copied with the chroot payload.  dependence/
# holds the configuration templates the chroot side reads through
# ${AIT_REPO_ROOT}/dependence/...: grub (09B renders /etc/default/grub from it),
# mkinitcpio.conf, pacman.conf and friends.  Copying the directory instead of
# listing its files means a new template needs no change here - the same class
# of bug that made stage 9B die on a real machine with "Cannot find
# dependence/grub" cannot come back.
AIT_STAGE9_PAYLOAD_DIRS=(
    dependence
)

# Entries under those directories that the chroot side is known to read.  A
# missing one must fail here, on the host, instead of inside arch-chroot where
# the transcript is the only witness.
AIT_STAGE9_PAYLOAD_DIR_FILES=(
    dependence/grub
)

# Files that must exist in the stage 2 payload before the stage is complete.
# These are paths relative to ${AIT_STAGE9_STAGE2_DEST}.
AIT_STAGE9_STAGE2_PAYLOAD=(
    lib/common.sh
    lib/config/main.sh
    lib/config/run-stage.sh
    lib/config/stage-11-hardware.sh
    lib/config/stage-12-network.sh
    lib/config/stage-13-gpu.sh
    lib/config/stage-14-snapshot.sh
    lib/config/stage-15-github520.sh
    lib/config/stage-16-desktop.sh
    lib/config/finish-stage2.sh
    lib/config/verify.sh
    bin/arch-config
)

# ---------------------------------------------------------------------------
# result variables - see appendix J-1, never return values through stdout
# ---------------------------------------------------------------------------
_CH9H_STATUS=0   # exit status of the arch-chroot run
_CH9H_LOG=''     # chroot-side log inside the new system, set by _ch9h_run_chroot
_CH9H_STAGE2=''  # verified, set by _ch9h_verify_stage2_payload

# ---------------------------------------------------------------------------
# preconditions
# ---------------------------------------------------------------------------
# _ch9h_require_var <name> <value>
# die when a variable earlier stages must export is empty or unset.
_ch9h_require_var() {
    local name="$1"
    local value="$2"

    if [[ -n $value ]]; then
        return 0
    fi
    die "${name} is empty; an earlier stage must export it before stage 9 runs."
}

# _ch9h_verify_target
# die unless ${AIT_MNT_ROOT} is a directory holding a usable bash.
_ch9h_verify_target() {
    if [[ -z $AIT_MNT_ROOT ]]; then
        die 'AIT_MNT_ROOT is empty; stage 7 must export the mount root.'
    fi
    if [[ ! -d $AIT_MNT_ROOT ]]; then
        die "${AIT_MNT_ROOT} is not a directory; run stage 7 again."
    fi
    if [[ ! -x "${AIT_MNT_ROOT}/usr/bin/bash" ]]; then
        die "${AIT_MNT_ROOT}/usr/bin/bash is missing or not executable; stage 8 (pacstrap) did not finish."
    fi
    log_ok "Target system verified: ${AIT_MNT_ROOT}/usr/bin/bash is present."
}

# ---------------------------------------------------------------------------
# payload
# ---------------------------------------------------------------------------
# _ch9h_copy_payload - plan item 2
# Copy the entry point and its three modules into the new system.  The copy is
# idempotent: both source directories are copied with a trailing "/." so a
# second run merges into the existing tree instead of nesting chroot/chroot.
_ch9h_copy_payload() {
    local src="${AIT_ROOT:-}"
    local f=''
    local missing=()

    _ch9h_require_var 'AIT_ROOT' "$src"
    if [[ ! -d "${src}/chroot" ]]; then
        die "${src}/chroot does not exist; the repository looks incomplete."
    fi
    if [[ ! -d "${src}/lib/chroot" ]]; then
        die "${src}/lib/chroot does not exist; the repository looks incomplete."
    fi
    if [[ ! -f "${src}/lib/common.sh" ]]; then
        die "${src}/lib/common.sh does not exist; the repository looks incomplete."
    fi
    if [[ ! -d "${src}/lib/config" ]]; then
        die "${src}/lib/config does not exist; stage 11 and 12 live in it."
    fi
    for f in "${AIT_STAGE9_PAYLOAD_DIRS[@]}"; do
        if [[ ! -d "${src}/${f}" ]]; then
            die "${src}/${f} does not exist; the chroot side reads its templates."
        fi
    done

    mkdir -p "${AIT_STAGE9_DEST}/chroot" "${AIT_STAGE9_DEST}/lib/chroot" \
        || die "Cannot create the payload directories below ${AIT_STAGE9_DEST}."

    cp -a "${src}/chroot/." "${AIT_STAGE9_DEST}/chroot/" \
        || die "Cannot copy ${src}/chroot to ${AIT_STAGE9_DEST}/chroot."
    cp -a "${src}/lib/chroot/." "${AIT_STAGE9_DEST}/lib/chroot/" \
        || die "Cannot copy ${src}/lib/chroot to ${AIT_STAGE9_DEST}/lib/chroot."
    cp -a "${src}/lib/common.sh" "${AIT_STAGE9_DEST}/lib/common.sh" \
        || die "Cannot copy ${src}/lib/common.sh to ${AIT_STAGE9_DEST}/lib."

    # Whole directories, with the trailing "/." so a re-run merges instead of
    # nesting dependence/dependence.
    for f in "${AIT_STAGE9_PAYLOAD_DIRS[@]}"; do
        mkdir -p "${AIT_STAGE9_DEST}/${f}" \
            || die "Cannot create ${AIT_STAGE9_DEST}/${f}."
        cp -a "${src}/${f}/." "${AIT_STAGE9_DEST}/${f}/" \
            || die "Cannot copy ${src}/${f} to ${AIT_STAGE9_DEST}/${f}."
    done

    # Every file listed in the manifest, then every directory as a whole, then
    # the individually named templates under those directories.  The directory
    # check is "exists and holds at least one entry": -s is useless here, an
    # empty directory still has a size of its own.
    for f in "${AIT_STAGE9_PAYLOAD[@]}"; do
        if [[ ! -s "${AIT_STAGE9_DEST}/${f}" ]]; then
            missing+=("$f")
        fi
    done
    for f in "${AIT_STAGE9_PAYLOAD_DIRS[@]}"; do
        if [[ ! -d "${AIT_STAGE9_DEST}/${f}" ]] \
            || [[ -z "$(find "${AIT_STAGE9_DEST}/${f}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
            missing+=("${f}/")
        fi
    done
    for f in "${AIT_STAGE9_PAYLOAD_DIR_FILES[@]}"; do
        if [[ ! -s "${AIT_STAGE9_DEST}/${f}" ]]; then
            missing+=("$f")
        fi
    done
    if (( ${#missing[@]} > 0 )); then
        die "The chroot payload is incomplete, missing: ${missing[*]}."
    fi

    log_ok "Chroot payload copied to ${AIT_STAGE9_DEST}."
}

# ---------------------------------------------------------------------------
# stage 2 payload
# ---------------------------------------------------------------------------
# _ch9h_copy_stage2_payload - plan item 4
# Refresh the stage 2 tree that stage 8 already created with a snapshot of the
# repository.  Only lib/ is touched: state/ and log/ belong to the running
# system and must survive a re-run of stage 9.
_ch9h_copy_stage2_payload() {
    local src="${AIT_ROOT:-}"

    _ch9h_require_var 'AIT_ROOT' "$src"

    mkdir -p "${AIT_STAGE9_CONFIG_DIR}" "${AIT_STAGE9_STAGE2_DEST}/lib" \
        || die "Cannot create the stage 2 payload directories below ${AIT_STAGE9_STAGE2_DEST}."

    cp -a "${src}/lib/common.sh" "${AIT_STAGE9_STAGE2_DEST}/lib/common.sh" \
        || die "Cannot copy ${src}/lib/common.sh to ${AIT_STAGE9_STAGE2_DEST}/lib."
    cp -a "${src}/lib/config/." "${AIT_STAGE9_CONFIG_DIR}/" \
        || die "Cannot copy ${src}/lib/config to ${AIT_STAGE9_CONFIG_DIR}."

    # bin/arch-config is the user-facing entry point: stage 9 installs it into
    # /usr/local/bin so the user can type "arch-config" (resume stage 2) or
    # "arch-config verify" (read-only health check) after the reboot.  The copy
    # under ${AIT_STAGE9_STAGE2_DEST}/bin keeps the payload self-consistent for
    # a later re-run.
    if [[ -d "${src}/bin" ]]; then
        mkdir -p "${AIT_STAGE9_STAGE2_DEST}/bin" \
            || die "Cannot create ${AIT_STAGE9_STAGE2_DEST}/bin."
        cp -a "${src}/bin/." "${AIT_STAGE9_STAGE2_DEST}/bin/" \
            || die "Cannot copy ${src}/bin to ${AIT_STAGE9_STAGE2_DEST}/bin."
        install -D -m 755 "${AIT_STAGE9_STAGE2_DEST}/bin/arch-config" \
            "${AIT_MNT_ROOT}/usr/local/bin/arch-config" \
            || die "Cannot install ${AIT_MNT_ROOT}/usr/local/bin/arch-config."
    fi

    log_ok "Stage 2 payload copied to ${AIT_STAGE9_STAGE2_DEST}/lib."
}

# _ch9h_verify_stage2_payload - plan item 4-2
# Every file must exist and pass bash -n.  A syntax error here would otherwise
# only show up as a wall of shell errors on the first tty1 login after reboot.
_ch9h_verify_stage2_payload() {
    local f=''
    local missing=()
    local broken=()

    for f in "${AIT_STAGE9_STAGE2_PAYLOAD[@]}"; do
        if [[ ! -s "${AIT_STAGE9_STAGE2_DEST}/${f}" ]]; then
            missing+=("$f")
            continue
        fi
        if ! bash -n "${AIT_STAGE9_STAGE2_DEST}/${f}" 2>/dev/null; then
            broken+=("$f")
        fi
    done

    if (( ${#missing[@]} > 0 )); then
        die "The stage 2 payload is incomplete, missing: ${missing[*]}."
    fi
    if (( ${#broken[@]} > 0 )); then
        die "The stage 2 payload has syntax errors: ${broken[*]}. Run bash -n on them and re-run stage 9."
    fi

    # The dispatcher must agree with what was copied: an AIT_CONFIG_FUNCS entry
    # without a module makes stage 2 die on the first login instead of skipping.
    #
    # Do NOT grep for the whole literal 'AIT_CONFIG_FUNCS=(a b)': the dispatcher
    # writes that array across several lines, so a single-line pattern matches
    # nothing and this check would fail on every machine.  Three independent
    # matches are layout-agnostic and stay inside the array's semantics.
    # The per-name patterns are anchored to a line of their own so a commented
    # out entry ('# stage_11_hardware') cannot satisfy the check.
    if ! grep -q '^AIT_CONFIG_FUNCS=(' "${AIT_STAGE9_CONFIG_MAIN}" \
        || ! grep -q '^[[:space:]]*stage_11_hardware[[:space:]]*$' "${AIT_STAGE9_CONFIG_MAIN}" \
        || ! grep -q '^[[:space:]]*stage_12_network[[:space:]]*$' "${AIT_STAGE9_CONFIG_MAIN}"; then
        die "${AIT_STAGE9_CONFIG_MAIN} does not list stage_11_hardware and stage_12_network; the dispatcher and the modules disagree."
    fi

    _CH9H_STAGE2='verified'
    log_ok "Stage 2 payload verified: ${AIT_STAGE9_STAGE2_DEST}/lib."
}

# ---------------------------------------------------------------------------
# chroot run
# ---------------------------------------------------------------------------
# _ch9h_run_chroot - plan item 3
# Enter the new system and let chroot-install.sh drive 09A / 09B / 09C there.
_ch9h_run_chroot() {
    local entry="${AIT_MNT_ROOT}${AIT_STAGE9_ENTRY}"
    local chroot_log='/var/log/arch-auto-install/stage9-chroot.log'
    local host_log="${AIT_MNT_ROOT}${chroot_log}"
    local line=''
    local status=0

    if ! command -v arch-chroot >/dev/null 2>&1; then
        die 'arch-chroot is not available; install arch-install-scripts on the ISO.'
    fi
    if [[ ! -s $entry ]]; then
        die "${entry} is missing; the payload copy failed."
    fi

    # AIT_LOG_FILE is a live-ISO path (/var/log/arch-auto-install/stage1-*.log).
    # Inside the chroot that directory does not exist yet, so every _ait_emit
    # call failed at the redirection and bash printed
    # "...: No such file or directory" after every single log line.  Give the
    # chroot its own file under the new system's /var/log instead of blanking
    # the variable: the stage 9 transcript then survives the reboot, which is
    # exactly when it is needed.  'env' keeps the change inside the child
    # process, so the host keeps logging to its own file.
    mkdir -p "${AIT_MNT_ROOT}/var/log/arch-auto-install" \
        || die "Cannot create ${AIT_MNT_ROOT}/var/log/arch-auto-install."
    rm -f "$host_log"

    log_info "Running ${AIT_STAGE9_ENTRY} inside ${AIT_MNT_ROOT}."
    log_info "The chroot side logs to ${chroot_log} on the new system."

    # No pipe and no tee here, on purpose.  "arch-chroot ... 2>&1 | tee -a LOG"
    # made BOTH of the child's descriptors pipes, so [[ -t 2 ]] was false inside
    # the chroot and every colour vanished on a real machine (reported as
    # "the font loses its colour inside the chroot").  Letting arch-chroot
    # inherit stdin/stdout/stderr keeps all three on the terminal, which is also
    # what the interactive prompts of stage 9A/9C need.
    # The transcript is not lost: the chroot writes its own log through
    # AIT_LOG_FILE, and the failure path below prints the tail of that file.
    env AIT_LOG_FILE="$chroot_log" \
        arch-chroot "$AIT_MNT_ROOT" /bin/bash "$AIT_STAGE9_ENTRY" || status=$?

    _CH9H_STATUS=$status
    if (( status == 0 )); then
        _CH9H_LOG="$host_log"
        log_ok 'chroot-install.sh finished inside the new system.'
        return 0
    fi

    log_error "chroot-install.sh failed with exit status ${status}; last lines of its log:"
    # log_error, not a bare tail: the lines have to reach the log file too,
    # otherwise the log says "last lines ..." and then shows nothing.
    if [[ -s $host_log ]]; then
        while IFS= read -r line; do
            log_error "  ${line}"
        done < <(tail -n 40 "$host_log" 2>/dev/null || true)
        _CH9H_LOG="$host_log"
    else
        log_error "  ${host_log} does not exist; the chroot stopped before it could write anything."
        _CH9H_LOG=''
    fi
    log_error "Full transcript: ${host_log} (from inside the new system: ${chroot_log})."
    die 'Stage 9 aborted; the new system is only partly configured. Fix the error above and run stage 9 again.'
}

# ---------------------------------------------------------------------------
# stage entry point
# ---------------------------------------------------------------------------
# stage_09_chroot - Plan-Main.md stage 9 entry point (no arguments).
stage_09_chroot() {
    printf '\n' >&2
    log_info 'Stage 9: configure the installed system from inside the chroot'

    _ch9h_verify_target
    _ch9h_copy_payload
    _ch9h_copy_stage2_payload
    _ch9h_verify_stage2_payload
    _ch9h_run_chroot

    log_ok 'Stage 9 finished: the installed system is configured.'
    log_info 'Stage 2 is staged under /var/lib/arch-auto-install and starts on the first tty1 login after the reboot.'
}
