#!/usr/bin/env bash
#
# Main/Client/bootstrap.sh - fetch the installer, check it, hand over.
#
# This is not an installer.  It does three things and stops:
#   1. fetch the Arch-Auto-Install repository (git, or a tarball as fallback)
#   2. prove what was fetched is intact: commit SHA, key files, bash -n on every
#      script in the tree
#   3. exec Arch-Auto-Install.sh and get out of the way
#
# Partitioning, formatting, mounting, pacstrap, GRUB and the chroot all belong
# to Arch-Auto-Install.sh and lib/install/.  Keeping that split means this
# channel only has to be trusted for "download and verify".
#
#   curl -fsSL https://ws-catgirl.top/bootstrap.sh | bash
#   AIT_EXPECT_SHA=<sha> curl -fsSL https://ws-catgirl.top/bootstrap.sh | bash
#
# Environment variables:
#   AIT_REPO_URL    repository to fetch          (default upstream on GitHub)
#   AIT_BRANCH      branch to check out          (default main)
#   AIT_TARGET      where to put the repository  (default /root/arch-auto-install)
#   AIT_EXPECT_SHA  commit SHA that must match   (default empty = no check)
#   AIT_DRY_RUN     "1" stops before exec and prints the command instead
#   AIT_NO_COLOR    "1" disables colours (NO_COLOR and TERM=dumb do the same)
#
# Plain ASCII without a BOM: this file is piped into bash and a BOM would break
# the shebang line.

set -euo pipefail

AIT_REPO_URL="${AIT_REPO_URL:-https://github.com/Whites0cks/Arch-Auto-Install.git}"
AIT_BRANCH="${AIT_BRANCH:-main}"
AIT_TARGET="${AIT_TARGET:-/root/arch-auto-install}"
AIT_EXPECT_SHA="${AIT_EXPECT_SHA:-}"
AIT_DRY_RUN="${AIT_DRY_RUN:-}"
AIT_NO_COLOR="${AIT_NO_COLOR:-}"

# This script is normally started from a pipe, where a git credential prompt
# would wait for input that can never arrive.  Failing fast instead lets the
# tarball fallback run and, if that fails too, prints a message the user can
# act on.  Credential helpers still work; only terminal prompts are disabled.
export GIT_TERMINAL_PROMPT=0

# Entry point, shared helpers, stage 2 dispatcher and one stage module: a
# truncated download or a wrong branch shows up here before the installer can
# misbehave.
AIT_REQUIRED_FILES=(
    Arch-Auto-Install.sh
    lib/common.sh
    lib/config/main.sh
    lib/install/stage-04-disk.sh
)

# ---------------------------------------------------------------------------
# logging - stderr only, colours only on a terminal
# ---------------------------------------------------------------------------
if [[ -t 2 && ${TERM:-} != 'dumb' && -z ${NO_COLOR:-} && -z ${AIT_NO_COLOR} ]]; then
    _BS_C_RESET=$'\033[0m'
    _BS_C_INFO=$'\033[1;34m'
    _BS_C_OK=$'\033[1;32m'
    _BS_C_WARN=$'\033[1;33m'
    _BS_C_ERR=$'\033[1;31m'
else
    _BS_C_RESET=''
    _BS_C_INFO=''
    _BS_C_OK=''
    _BS_C_WARN=''
    _BS_C_ERR=''
fi

_bs_emit() {
    local colour="$1"
    local tag="$2"
    shift 2
    printf '%b[%s]%b %s\n' "$colour" "$tag" "$_BS_C_RESET" "$*" >&2
}

log_info() { _bs_emit "$_BS_C_INFO" 'INFO ' "$@"; }
log_ok() { _bs_emit "$_BS_C_OK" ' OK  ' "$@"; }
log_warn() { _bs_emit "$_BS_C_WARN" 'WARN ' "$@"; }
log_danger() { _bs_emit "$_BS_C_ERR" 'DANGER' "$@"; }

die() {
    _bs_emit "$_BS_C_ERR" 'ERROR' "$@"
    exit 1
}

# _bs_run <command...> - run it, or only print it in dry-run mode.
# Dry-run skips the package install and the exec; the fetch still happens
# because the checks below need real files to look at.
_bs_run() {
    if [[ ${AIT_DRY_RUN} == '1' ]]; then
        log_info "[dry-run] $*"
        return 0
    fi
    "$@"
}

