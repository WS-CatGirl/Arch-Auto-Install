#!/usr/bin/env bash
#
# dependence/launch-github520.sh - deploy the GitHub520 hosts entries.
#
# Plan-Main.md chapter 15 (lines 792-819):
#   the stage asks whether the user wants GitHub520 hosts; if yes it runs this
#   script, which fetches github520-deploy into a temporary directory and hands
#   the terminal to its own installer with GITHUB520_FROM_INSTALLER=1.
#
# This script is deliberately independent: it can be run by hand after the
# system is installed, exactly as the stage prints it:
#
#   bash /var/lib/arch-auto-install/dependence/launch-github520.sh
#
# It never touches /etc/hosts itself.  Rewriting hosts, backing up the old file
# and installing the refresh unit all belong to the other project's install.sh;
# keeping that split means this script only has to be trusted for "fetch and
# verify".
#
# Source selection (Plan 15 item 2-5): the user picks ONE source first (default
# GitCode), and only when that source fails are the other four tried.  Trying
# GitHub first, as the very first version did, stalls for minutes on networks
# where GitHub is unreachable - the thing this ordering exists to avoid.
#
# Environment variables:
#   AIT_G520_SOURCE     source to use first (github/gitcode/gitee/codeberg/gitea)
#                       skipped menu; the other four still serve as fallbacks
#   AIT_G520_ASSUME     "n" skips the initial y/N question (used by tests)
#   AIT_G520_TMPDIR     where to clone (default mktemp -d)
#   AIT_G520_KEEP       "1" keeps the clone even after success
#   AIT_G520_DRY_RUN    "1" fetches and verifies but does not run the upstream
#                       installer (TestEnv uses this)
#   AIT_G520_NO_COLOR   "1" disables colours (NO_COLOR and TERM=dumb too)
#
# Exit status: 0 when the deployment succeeded (or the user declined), 1 when
# it failed.  The caller decides whether that is fatal; stage 15 only warns.
#
# Plain ASCII without a BOM: this file is copied onto the installed system and
# may be typed into a TTY that has no CJK fonts (Plan appendix C).

set -euo pipefail

# ---------------------------------------------------------------------------
# sources - the five mirrors of github520-deploy (Plan 15 item 2-5)
# ---------------------------------------------------------------------------
AIT_G520_SOURCE_ORDER=(gitcode github gitee codeberg gitea)

_g520_url() {
    case "$1" in
        github)
            printf '%s\n' 'https://github.com/WS-CatGirl/github520-deploy.git'
            ;;
        gitcode)
            printf '%s\n' 'https://gitcode.com/WS_CatGirl/github520-deploy.git'
            ;;
        gitee)
            printf '%s\n' 'https://gitee.com/wscatgirl/github520-deploy.git'
            ;;
        codeberg)
            printf '%s\n' 'https://codeberg.org/WS_CatGirl/github520-deploy.git'
            ;;
        gitea)
            printf '%s\n' 'https://gitea.com/WS-CatGirl/github520-deploy.git'
            ;;
        *)
            return 1
            ;;
    esac
}

_g520_label() {
    case "$1" in
        github) printf 'GitHub  ' ;;
        gitcode) printf 'GitCode ' ;;
        gitee) printf 'Gitee   ' ;;
        codeberg) printf 'Codeberg' ;;
        gitea) printf 'Gitea   ' ;;
        *) printf '%s' "$1" ;;
    esac
}

# ---------------------------------------------------------------------------
# logging - stderr only, colours only on a terminal
# ---------------------------------------------------------------------------
if [[ -t 2 && ${TERM:-} != 'dumb' && -z ${NO_COLOR:-} && -z ${AIT_G520_NO_COLOR:-} ]]; then
    _G520_C_RESET=$'\033[0m'
    _G520_C_INFO=$'\033[1;34m'
    _G520_C_OK=$'\033[1;32m'
    _G520_C_WARN=$'\033[1;33m'
    _G520_C_ERR=$'\033[1;31m'
else
    _G520_C_RESET=''
    _G520_C_INFO=''
    _G520_C_OK=''
    _G520_C_WARN=''
    _G520_C_ERR=''
fi

_g520_emit() {
    local colour="$1"
    local tag="$2"
    shift 2
    printf '%b[%s]%b %s\n' "$colour" "$tag" "$_G520_C_RESET" "$*" >&2
}

log_info() { _g520_emit "$_G520_C_INFO" 'INFO ' "$@"; }
log_ok() { _g520_emit "$_G520_C_OK" ' OK  ' "$@"; }
log_warn() { _g520_emit "$_G520_C_WARN" 'WARN ' "$@"; }
log_danger() { _g520_emit "$_G520_C_ERR" 'DANGER' "$@"; }

