#!/usr/bin/env bash
#
# lib/config/stage-12-network.sh - stage 12: network and pacman repositories.
#
# Implements Plan-Main.md stage 12:
#   1. network connectivity
#      1-1  a wired interface that already has an IPv4 address means "done"
#      1-2  only wireless interfaces: print their names and ask whether to open
#           nmtui, then re-check
#      1-2.1 nmtui is a full-screen curses program and needs the real terminal;
#           the terminal is handed over for the duration of the call
#   2. /etc/pacman.conf
#      2-1  show the state of the seven repositories (enabled/disabled/absent)
#      2-2  ask about each one:
#             [core] [extra]            mandatory, always enabled
#             [multilib]                optional, default yes (stage 13 needs
#                                       lib32-* for the GPU drivers)
#             [archlinuxcn]             optional, default yes (USTC + TUNA)
#             [core-testing] [extra-testing] [multilib-testing]
#                                       optional, default no, red warning and a
#                                       second confirmation
#      2-3  append a missing section instead of uncommenting in place, and never
#           touch a section that is already enabled
#   3. when a Chinese repository was added: install archlinuxcn-keyring
#   4. pacman -Syyu --noconfirm, keeping the download progress bar visible by
#      running the command under `script -qec`
#
# This module is sourced by lib/config/main.sh, never executed directly.
# Coding contract (Plan-Main.md appendix J): results come back through global
# variables (_NET_*), no helper writes diagnostics to stdout, every case has a
# *) arm, every answer loop stops after 5 invalid replies.  Runtime text is pure
# ASCII (appendix C: the TTY has no CJK fonts).

# ---------------------------------------------------------------------------
# tunables
# ---------------------------------------------------------------------------
# The seven repositories stage 12 knows about, in the order they are shown.
_NET_REPOS=(core extra multilib archlinuxcn core-testing extra-testing multilib-testing)

# The two Chinese mirrors appended under [archlinuxcn].  USTC first: it is the
# one that stays reachable from a normal home connection.
_NET_CN_SERVERS=(
    'Server = https://mirrors.ustc.edu.cn/archlinuxcn/$arch'
    'Server = https://mirrors.tuna.tsinghua.edu.cn/archlinuxcn/$arch'
)

# ---------------------------------------------------------------------------
# result variables - appendix J-1
# ---------------------------------------------------------------------------
_NET_IFACE=''         # interface that carries the connection, empty if none
_NET_MODE=''          # wired / wireless / none
_NET_CN_ADDED=0       # 1 when [archlinuxcn] is enabled after stage 12
_NET_CHANGED=0        # 1 when /etc/pacman.conf was modified
_NET_UPDATE_STATUS=0  # pacman -Syyu exit status

# ---------------------------------------------------------------------------
# small helpers
# ---------------------------------------------------------------------------
# _net_pacman_conf - where pacman keeps its configuration in the new system.
# AIT_NET_PACMAN_CONF overrides the location; the test harness points it at a
# scratch copy so a test run never edits the live /etc/pacman.conf.
_net_pacman_conf() {
    printf '%s\n' "${AIT_NET_PACMAN_CONF:-/etc/pacman.conf}"
}

# _net_read_answer <prompt> <default> -> stdout, one of y / n
# Thin wrapper around read_answer so a single place enforces the y/n contract.
_net_read_yeah() {
    local prompt="$1"
    local default="$2"
    local answer=''
    local tries=0

    while (( tries < 5 )); do
        tries=$(( tries + 1 ))
        answer="$(read_answer "$prompt" "$default")"
        case "${answer,,}" in
            y|yes) printf 'y' ; return 0 ;;
            n|no)  printf 'n' ; return 0 ;;
            '')    # read_answer already substituted the default, but be safe.
                   case "$default" in
                       y|Y) printf 'y' ;;
                       *)   printf 'n' ;;
                   esac
                   return 0
                   ;;
            *)
                log_warn "Please answer y or n (got '${answer}')."
                ;;
        esac
    done

    log_warn "No valid answer after ${tries} tries; using the default '${default}'."
    case "$default" in
        y|Y) printf 'y' ;;
        *)   printf 'n' ;;
    esac
    return 0
}

