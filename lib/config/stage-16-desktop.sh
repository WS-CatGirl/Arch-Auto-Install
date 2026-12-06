#!/usr/bin/env bash
#
# lib/config/stage-16-desktop.sh - stage 16: optional third-party desktop.
#
# Implements Plan-Main.md chapter 16:
#   1  ask "Configure a desktop environment now? [y/N]" - default NO, and
#      print the repository URL plus the five risk warnings first
#   2  ask "I understand and want to continue? [y/N]" - a second gate,
#      because the code that runs next is not owned by this repository
#   3  download to a temp file with curl (never curl | bash), then check the
#      file is non-empty and starts with "#!" before anything executes
#   4  run it on a real pty: script(1) when available, plain bash with
#      /dev/tty otherwise; a cleaned copy of the output is appended to the log
#   5  any failure is a WARN, never a die: the system is already complete
#   7  runs after stage 15 and before finish_stage2, so the "all done"
#      banner stays the last thing the user sees
#
# Environment overrides (TestEnv drives these, the installer never sets them):
#   AIT_D16_ASSUME    y/n answer to question 1
#   AIT_D16_CONFIRM   y/n answer to question 2
#   AIT_D16_URL       download URL, default https://shorin.xyz/archsetup
#   AIT_D16_CURL      curl binary, default curl
#   AIT_D16_SCRIPT    script(1) binary, default script
#   AIT_D16_DRY_RUN   1 = download and verify only, never execute
#
# Result: _D16_RESULT = skipped / cancelled / deployed / failed
#
# This module is sourced by lib/config/main.sh, never executed directly.
# Coding contract (Plan-Main.md appendix J): results come back through global
# variables (_D16_*), no helper writes diagnostics to stdout, every case has
# a *) arm.  Runtime text is pure ASCII (appendix C: the TTY has no CJK fonts).

AIT_D16_URL="${AIT_D16_URL:-https://shorin.xyz/archsetup}"
AIT_D16_CURL="${AIT_D16_CURL:-curl}"
AIT_D16_SCRIPT="${AIT_D16_SCRIPT:-script}"

# ---------------------------------------------------------------------------
# result variables - appendix J-1
# ---------------------------------------------------------------------------
_D16_RESULT=''   # skipped / cancelled / deployed / failed
_D16_TMP=''      # the downloaded script, kept only while it is inspected/run

# ---------------------------------------------------------------------------
# preconditions
# ---------------------------------------------------------------------------
_d16_require_root() {
    local uid=''

    uid="$(id -u 2>/dev/null || printf '')"
    case "$uid" in
        0) return 0 ;;
        '')
            die 'Cannot determine the current uid; stage 16 needs to run as root.'
            ;;
        *)
            die "Stage 16 must run as root (current uid is ${uid})."
            ;;
    esac
}

# ---------------------------------------------------------------------------
# the two questions
# ---------------------------------------------------------------------------
# _d16_ask_yes <prompt> <assume-value>
# 0 = yes, 1 = no.  A non-empty assume value pins the answer so the TestEnv can
# drive both arms without a terminal; an unknown value is a hard error, not a
# silent "no" (a typo must never skip a stage the user asked for).
_d16_ask_yes() {
    local prompt="$1"
    local assume="${2:-}"
    local answer=''

    case "$assume" in
        y|yes|Y|YES|Yes) return 0 ;;
        n|no|N|NO|No) return 1 ;;
        '') ;;
        *)
            die "Unknown answer '${assume}'; expected y or n."
            ;;
    esac

    printf '%s [y/N]: ' "$prompt" >&2
    if IFS= read -r answer; then :; else answer=''; fi
    case "$answer" in
        y|Y|yes|YES|Yes) return 0 ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# what the user is told before deciding
# ---------------------------------------------------------------------------
_d16_print_risks() {
    log_info 'This is a third-party project. This installer does not own or maintain it.'
    log_info '  Repository : https://github.com/SHORiN-KiWATA/shorin-arch-setup'
    log_info '  License    : AGPL-3.0 (independent from this project MIT)'
    log_info '  Risk 1     : installs a full graphical stack (GNOME/KDE/Niri, several GB)'
    log_info '  Risk 2     : may rewrite GRUB, the display manager and dotfiles'
    log_info '  Risk 3     : this installer cannot undo any of those changes'
    log_info "  Download   : ${AIT_D16_URL}"
}

_d16_print_manual() {
    log_info 'You can run it later by hand with:'
    log_info "  ${AIT_D16_CURL} -fsSL ${AIT_D16_URL} -o /tmp/shorin-arch-setup.sh && bash /tmp/shorin-arch-setup.sh"
}