die() {
    _g520_emit "$_G520_C_ERR" 'ERROR' "$@"
    exit 1
}

# _g520_ask <prompt> - ask on stdin, return 0 for yes and 1 for no.
# No terminal means no answer, so the safe default (no) is returned.
_g520_ask() {
    local prompt="$1"
    local answer=''

    if [[ ! -t 0 && ! -t 1 && ! -t 2 ]]; then
        return 1
    fi
    printf '%s' "$prompt"
    IFS= read -r answer || return 1
    case "$answer" in
        y|Y|yes|YES|Yes) return 0 ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# 1. what this step changes (Plan 15 item 1-1)
# ---------------------------------------------------------------------------
_g520_explain() {
    log_info 'This step rewrites /etc/hosts so GitHub domains point at fast mirrors.'
    log_info 'The previous file is backed up by the upstream installer; it may also'
    log_info 'install a systemd unit that refreshes the entries periodically.'
    log_info 'It is optional: the installed system is complete without it.'
}

# ---------------------------------------------------------------------------
# 2. prerequisites (Plan 15 items 2-3, 2-4)
# ---------------------------------------------------------------------------
_g520_check_tools() {
    if command -v git >/dev/null 2>&1; then
        log_ok 'git is available.'
    else
        log_warn 'git is missing; installing it (one package, nothing else).'
        pacman -Sy --noconfirm --needed git \
            || die 'git is required and could not be installed.'
        if ! command -v git >/dev/null 2>&1; then
            die 'git is still missing after the install attempt.'
        fi
    fi

    if command -v curl >/dev/null 2>&1; then
        log_ok 'curl is available.'
    else
        log_warn 'curl is missing; installing it.'
        pacman -Sy --noconfirm --needed curl \
            || die 'curl is required and could not be installed.'
    fi
}

# ---------------------------------------------------------------------------
# 3. source menu (Plan 15 item 2-5)
# ---------------------------------------------------------------------------
# _g520_pick_source - ask which source to try first, print its name on stdout.
# AIT_G520_SOURCE pins the choice (tests, non-interactive runs).
_g520_pick_source() {
    local name=''
    local i=1
    local answer=''
    local picked=''

    if [[ -n ${AIT_G520_SOURCE:-} ]]; then
        _g520_url "$AIT_G520_SOURCE" >/dev/null \
            || die "Unknown AIT_G520_SOURCE '${AIT_G520_SOURCE}'; expected one of: ${AIT_G520_SOURCE_ORDER[*]}."
        printf '%s\n' "$AIT_G520_SOURCE"
        return 0
    fi

    printf '\n' >&2
    log_info 'Pick a source to fetch github520-deploy from:'
    for name in "${AIT_G520_SOURCE_ORDER[@]}"; do
        printf '  %d) %s  %s\n' "$i" "$(_g520_label "$name")" "$(_g520_url "$name")" >&2
        i=$(( i + 1 ))
    done
    printf 'Source [1-5, default 1 GitCode]: ' >&2

    # An empty answer means the default.  No tty means the default too.
    if [[ ! -t 0 && ! -t 1 ]]; then
        answer=''
    else
        IFS= read -r answer || answer=''
    fi

    case "$answer" in
        '') picked='gitcode' ;;
        1|gitcode) picked='gitcode' ;;
        2|github) picked='github' ;;
        3|gitee) picked='gitee' ;;
        4|codeberg) picked='codeberg' ;;
        5|gitea) picked='gitea' ;;
        *)
            log_warn "Unrecognised choice '${answer}'; using GitCode."
            picked='gitcode'
            ;;
    esac

    printf '%s\n' "$picked"
}

# _g520_attempt_order <first> - print the chosen source first, the rest after.
_g520_attempt_order() {
    local first="$1"
    local name=''

    printf '%s\n' "$first"
    for name in "${AIT_G520_SOURCE_ORDER[@]}"; do
        [[ $name == "$first" ]] && continue
        printf '%s\n' "$name"
    done
}