# ---------------------------------------------------------------------------
# 1. environment
# ---------------------------------------------------------------------------
_bs_check() {
    if [[ ${EUID} -ne 0 ]]; then
        die 'This script must run as root (the installer it starts needs root).'
    fi
    if [[ ! -e /etc/arch-release ]]; then
        die 'This is not Arch Linux (no /etc/arch-release). Boot the Arch installation ISO and run this there.'
    fi

    if command -v git >/dev/null 2>&1; then
        log_ok 'git is available.'
    else
        log_warn 'git is missing; installing it (one package, nothing else).'
        _bs_run pacman -Sy --noconfirm --needed git
        if ! command -v git >/dev/null 2>&1; then
            log_warn 'git still missing after the install attempt; the tarball fallback will be used.'
        fi
    fi
}

# ---------------------------------------------------------------------------
# 2. fetch the repository
# ---------------------------------------------------------------------------
# _bs_tarball_url - derive a codeload URL from AIT_REPO_URL.
# Only the GitHub layout is derived; any other remote has no fallback and the
# original git error stands.
_bs_tarball_url() {
    local url="${AIT_REPO_URL%.git}"
    local rest=''

    case $url in
        https://github.com/*|http://github.com/*) ;;
        *) return 1 ;;
    esac

    rest="${url#*github.com/}"
    if [[ -z ${rest%%/*} || ${rest#*/} == */* || ${rest#*/} == "$rest" ]]; then
        return 1
    fi
    printf 'https://codeload.github.com/%s/tar.gz/refs/heads/%s\n' "$rest" "$AIT_BRANCH"
}

_bs_fetch_git() {
    local url="$1"

    if [[ -d ${AIT_TARGET}/.git ]]; then
        log_info "${AIT_TARGET} already holds a repository; fetching ${AIT_BRANCH} into it."
        git -C "$AIT_TARGET" fetch --depth 1 origin "$AIT_BRANCH" || return 1
        git -C "$AIT_TARGET" checkout -q FETCH_HEAD || return 1
        return 0
    fi

    if [[ -e $AIT_TARGET ]]; then
        if [[ -z $AIT_TARGET || $AIT_TARGET == '/' ]]; then
            return 1
        fi
        log_warn "${AIT_TARGET} exists but is not a git repository; deleting it and cloning again."
        rm -rf -- "$AIT_TARGET" || return 1
    fi

    mkdir -p -- "$(dirname -- "$AIT_TARGET")" || return 1
    git clone --depth 1 --branch "$AIT_BRANCH" "$url" "$AIT_TARGET" || return 1
    return 0
}

_bs_fetch_tarball() {
    local url=''
    local tmp=''
    local src=''

    url="$(_bs_tarball_url)" || return 1
    log_warn "Falling back to a tarball download: ${url}"

    tmp="$(mktemp -d)" || return 1
    if ! curl -fsSL "$url" -o "${tmp}/repo.tar.gz"; then
        rm -rf -- "$tmp"
        return 1
    fi
    if ! tar -xzf "${tmp}/repo.tar.gz" -C "$tmp"; then
        rm -rf -- "$tmp"
        return 1
    fi

    src="$(find "$tmp" -mindepth 1 -maxdepth 1 -type d -print -quit)"
    if [[ -z $src ]]; then
        rm -rf -- "$tmp"
        return 1
    fi

    rm -rf -- "$AIT_TARGET" || return 1
    mkdir -p -- "$(dirname -- "$AIT_TARGET")" || return 1
    mv -- "$src" "$AIT_TARGET" || return 1
    rm -rf -- "$tmp"
    return 0
}

_bs_acquire() {
    log_info "Fetching ${AIT_REPO_URL} (branch ${AIT_BRANCH}) into ${AIT_TARGET}."

    if command -v git >/dev/null 2>&1 && _bs_fetch_git "$AIT_REPO_URL"; then
        _BS_ACQUIRED='git'
        log_ok 'Repository fetched with git.'
    elif _bs_fetch_tarball; then
        _BS_ACQUIRED='tar'
        log_warn 'Fetched as a tarball: no git metadata, so only the file and syntax checks can run.'
    else
        die "Cannot fetch ${AIT_REPO_URL} (branch ${AIT_BRANCH}). Check the network and the URL; a private repository needs credentials git can use non-interactively."
    fi
}