# ---------------------------------------------------------------------------
# item 3: download + verify (never curl | bash)
# ---------------------------------------------------------------------------
_d16_download() {
    local tmp=''

    if ! command -v "$AIT_D16_CURL" >/dev/null 2>&1; then
        log_warn "curl is not available (${AIT_D16_CURL}); stage 16 needs curl to download the script."
        return 1
    fi

    tmp="$(mktemp /tmp/shorin-arch-setup.XXXXXX 2>/dev/null || printf '')"
    if [[ -z $tmp ]]; then
        log_warn 'Could not create a temporary file for the download.'
        return 1
    fi

    # --max-time keeps a hanging mirror from blocking the install forever;
    # --retry 2 survives one dropped connection without asking the user again.
    if ! "$AIT_D16_CURL" -fsSL --max-time 60 --retry 2 -o "$tmp" "$AIT_D16_URL"; then
        log_warn "Download failed: ${AIT_D16_URL}"
        rm -f -- "$tmp"
        return 1
    fi

    _D16_TMP="$tmp"
    return 0
}

# _d16_verify <path> - non-empty and a leading shebang, or refuse to run it.
# A mirror that answers with an HTML error page passes "non-empty" but fails
# the shebang check, which is exactly why both are checked.
_d16_verify() {
    local tmp="$1"
    local first=''

    if [[ ! -s $tmp ]]; then
        log_warn 'The downloaded file is empty; refusing to run it.'
        return 1
    fi

    IFS= read -r first <"$tmp" 2>/dev/null || first=''
    first="${first%$'\r'}"
    case "$first" in
        '#!'*)
            return 0
            ;;
        *)
            log_warn "The downloaded file does not start with a shebang (got '${first}'); refusing to run it."
            return 1
            ;;
    esac
}

# ---------------------------------------------------------------------------
# item 4: execute on a real pty
# ---------------------------------------------------------------------------
_d16_execute() {
    local tmp="$1"
    local rc=0

    if [[ ${AIT_D16_DRY_RUN:-0} == 1 ]]; then
        log_info "Dry run: would execute the downloaded script (${tmp})."
        return 0
    fi

    log_info 'Handing the terminal over to the third-party installer...'

    # The upstream entry point runs clear/tput/pv and reads from the terminal,
    # so it needs a pty and a real stdin.  script(1) provides both; the tee
    # branch keeps a cleaned copy in the install log for post-mortem.
    if [[ -n ${AIT_LOG_FILE:-} ]]; then
        if command -v "$AIT_D16_SCRIPT" >/dev/null 2>&1; then
            "$AIT_D16_SCRIPT" -qec "bash '$tmp'" /dev/null </dev/tty 2>&1 \
                | tee >(sed -e 's/\r/\n/g' -e 's/\^@//g' >>"$AIT_LOG_FILE") >/dev/tty
        else
            bash "$tmp" </dev/tty 2>&1 \
                | tee >(sed -e 's/\r/\n/g' -e 's/\^@//g' >>"$AIT_LOG_FILE") >/dev/tty
        fi
    else
        if command -v "$AIT_D16_SCRIPT" >/dev/null 2>&1; then
            "$AIT_D16_SCRIPT" -qec "bash '$tmp'" /dev/null </dev/tty
        else
            bash "$tmp" </dev/tty
        fi
    fi

    rc=$?
    return "$rc"
}

# ---------------------------------------------------------------------------
# entry point
# ---------------------------------------------------------------------------
stage_16_desktop() {
    _d16_require_root

    printf '\n' >&2
    log_info 'Stage 16: desktop environment (optional, third-party)'
    log_info 'This step does NOT install a desktop itself; it hands over to another project.'
    _d16_print_risks

    if ! _d16_ask_yes 'Configure a desktop environment now?' "${AIT_D16_ASSUME:-}"; then
        _D16_RESULT='skipped'
        log_info 'Desktop setup was skipped.'
        _d16_print_manual
        log_ok 'Stage 16 skipped; nothing was changed'
        return 0
    fi

    log_info 'Next runs code that this repository does not own:'
    log_info '  https://github.com/SHORiN-KiWATA/shorin-arch-setup (AGPL-3.0)'
    if ! _d16_ask_yes 'I understand and want to continue?' "${AIT_D16_CONFIRM:-}"; then
        _D16_RESULT='cancelled'
        log_info 'Cancelled. Nothing was downloaded.'
        log_ok 'Stage 16 cancelled; nothing was changed'
        return 0
    fi

    if ! _d16_download; then
        _D16_RESULT='failed'
        _d16_print_manual
        log_ok 'Stage 16 finished with a warning; nothing was changed'
        return 0
    fi

    if ! _d16_verify "$_D16_TMP"; then
        _D16_RESULT='failed'
        log_warn "The download was kept for inspection: ${_D16_TMP}"
        _d16_print_manual
        log_ok 'Stage 16 finished with a warning; nothing was changed'
        return 0
    fi

    if _d16_execute "$_D16_TMP"; then
        _D16_RESULT='deployed'
        rm -f -- "$_D16_TMP"
        log_ok 'Stage 16 finished: the third-party desktop installer returned success'
        log_info 'Reboot and log in graphically to finish the desktop setup.'
    else
        _D16_RESULT='failed'
        log_warn "The third-party installer failed; the downloaded file was kept: ${_D16_TMP}"
        log_warn 'Your Arch system itself is complete and unaffected; report issues upstream.'
        log_ok 'Stage 16 finished with a warning'
    fi

    return 0
}
