#!/usr/bin/env bash
#
# lib/config/stage-15-github520.sh - stage 15: optional GitHub520 hosts.
#
# Implements Plan-Main.md chapter 15 (lines 792-819):
#   1-1  print what the step changes (/etc/hosts, backup, refresh unit)
#   1-2  ask "Deploy GitHub520 hosts now? [y/N]" - default NO
#   1-3  a NO prints the manual command and moves on
#   2-1  the work itself lives in dependence/launch-github520.sh, which is
#        independent and can be re-run by hand after the install
#   3-1  every failure is a WARN, never a die: the system is already complete
#   5    runs before finish_stage2, so the "all done" banner stays last
#
# The launch script asks the source question itself, so this stage passes
# AIT_G520_ASSUME=y to it: the user answered "yes" here, and being asked twice
# in a row is exactly what the installer avoids everywhere else.
#
# This module is sourced by lib/config/main.sh, never executed directly.
# Coding contract (Plan-Main.md appendix J): results come back through global
# variables (_G52015_*), no helper writes diagnostics to stdout, every case has
# a *) arm.  Runtime text is pure ASCII (appendix C: the TTY has no CJK fonts).

# ---------------------------------------------------------------------------
# locations - AIT_G52015_LAUNCH can be pointed at a test double, the real run
# uses the copy stage 9 left inside the installed system.
# ---------------------------------------------------------------------------
AIT_G52015_LAUNCH="${AIT_G52015_LAUNCH:-${AIT_STAGE2_ROOT:-}/dependence/launch-github520.sh}"

# ---------------------------------------------------------------------------
# result variables - appendix J-1
# ---------------------------------------------------------------------------
_G52015_DEPLOY=''   # skipped / deployed / failed

# ---------------------------------------------------------------------------
# preflight
# ---------------------------------------------------------------------------
_g52015_require_var() {
    local name=''
    local value=''

    for name in AIT_STAGE2_ROOT AIT_G52015_LAUNCH; do
        case "$name" in
            AIT_STAGE2_ROOT) value="${AIT_STAGE2_ROOT:-}" ;;
            AIT_G52015_LAUNCH) value="${AIT_G52015_LAUNCH:-}" ;;
            *)
                die "Internal error: _g52015_require_var does not know ${name}."
                ;;
        esac
        if [[ -z $value ]]; then
            die "Stage 15 needs ${name}, but it is empty. Run it through lib/config/main.sh."
        fi
    done
}

_g52015_require_root() {
    local uid=''

    uid="$(id -u 2>/dev/null || printf '')"
    case "$uid" in
        0) return 0 ;;
        '')
            die 'Cannot determine the current uid; stage 15 needs to run as root.'
            ;;
        *)
            die "Stage 15 must run as root (current uid is ${uid})."
            ;;
    esac
}

# ---------------------------------------------------------------------------
# item 1-2: the question
# ---------------------------------------------------------------------------
# _g52015_ask_yes - 0 for yes, 1 for no.  AIT_G52015_ASSUME pins the answer so
# the TestEnv can drive both arms without a terminal.
_g52015_ask_yes() {
    local answer=''

    case "${AIT_G52015_ASSUME:-}" in
        y|yes|Y|YES|Yes) return 0 ;;
        n|no|N|NO|No) return 1 ;;
        '') ;;
        *)
            die "Unknown AIT_G52015_ASSUME '${AIT_G52015_ASSUME}'; expected y or n."
            ;;
    esac

    printf 'Deploy GitHub520 hosts now? [y/N]: ' >&2
    if IFS= read -r answer; then :; else answer=''; fi
    case "$answer" in
        y|Y|yes|YES|Yes) return 0 ;;
        *) return 1 ;;
    esac
}

# _g52015_print_manual - the command the user can run later (item 1-3, 3-2).
_g52015_print_manual() {
    log_info 'You can run it later by hand with:'
    log_info "  bash ${AIT_G52015_LAUNCH}"
}

# ---------------------------------------------------------------------------
# entry point
# ---------------------------------------------------------------------------
stage_15_github520() {
    _g52015_require_var
    _g52015_require_root

    printf '\n' >&2
    log_info 'Stage 15: GitHub520 hosts (optional)'
    log_info 'This step rewrites /etc/hosts so GitHub domains use fast mirrors.'
    log_info 'The old file is backed up, and a systemd unit may be added to refresh it.'
    log_info 'Skipping it does not affect the installed system.'

    if [[ ! -x ${AIT_G52015_LAUNCH} ]]; then
        log_warn "Launch script not found or not executable: ${AIT_G52015_LAUNCH}"
        _G52015_DEPLOY='failed'
        _g52015_print_manual
        log_ok 'Stage 15 finished with a warning; nothing was changed'
        return 0
    fi

    if ! _g52015_ask_yes; then
        _G52015_DEPLOY='skipped'
        log_info 'GitHub520 hosts were skipped.'
        _g52015_print_manual
        log_ok 'Stage 15 skipped; nothing was changed'
        return 0
    fi

    # AIT_G520_ASSUME=y tells the launch script the question was already
    # answered here; it still asks which source to use.
    if AIT_G520_ASSUME=y bash "$AIT_G52015_LAUNCH"; then
        _G52015_DEPLOY='deployed'
        log_ok 'Stage 15 finished: GitHub520 hosts deployed'
    else
        _G52015_DEPLOY='failed'
        log_warn 'GitHub520 deployment failed; this is optional and the system is complete.'
        _g52015_print_manual
        log_ok 'Stage 15 finished with a warning'
    fi
    return 0
}