# ---------------------------------------------------------------------------
# 3. prove the fetch is intact
# ---------------------------------------------------------------------------
_bs_verify_sha() {
    local actual=''

    if [[ -z $AIT_EXPECT_SHA ]]; then
        [[ $_BS_ACQUIRED == 'git' ]] || log_warn 'No AIT_EXPECT_SHA and no git metadata: nothing pins the fetched content.'
        return 0
    fi
    if [[ $_BS_ACQUIRED != 'git' ]]; then
        die "AIT_EXPECT_SHA=${AIT_EXPECT_SHA} cannot be verified: the tarball carries no commit id. Install git and run again."
    fi

    actual="$(git -C "$AIT_TARGET" rev-parse HEAD 2>/dev/null || true)"
    if [[ -z $actual ]]; then
        die "Cannot read the commit SHA of ${AIT_TARGET}."
    fi
    if [[ $actual != "$AIT_EXPECT_SHA" ]]; then
        log_danger "Expected SHA: ${AIT_EXPECT_SHA}"
        log_danger "Actual SHA  : ${actual}"
        die 'The fetched commit does not match AIT_EXPECT_SHA; refusing to run it.'
    fi
    log_ok "Commit SHA matches AIT_EXPECT_SHA: ${actual}"
}

_bs_verify_files() {
    local f=''

    for f in "${AIT_REQUIRED_FILES[@]}"; do
        if [[ ! -s ${AIT_TARGET}/${f} ]]; then
            die "${AIT_TARGET}/${f} is missing or empty; the fetch is incomplete or the branch is wrong."
        fi
    done
    log_ok "All ${#AIT_REQUIRED_FILES[@]} required files are present and not empty."
}

_bs_verify_syntax() {
    local f=''
    local out=''
    local count=0
    local bad=0

    while IFS= read -r -d '' f; do
        count=$((count + 1))
        if ! out="$(bash -n "$f" 2>&1)"; then
            bad=$((bad + 1))
            log_danger "Syntax error in ${f#"$AIT_TARGET"/}:"
            while IFS= read -r line; do
                log_danger "  ${line}"
            done <<<"$out"
        fi
    done < <(find "$AIT_TARGET" -type f -name '*.sh' -print0)

    if (( bad > 0 )); then
        die "${bad} of ${count} scripts do not parse; fix them (or fetch a known-good commit) before running the installer."
    fi
    log_ok "bash -n passed on all ${count} scripts."
}

_bs_verify() {
    log_info 'Verifying the fetched repository.'
    _bs_verify_sha
    _bs_verify_files
    _bs_verify_syntax
}

# ---------------------------------------------------------------------------
# 4. hand over
# ---------------------------------------------------------------------------
_bs_hand_over() {
    local entry="${AIT_TARGET}/Arch-Auto-Install.sh"

    log_info 'The installer takes over from here: disk, formatting, subvolumes, mounting,'
    log_info 'pacstrap, then the chroot stages, then a reboot offer.'
    log_warn 'Before you go on:'
    log_warn '  1. Do not pick the USB stick you booted from as the target disk.'
    log_warn '  2. On a dual-boot machine, tell the format stage to keep the existing ESP.'
    log_warn '  3. After the first boot run "ssh-keygen -R <host>" - the host keys are new.'

    if [[ ${AIT_DRY_RUN} == '1' ]]; then
        log_info "[dry-run] exec bash ${entry}"
        log_ok 'Dry run finished; the installer was not started.'
        return 0
    fi

    # exec, not "bash ... && exit": Ctrl-C and the exit status of the installer
    # must behave exactly as if it had been started directly.
    log_ok "Starting ${entry}"
    exec bash "$entry"
}

main() {
    log_info 'Arch-Auto-Install bootstrap: fetch, verify, hand over.'
    if [[ ${AIT_DRY_RUN} == '1' ]]; then
        log_warn 'AIT_DRY_RUN=1: the installer will not be started.'
    fi

    _bs_check
    _bs_acquire
    _bs_verify
    _bs_hand_over
}

# Sourcing the file must not start anything.  When the script arrives through a
# pipe, BASH_SOURCE[0] is empty and $0 is "bash", so the fallback keeps
# "curl | bash" working.
if [[ ${BASH_SOURCE[0]:-$0} == "$0" ]]; then
    main "$@"
fi