# _net_fullscreen_begin / _net_fullscreen_end
# Hand the real terminal to a curses program.  Mirrors stage 4's cfdisk
# handling; common.sh has no pause_logging/resume_logging helper, so the
# fd juggling lives here.  Returns 1 when there is no controlling terminal.
_net_fullscreen_begin() {
    if ! { : </dev/tty; } 2>/dev/null; then
        return 1
    fi

    if [[ ! -t 3 ]]; then
        exec 3>/dev/tty 4>&3
    fi
    exec 5>&1 6>&2 7<&0
    exec 0</dev/tty 1>&3 2>&4
    return 0
}

_net_fullscreen_end() {
    exec 0<&7 1>&5 2>&6
    exec 5>&- 6>&- 7<&-
}

# ---------------------------------------------------------------------------
# network connectivity - plan items 1-1 .. 1-2.1
# ---------------------------------------------------------------------------
# _net_iface_ipv4 <iface> - succeeds when the interface has a global IPv4.
_net_iface_ipv4() {
    local iface="$1"

    if ! command -v ip >/dev/null 2>&1; then
        return 1
    fi

    ip -4 addr show dev "$iface" 2>/dev/null \
        | grep -q 'inet ' || return 1
    return 0
}

# _net_is_wireless <iface> - a /sys/class/net/<iface>/wireless directory means
# the device is wireless, which is the same test iw uses internally.
_net_is_wireless() {
    local iface="$1"

    [[ -d "/sys/class/net/${iface}/wireless" ]]
}

# _net_scan - remember the first wired interface with an IPv4 address, else the
# first wireless interface.  Never fails; "none" is a valid result.
_net_scan() {
    local iface=''
    local wired=''
    local wireless=''

    _NET_IFACE=''
    _NET_MODE='none'

    for iface in /sys/class/net/*; do
        [[ -e $iface ]] || continue
        iface="${iface##*/}"

        case "$iface" in
            lo) continue ;;
        esac

        # Skip interfaces that are administratively down; they cannot carry
        # traffic even if they had a lease ten minutes ago.
        if [[ -r "/sys/class/net/${iface}/operstate" ]]; then
            if [[ "$(cat "/sys/class/net/${iface}/operstate" 2>/dev/null || true)" == 'down' ]]; then
                continue
            fi
        fi

        if _net_is_wireless "$iface"; then
            [[ -z $wireless ]] && wireless="$iface"
            continue
        fi

        if _net_iface_ipv4 "$iface"; then
            [[ -z $wired ]] && wired="$iface"
            continue
        fi

        [[ -z $wired ]] && wired=''
    done

    if [[ -n $wired ]]; then
        _NET_IFACE="$wired"
        _NET_MODE='wired'
    elif [[ -n $wireless ]]; then
        _NET_IFACE="$wireless"
        _NET_MODE='wireless'
    fi
}

# _net_wired_ready - plan item 1-1.
_net_wired_ready() {
    local iface=''

    for iface in /sys/class/net/*; do
        [[ -e $iface ]] || continue
        iface="${iface##*/}"
        case "$iface" in
            lo) continue ;;
        esac
        _net_is_wireless "$iface" && continue
        if _net_iface_ipv4 "$iface"; then
            _NET_IFACE="$iface"
            _NET_MODE='wired'
            return 0
        fi
    done

    return 1
}

# _net_list_wireless - print the wireless interface names, one per line.
_net_list_wireless() {
    local iface=''

    for iface in /sys/class/net/*; do
        [[ -e $iface ]] || continue
        iface="${iface##*/}"
        case "$iface" in
            lo) continue ;;
        esac
        if _net_is_wireless "$iface"; then
            printf '%s\n' "$iface"
        fi
    done
}

# _net_open_nmtui - plan item 1-2.1.  Returns 1 when no terminal is available.
_net_open_nmtui() {
    local status=0

    if ! command -v nmtui >/dev/null 2>&1; then
        log_warn 'nmtui is not installed; connect the cable or configure the network by hand.'
        return 1
    fi

    if ! _net_fullscreen_begin; then
        log_error 'No usable terminal was found (/dev/tty cannot be opened).'
        return 1
    fi

    log_info 'nmtui started; connect to a network and then quit nmtui.'
    nmtui || status=$?
    _net_fullscreen_end

    if [[ $status -ne 0 ]]; then
        log_warn "nmtui exited with status ${status}."
    fi

    return 0
}

