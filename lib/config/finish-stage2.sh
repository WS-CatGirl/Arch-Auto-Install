#!/usr/bin/env bash
#
# lib/config/finish-stage2.sh - stage 2 final step.
#
# Implements Plan-Main.md "finish_stage2" (lines 871-877):
#
#   1. remove /etc/systemd/system/getty@tty1.service.d/autologin.conf
#   2. remove the /root/.bash_profile hook that stage 8 installed
#   3. systemctl daemon-reload
#   4. print the "all done" banner (author, repository list, please star)
#
# lib/config/main.sh calls finish_stage2_cleanup BEFORE it writes
# state/stage2.done and finish_stage2_banner AFTER it, so the banner only ever
# appears on a run that really finished.  Both functions are optional to the
# dispatcher (it checks declare -F): a payload without this file still writes
# stage2.done, it just keeps the one-shot autologin hook.
#
# A removal that fails is a WARN, never a die: stage2.done still has to be
# written, otherwise the tty1 hook would run the whole of stage 2 again on the
# next login.  The same goes for daemon-reload - the drop-in is gone from disk
# even when the reload failed, and the next boot re-reads the units anyway.
#
# Paths are overridable so TestEnv can point them at a fake tree:
#   AIT_FINISH2_UNIT_DIR   default /etc/systemd/system
#   AIT_FINISH2_PROFILE    default /root/.bash_profile
#   AIT_FINISH2_SYSTEMCTL  default systemctl
#
# Coding contract (Plan-Main.md appendix J): messages go to stderr, values are
# not reported through stdout, every case arm has a *) fallback.  Runtime text
# is pure ASCII (appendix C: the TTY has no CJK fonts).

# ---------------------------------------------------------------------------
# locations - see the header comment for why they are overridable
# ---------------------------------------------------------------------------
AIT_FINISH2_UNIT_DIR="${AIT_FINISH2_UNIT_DIR:-/etc/systemd/system}"
AIT_FINISH2_PROFILE="${AIT_FINISH2_PROFILE:-/root/.bash_profile}"
AIT_FINISH2_SYSTEMCTL="${AIT_FINISH2_SYSTEMCTL:-systemctl}"

_FINISH2_AUTOLOGIN="${AIT_FINISH2_UNIT_DIR}/getty@tty1.service.d/autologin.conf"

# ---------------------------------------------------------------------------
# private helpers
# ---------------------------------------------------------------------------
_finish2_require_root() {
    local uid=''

    uid="$(id -u 2>/dev/null || printf '')"
    case "$uid" in
        0) return 0 ;;
        '')
            die 'finish-stage2: cannot determine the current uid.'
            ;;
        *)
            die "finish-stage2 must run as root (current uid is ${uid})."
            ;;
    esac
}

# _finish2_remove <path> <what>
# 0 in both the "removed" and the "already absent" case; a failed rm is a WARN
# so the caller can still write state/stage2.done.
_finish2_remove() {
    local path="$1"
    local what="$2"

    if [[ ! -e $path ]]; then
        log_info "Already absent, nothing to remove: ${what} (${path})"
        return 0
    fi

    if rm -f -- "$path" 2>/dev/null; then
        log_ok "Removed ${what}: ${path}"
        return 0
    fi

    log_warn "Could not remove ${what}: ${path}"
    return 0
}

# _finish2_reload - systemctl daemon-reload; a failure is a WARN, see above.
_finish2_reload() {
    case "$AIT_FINISH2_SYSTEMCTL" in
        '')
            die 'finish-stage2: AIT_FINISH2_SYSTEMCTL is empty.'
            ;;
    esac

    if "$AIT_FINISH2_SYSTEMCTL" daemon-reload 2>/dev/null; then
        log_ok 'systemd configuration reloaded (daemon-reload).'
        return 0
    fi

    log_warn 'systemctl daemon-reload failed; the units will be re-read on the next boot.'
    return 0
}

# ---------------------------------------------------------------------------
# public entry points
# ---------------------------------------------------------------------------
# finish_stage2_cleanup - items 1-3, called by main.sh before stage2.done.
finish_stage2_cleanup() {
    _finish2_require_root

    printf '\n' >&2
    log_info 'Stage 2 finish: removing the one-shot tty1 autologin hook.'

    _finish2_remove "$_FINISH2_AUTOLOGIN" 'autologin drop-in'
    _finish2_remove "$AIT_FINISH2_PROFILE" 'tty1 stage 2 hook'
    _finish2_reload

    log_ok 'Stage 2 finish: the hook is gone; the next login is a normal one.'
    return 0
}

# finish_stage2_banner - item 4, called by main.sh after stage2.done.
# Catgirl style on purpose: this is the last thing the user sees after a long
# install.  Everything here is deliberately ASCII-only (appendix C).
finish_stage2_banner() {
    local c_reset=''
    local c_bold=''
    local c_cyan=''
    local c_green=''

    printf -v c_reset '%b' "${AIT_C_RESET:-}"
    printf -v c_bold  '%b' "${AIT_C_BOLD:-}"
    printf -v c_cyan  '%b' "${AIT_C_CYAN:-}"
    printf -v c_green '%b' "${AIT_C_GREEN:-}"

    local -a cat_art=(
        '         /\_/\'
        '        ( o.o )'
        '         > ^ <'
        '        /|   |\'
        '       (_|___|_)'
    )
    local art_line=''

    printf '%s\n' '' >&2
    for art_line in "${cat_art[@]}"; do
        printf '%s%s%s\n' "${c_cyan}" "${art_line}" "${c_reset}" >&2
    done
    printf '\n' >&2

    printf '%s%s============================================================%s\n' \
        "${c_bold}" "${c_cyan}" "${c_reset}" >&2
    printf '%s  %s - %s : installation complete!%s\n' \
        "${c_bold}" "${AIT_NAME:-Arch-Auto-Install}" "${AIT_VERSION:-beta v0.1}" "${c_reset}" >&2
    printf '%s%s============================================================%s\n' \
        "${c_bold}" "${c_cyan}" "${c_reset}" >&2

    log_ok 'Nyaa~ everything is done! Your Arch system is ready.'
    log_info 'Reboot whenever you like:  systemctl reboot'
    printf '\n' >&2

    log_info 'Author : WS-CatGirl (white-socks catgirl)'
    log_info 'Sources:'
    log_info '  GitHub     https://github.com/WS-CatGirl/Arch-Auto-Install'
    log_info '  Codeberg   https://codeberg.org/WS_CatGirl/Arch-Auto-Install'
    log_info '  Gitee      https://gitee.com/wscatgirl/arch-auto-install'
    log_info '  GitCode    https://gitcode.com/WS_CatGirl/Arch-Auto-Install'
    log_info '  Gitea      https://gitea.com/WS-CatGirl/Arch-Auto-Install'
    log_info '  Self-host  https://gitea.ws-catgirl.top/WS-CatGirl/Arch-Auto-Install'
    printf '\n' >&2

    log_info 'If this project helped you, a star would make me purr~ Nyaa!'
    printf '%s%s============================================================%s\n' \
        "${c_bold}" "${c_cyan}" "${c_reset}" >&2
}