# ---------------------------------------------------------------------------
# 4. fetch + verify (Plan 15 items 2-2, 2-6, 2-8)
# ---------------------------------------------------------------------------
_g520_try_clone() {
    local name="$1"
    local url=''
    local dest=''
    local errf=''

    url="$(_g520_url "$name")" || return 1
    dest="${AIT_G520_TMPDIR}/github520-deploy"
    errf="${AIT_G520_TMPDIR}/${name}.log"

    log_info "Trying ${name}: ${url}"
    # --depth 1 --single-branch keeps the download small; the 120 s cap is
    # Plan 15 item 2-5: a stalled source must not hold the whole install.
    if timeout 120 git clone --depth 1 --single-branch --branch main \
            "$url" "$dest" >"$errf" 2>&1; then
        log_ok "Fetched github520-deploy from ${name}."
        printf '%s\n' "$dest"
        return 0
    fi

    log_warn "Source ${name} failed; its log is ${errf}."
    while IFS= read -r line; do
        log_warn "  ${line}"
    done <"$errf"
    rm -rf -- "$dest"
    return 1
}

_g520_verify_clone() {
    local dir="$1"
    local entry=''

    entry="${dir}/Github520-Arch.sh"
    if [[ ! -f $entry ]]; then
        log_warn "Github520-Arch.sh is missing from ${dir}; the clone is unusable."
        return 1
    fi
    if ! bash -n "$entry" 2>/dev/null; then
        log_warn "Github520-Arch.sh does not pass bash -n; refusing to run it."
        return 1
    fi
    log_ok 'Github520-Arch.sh exists and passes bash -n.'
    return 0
}

# ---------------------------------------------------------------------------
# 5. run the upstream installer (Plan 15 item 2-7)
# ---------------------------------------------------------------------------
# GITHUB520_FROM_INSTALLER=1 is the upstream project's official entry marker:
# it skips its own 60 s countdown, so the user is not asked to confirm twice.
_g520_deploy() {
    local dir="$1"
    local rc=0

    log_info 'Running: GITHUB520_FROM_INSTALLER=1 bash Github520-Arch.sh install'
    if [[ ${AIT_G520_DRY_RUN:-} == '1' ]]; then
        log_info "[dry-run] would run: GITHUB520_FROM_INSTALLER=1 bash ${dir}/Github520-Arch.sh install"
        return 0
    fi
    if GITHUB520_FROM_INSTALLER=1 bash "${dir}/Github520-Arch.sh" install </dev/tty; then
        log_ok 'GitHub520 hosts deployed.'
        return 0
    else
        rc=$?
    fi
    log_warn "The upstream installer exited with status ${rc}."
    return 1
}

# ---------------------------------------------------------------------------
# entry point
# ---------------------------------------------------------------------------
_g520_main() {
    local first=''
    local name=''
    local dir=''
    local ok=0

    _g520_explain

    case "${AIT_G520_ASSUME:-}" in
        n|no|N|NO) log_info 'Declined (AIT_G520_ASSUME=n).'; return 0 ;;
        y|yes|Y|YES) ;;
        *) if ! _g520_ask 'Deploy GitHub520 hosts now? [y/N]: '; then
               log_info 'Declined; nothing was changed.'
               return 0
           fi ;;
    esac

    _g520_check_tools
    first="$(_g520_pick_source)"

    if [[ -z ${AIT_G520_TMPDIR:-} ]]; then
        AIT_G520_TMPDIR="$(mktemp -d "${TMPDIR:-/tmp}/github520.XXXXXX")" \
            || die 'Cannot create a temporary directory.'
        log_info "Temporary directory: ${AIT_G520_TMPDIR}"
    else
        mkdir -p -- "$AIT_G520_TMPDIR" \
            || die "Cannot create ${AIT_G520_TMPDIR}."
    fi

    while IFS= read -r name; do
        if dir="$(_g520_try_clone "$name")"; then
            if _g520_verify_clone "$dir" && _g520_deploy "$dir"; then
                ok=1
                break
            fi
            # The clone is usable but the install failed; retrying another
            # source would only run the same installer again.
            break
        fi
    done < <(_g520_attempt_order "$first")

    if (( ok == 1 )); then
        if [[ ${AIT_G520_KEEP:-} != '1' ]]; then
            rm -rf -- "$AIT_G520_TMPDIR"
            log_info 'Temporary clone removed.'
        else
            log_info "Temporary clone kept at ${AIT_G520_TMPDIR}."
        fi
        log_info 'You can re-run this step any time with:'
        log_info '  bash /var/lib/arch-auto-install/dependence/launch-github520.sh'
        return 0
    fi

    log_warn "Deployment failed; the clone is kept at ${AIT_G520_TMPDIR:-<none>} for troubleshooting."
    log_warn 'The installed system is unaffected: GitHub520 is optional.'
    log_warn 'Re-run by hand with:'
    log_warn '  bash /var/lib/arch-auto-install/dependence/launch-github520.sh'
    return 1
}

_g520_main "$@"