# _net_ensure_connectivity - plan items 1-1 .. 1-2.1.
_net_ensure_connectivity() {
    local wireless_list=''
    local answer=''
    local attempt=0
    local max_attempts=3

    if _net_wired_ready; then
        log_ok "Wired connection is up on ${_NET_IFACE}; nothing to configure."
        return 0
    fi

    wireless_list="$(_net_list_wireless)"
    if [[ -z $wireless_list ]]; then
        log_warn 'No wired connection and no wireless interface; there is nothing to bring up here.'
        log_warn 'Stage 12 will try to continue with the repositories already on the ISO.'
        return 1
    fi

    log_info 'No wired connection. Wireless interfaces found:'
    while IFS= read -r line; do
        [[ -n $line ]] && log_info "  - ${line}"
    done <<<"$wireless_list"

    while (( attempt < max_attempts )); do
        attempt=$(( attempt + 1 ))

        answer="$(_net_read_yeah 'Open nmtui to connect to a wireless network now? [Y/n] ' 'y')"
        if [[ $answer != 'y' ]]; then
            log_warn 'Skipped nmtui; stage 12 continues without a network check.'
            return 1
        fi

        _net_open_nmtui || return 1

        # Re-check: nmtui may have brought up the wireless link, or the user may
        # have plugged a cable while it was open.
        if _net_wired_ready; then
            log_ok "Connection is up on ${_NET_IFACE}."
            return 0
        fi

        if _net_scan && [[ $_NET_MODE == 'wireless' ]] && _net_iface_ipv4 "$_NET_IFACE"; then
            log_ok "Wireless connection is up on ${_NET_IFACE}."
            return 0
        fi

        log_warn 'Still no IPv4 address on any interface.'
    done

    log_warn "Gave up after ${max_attempts} attempts; continuing without a verified connection."
    return 1
}

# ---------------------------------------------------------------------------
# /etc/pacman.conf - plan items 2-1 .. 2-3
# ---------------------------------------------------------------------------
# _net_repo_state <conf> <repo> -> stdout: enabled / disabled / absent
# A repository is "disabled" when its [name] header exists but is commented
# out, and "absent" when the string does not appear at all.
_net_repo_state() {
    local conf="$1"
    local repo="$2"
    local line=''

    if [[ ! -r $conf ]]; then
        printf 'absent'
        return 0
    fi

    while IFS= read -r line; do
        line="${line#"${line%%[![:space:]]*}"}"
        case "$line" in
            "[${repo}]")
                printf 'enabled'
                return 0
                ;;
            "# [${repo}]"|"#[${repo}]")
                printf 'disabled'
                return 0
                ;;
            '[archlinuxcn]')
                # Once [archlinuxcn] is reached the seven official names above
                # it are done; keep scanning only for real ends below.
                ;;
            *) ;;
        esac
    done <"$conf"

    # Second pass looks for the commented-out spelling only; the first pass may
    # have stopped early on an unrelated match.
    if grep -q -E "^[[:space:]]*#[[:space:]]*\\[${repo}\\]" "$conf" 2>/dev/null; then
        printf 'disabled'
        return 0
    fi

    if grep -q -E "^[[:space:]]*\\[${repo}\\]" "$conf" 2>/dev/null; then
        printf 'enabled'
        return 0
    fi

    printf 'absent'
}

# _net_show_repo_table <conf> - plan item 2-1.
_net_show_repo_table() {
    local conf="$1"
    local repo=''
    local state=''

    log_info "Current repository state in ${conf}:"
    for repo in "${_NET_REPOS[@]}"; do
        state="$(_net_repo_state "$conf" "$repo")"
        case "$state" in
            enabled)  log_info "  [${repo}] enabled" ;;
            disabled) log_info "  [${repo}] disabled (commented out)" ;;
            absent)   log_info "  [${repo}] absent" ;;
            *)        log_info "  [${repo}] unknown" ;;
        esac
    done
}

# _net_set_repo <conf> <repo> <enable|disable>
# Enable: flip a commented-out header to a real one, or append a whole section
# when it is absent (plan item 2-3: append, never comment in place when the
# section does not exist yet).
# Disable: comment the header and the lines of its block, but only for the
# testing repositories, which is the only case stage 12 offers.
_net_set_repo() {
    local conf="$1"
    local repo="$2"
    local action="$3"
    local tmp=''
    local state=''

    state="$(_net_repo_state "$conf" "$repo")"

    case "$action" in
        enable)
            case "$state" in
                enabled)
                    return 0
                    ;;
                disabled)
                    tmp="$(mktemp "${conf}.tmp.XXXXXX")" || die "Cannot create a temp file next to ${conf}."
                    # Symmetric to the disable branch below: walk into the
                    # commented-out block and uncomment every line that belongs
                    # to it, not just the header.  Uncommenting only the header
                    # leaves an empty section ([core-testing] with no Server and
                    # no Include), and pacman then fails with "database file for
                    # 'core-testing' does not exist".
                    awk -v repo="$repo" '
                        BEGIN { inside = 0 }
                        # the commented-out header of this repo: uncomment it and
                        # start collecting the lines that belong to the block
                        inside == 0 && $0 ~ "^[[:space:]]*#[[:space:]]*\\[" repo "\\][[:space:]]*$" {
                            sub(/^[[:space:]]*#[[:space:]]*/, "", $0)
                            inside = 1
                            print
                            next
                        }
                        # any other section header ends the block; leave it alone
                        inside == 1 && $0 ~ "^[[:space:]]*#?[[:space:]]*\\[" { inside = 0 }
                        # a blank line ends the block, otherwise the next repo
                        # would be uncommented as well
                        inside == 1 && $0 ~ "^[[:space:]]*$" { inside = 0 }
                        # an already active line means this block has real
                        # content; stop touching it
                        inside == 1 && $0 !~ "^[[:space:]]*#" { inside = 0 }
                        # a comment inside the block belongs to this repo
                        inside == 1 && $0 ~ "^[[:space:]]*#" {
                            sub(/^[[:space:]]*#[[:space:]]*/, "", $0)
                            print
                            next
                        }
                        { print }
                    ' "$conf" >"$tmp" || die "Cannot rewrite ${conf}."
                    install -m 644 "$tmp" "$conf" || die "Cannot install ${tmp} to ${conf}."
                    rm -f "$tmp"
                    _NET_CHANGED=1
                    log_ok "Enabled [${repo}] in ${conf}."
                    return 0
                    ;;
                absent)
                    # Append a complete section.  [archlinuxcn] needs its two
                    # Server lines; the official ones rely on mirrorlist.
                    {
                        printf '\n'
                        printf '[%s]\n' "$repo"
                        if [[ $repo == 'archlinuxcn' ]]; then
                            local server=''
                            for server in "${_NET_CN_SERVERS[@]}"; do
                                printf '%s\n' "$server"
                            done
                            printf 'SigLevel = Optional TrustAll\n'
                        else
                            printf 'Include = /etc/pacman.d/mirrorlist\n'
                        fi
                    } >>"$conf" || die "Cannot append [${repo}] to ${conf}."
                    _NET_CHANGED=1
                    log_ok "Appended [${repo}] to ${conf}."
                    return 0
                    ;;
                *)
                    die "Unknown state '${state}' for repository [${repo}]."
                    ;;
            esac
            ;;
        disable)
            case "$state" in
                enabled)
                    tmp="$(mktemp "${conf}.tmp.XXXXXX")" || die "Cannot create a temp file next to ${conf}."
                    # Comment every non-comment line between this header and the
                    # next section header.
                    awk -v repo="$repo" '
                        BEGIN { inside = 0 }
                        $0 ~ "^[[:space:]]*\\[" repo "\\][[:space:]]*$" { inside = 1; print "# " $0; next }
                        inside == 1 && $0 ~ "^[[:space:]]*\\[" { inside = 0 }
                        inside == 1 && $0 !~ "^[[:space:]]*#" { print "# " $0; next }
                        { print }
                    ' "$conf" >"$tmp" || die "Cannot rewrite ${conf}."
                    install -m 644 "$tmp" "$conf" || die "Cannot install ${tmp} to ${conf}."
                    rm -f "$tmp"
                    _NET_CHANGED=1
                    log_ok "Disabled [${repo}] in ${conf}."
                    return 0
                    ;;
                disabled|absent)
                    return 0
                    ;;
                *)
                    die "Unknown state '${state}' for repository [${repo}]."
                    ;;
            esac
            ;;
        *)
            die "Unknown action '${action}' for _net_set_repo."
            ;;
    esac
}

# _net_configure_repos - plan items 2-1 .. 2-3.
_net_configure_repos() {
    local conf=''
    local answer=''
    local repo=''
    local testing_repos=(core-testing extra-testing multilib-testing)
    local testing_default='n'

    conf="$(_net_pacman_conf)"

    if [[ ! -f $conf ]]; then
        die "${conf} does not exist; the chroot stage of the installer should have created it."
    fi

    _net_show_repo_table "$conf"

    # core and extra are mandatory: enable them silently, there is no question.
    _net_set_repo "$conf" core enable
    _net_set_repo "$conf" extra enable

    # multilib: default yes, because stage 13 installs lib32-* GPU libraries.
    answer="$(_net_read_yeah 'Enable [multilib]? Stage 13 needs lib32-* for the GPU drivers. [Y/n] ' 'y')"
    if [[ $answer == 'y' ]]; then
        _net_set_repo "$conf" multilib enable
    else
        _net_set_repo "$conf" multilib disable
    fi

    # archlinuxcn: default yes, with USTC + TUNA mirrors.
    answer="$(_net_read_yeah 'Enable [archlinuxcn] (USTC + TUNA mirrors)? [Y/n] ' 'y')"
    if [[ $answer == 'y' ]]; then
        _net_set_repo "$conf" archlinuxcn enable
        _NET_CN_ADDED=1
    else
        _NET_CN_ADDED=0
    fi

    # The three testing repositories: default no, explicit red warning.
    for repo in "${testing_repos[@]}"; do
        log_danger "Enabling [${repo}] lowers system stability; packages from testing can break the boot."
        answer="$(_net_read_yeah "Really enable [${repo}]? [y/N] " "$testing_default")"
        if [[ $answer == 'y' ]]; then
            answer="$(_net_read_yeah "Please confirm once more: enable [${repo}]? [y/N] " 'n')"
            if [[ $answer == 'y' ]]; then
                _net_set_repo "$conf" "$repo" enable
            fi
        else
            _net_set_repo "$conf" "$repo" disable
        fi
    done

    if (( _NET_CHANGED )); then
        log_ok "Repository configuration updated: ${conf}"
    else
        log_info "Repository configuration left unchanged: ${conf}"
    fi

    return 0
}

# ---------------------------------------------------------------------------
# keyring and full system update - plan items 3 and 4
# ---------------------------------------------------------------------------
# _net_install_keyring - plan item 3.  Only needed when [archlinuxcn] is on,
# otherwise pacman -Syyu would fail on unsigned archlinuxcn packages.
_net_install_keyring() {
    local status=0

    if (( _NET_CN_ADDED == 0 )); then
        return 0
    fi

    log_info 'Installing archlinuxcn-keyring (needed for the Chinese repository).'
    # script -qec keeps the progress bar readable; -e returns the real status.
    script -qec 'pacman -Syy --noconfirm archlinuxcn-keyring' /dev/null 2>&1 \
        | tr '\r' '\n' >&2 || status=$?

    if [[ $status -ne 0 ]]; then
        log_warn "pacman -Syy archlinuxcn-keyring failed with status ${status}."
        log_warn 'The Chinese repository will be left enabled; fix the keyring by hand later if needed.'
    else
        log_ok 'archlinuxcn-keyring installed.'
    fi

    return 0
}

# _net_system_update - plan item 4.
_net_system_update() {
    local status=0

    log_info 'Refreshing the package databases and upgrading the system.'
    log_info 'This can take a while on a fresh install.'

    # script -qec gives pacman a pty so the progress bar is not suppressed by
    # the pipe; tr turns CR into LF for the log.
    script -qec 'pacman -Syyu --noconfirm' /dev/null 2>&1 \
        | tr '\r' '\n' | tee -a "$AIT_LOG_FILE" >&2 || status=$?

    _NET_UPDATE_STATUS=$status

    if [[ $status -ne 0 ]]; then
        die "pacman -Syyu failed with status ${status}; fix the error above and run stage 12 again."
    fi

    log_ok 'System updated.'
    return 0
}

# ---------------------------------------------------------------------------
# stage entry point
# ---------------------------------------------------------------------------
# stage_12_network - Plan-Main.md stage 12 entry point (no arguments).
stage_12_network() {
    printf '\n' >&2
    log_info 'Stage 12: network connection and pacman repositories'

    # A missing network is a warning, not a fatal error: the ISO already carries
    # a working mirrorlist, and a user who unplugged the cable on purpose should
    # still get a configured system.
    if ! _net_ensure_connectivity; then
        log_warn 'Continuing without a verified network connection.'
    fi

    _net_configure_repos
    _net_install_keyring
    _net_system_update

    log_ok 'Stage 12 finished.'
}
