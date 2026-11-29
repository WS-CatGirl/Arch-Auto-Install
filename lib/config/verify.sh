#!/usr/bin/env bash
#
# lib/config/verify.sh - the read-only health check behind "arch-config verify".
#
# Implements Plan-Main.md "自检：arch-config verify" (section 1-11):
#   * read-only: no file, no log, no state marker, no question
#   * every problem is reported in one run; it never stops at the first one
#   * 8 groups / 21 checks with three verdicts: [ OK ] [WARN] [FAIL]
#   * optional components (snapper, GitHub520) are WARN when absent, never FAIL
#   * --verbose / -v adds a detail line below a check
#   * exit status: 0 all ok, 1 at least one [FAIL], 2 warnings only
#
# The report goes to stdout on purpose: Plan-Main.md section 9 keeps a copy with
# "arch-config verify > verify.txt", and "verify > /dev/null" has to be silent,
# which is only true when stdout carries the report.  This is the one entry
# point that does not follow the "everything to stderr" rule of appendix J,
# because it prints a report, not a log line.
#
# Sourced by lib/config/main.sh before the state/log directories are created,
# so a verify run creates nothing on disk.  Runtime text is pure ASCII
# (appendix C: the TTY has no CJK fonts).
#
# shellcheck shell=bash

# ---------------------------------------------------------------------------
# result variables - appendix J-1 (never return values through stdout)
# ---------------------------------------------------------------------------
_V_OK=0       # number of [ OK ] lines
_V_WARN=0     # number of [WARN] lines
_V_FAIL=0     # number of [FAIL] lines
_V_VERBOSE=0  # 1 when --verbose / -v was given

# ---------------------------------------------------------------------------
# report primitives
# ---------------------------------------------------------------------------
_v_ok()     { _V_OK=$(( _V_OK + 1 ));     printf '[ OK ]    %s\n' "$*"; }
_v_warn()   { _V_WARN=$(( _V_WARN + 1 )); printf '[WARN]    %s\n' "$*"; }
_v_fail()   { _V_FAIL=$(( _V_FAIL + 1 )); printf '[FAIL]    %s\n' "$*"; }
_v_detail() { printf '          %s\n' "$*"; }
_v_group()  { printf '\n  %s\n' "$*"; }

_v_banner() {
    printf ' %s %s - system verification\n' \
        "${AIT_NAME:-Arch-Auto-Install}" "${AIT_VERSION:-beta v0.1}"
    printf '  Read-only report. Nothing is modified.\n'
}

_v_usage() {
    printf 'usage: arch-config verify [--verbose|-v]\n' >&2
    printf '  --verbose, -v   add a detail line below each check\n' >&2
}

# ---------------------------------------------------------------------------
# GRUB / UEFI boot - 4 checks
# ---------------------------------------------------------------------------
_v_check_grub() {
    local efi="${AIT_VERIFY_EFI:-/efi}"
    local grub_bin="${efi}/EFI/GRUB/grubx64.efi"
    local fallback="${efi}/EFI/BOOT/BOOTX64.EFI"
    local cfg="${efi}/grub/grub.cfg"
    local size=''

    if [[ -s $grub_bin ]]; then
        _v_ok "GRUB EFI binary present: ${grub_bin}"
        if (( _V_VERBOSE )); then
            size=$(wc -c <"$grub_bin" 2>/dev/null || printf '?')
            _v_detail "size: ${size} bytes"
        fi
    elif [[ -e $grub_bin ]]; then
        _v_fail "GRUB EFI binary is empty: ${grub_bin}"
    else
        _v_fail "GRUB EFI binary missing: ${grub_bin}"
    fi

    if [[ -e $fallback ]]; then
        _v_ok "Fallback bootloader present: ${fallback}"
    else
        _v_fail "Fallback bootloader missing: ${fallback}"
    fi

    if command -v efibootmgr >/dev/null 2>&1; then
        if efibootmgr 2>/dev/null | grep -q 'GRUB'; then
            _v_ok 'A "GRUB" entry is present in NVRAM'
        else
            _v_fail 'No "GRUB" entry in NVRAM; boot the ISO and run efibootmgr -c or re-run stage 9'
        fi
    else
        _v_warn 'efibootmgr is not installed; cannot inspect NVRAM (BIOS boot?)'
    fi

    if [[ -r $cfg ]] && grep -q 'menuentry' "$cfg" 2>/dev/null; then
        _v_ok "GRUB configuration contains menu entries: ${cfg}"
    elif [[ -e $cfg ]]; then
        _v_fail "GRUB configuration has no menuentry: ${cfg}"
    else
        _v_fail "GRUB configuration missing: ${cfg}"
    fi
}

# ---------------------------------------------------------------------------
# fstab - 3 checks
# ---------------------------------------------------------------------------
_v_check_fstab() {
    local fstab="${AIT_VERIFY_FSTAB:-/etc/fstab}"
    local entries=0
    local points=''

    if [[ ! -r $fstab ]]; then
        _v_fail "fstab is missing: ${fstab}"
        return 0
    fi

    entries=$(awk 'NF > 0 && $1 !~ /^#/ { n++ } END { print n + 0 }' "$fstab" 2>/dev/null || printf '0')
    if [[ ${entries:-0} -gt 0 ]]; then
        _v_ok "fstab is present (${entries} entries)"
        if (( _V_VERBOSE )); then
            points=$(awk 'NF > 0 && $1 !~ /^#/ { printf "%s ", $2 }' "$fstab" 2>/dev/null || true)
            _v_detail "mount points: ${points:-none}"
        fi
    else
        _v_fail "fstab is empty (no active entries): ${fstab}"
    fi

    # Plan-Main.md lists "/ and /efi" as one check: both must be present, and a
    # missing one has to be named so the reader knows which line to add back.
    local missing_fstab=()
    if ! awk 'NF > 0 && $1 !~ /^#/ && $2 == "/" { found = 1 } END { exit !found }' "$fstab" 2>/dev/null; then
        missing_fstab+=('/')
    fi
    if ! awk 'NF > 0 && $1 !~ /^#/ && $2 == "/efi" { found = 1 } END { exit !found }' "$fstab" 2>/dev/null; then
        missing_fstab+=('/efi')
    fi
    if (( ${#missing_fstab[@]} == 0 )); then
        _v_ok 'fstab has entries for / and /efi'
    else
        _v_fail "fstab is missing entries for: ${missing_fstab[*]}"
    fi

    if awk 'NF > 0 && $1 !~ /^#/ && $2 == "/windows-efi" { found = 1 } END { exit !found }' "$fstab" 2>/dev/null; then
        _v_fail 'fstab still contains /windows-efi (the installer must filter it)'
    else
        _v_ok 'fstab has no /windows-efi entry'
    fi
}

# ---------------------------------------------------------------------------
# mounts - 2 checks
# ---------------------------------------------------------------------------
# _v_mounted <mount-point> - true when <mount-point> is mounted according to
# AIT_VERIFY_MOUNTS (default /proc/mounts, overridable for TestEnv).
_v_mounted() {
    local mounts="${AIT_VERIFY_MOUNTS:-/proc/mounts}"
    local target="$1"

    awk -v t="$target" '$2 == t { found = 1 } END { exit !found }' "$mounts" 2>/dev/null
}

_v_check_mounts() {
    local mounts="${AIT_VERIFY_MOUNTS:-/proc/mounts}"
    local mp=''
    local missing=()
    local snap_missing=()

    for mp in / /home /efi; do
        _v_mounted "$mp" || missing+=("$mp")
    done
    if (( ${#missing[@]} == 0 )); then
        _v_ok 'Essential mounts present: / /home /efi'
        if (( _V_VERBOSE )); then
            while IFS= read -r line; do
                _v_detail "$line"
            done < <(awk '$2 == "/" || $2 == "/home" || $2 == "/efi" { printf "%s (%s) type %s\n", $2, $1, $3 }' "$mounts" 2>/dev/null || true)
        fi
    else
        _v_fail "Missing mount(s): ${missing[*]}"
    fi

    for mp in /.snapshots /home/.snapshots; do
        _v_mounted "$mp" || snap_missing+=("$mp")
    done
    if (( ${#snap_missing[@]} == 0 )); then
        _v_ok 'Snapshot mounts present: /.snapshots /home/.snapshots'
    else
        _v_warn "Snapshot mount(s) absent: ${snap_missing[*]} (stage 14 may have been skipped)"
    fi
}

# ---------------------------------------------------------------------------
# snapper - 3 checks
# ---------------------------------------------------------------------------
_v_check_snapper() {
    local snap_pac="${AIT_VERIFY_SNAP_PAC:-/etc/snap-pac.ini}"
    local configs=''

    if command -v snapper >/dev/null 2>&1; then
        configs=$(snapper list-configs 2>/dev/null || true)
        if grep -qw 'root' <<<"$configs" && grep -qw 'home' <<<"$configs"; then
            _v_ok 'snapper has both root and home configurations'
        elif grep -qw 'root' <<<"$configs"; then
            _v_fail 'snapper has root but no home configuration (half-finished stage 14)'
        else
            _v_fail 'snapper is installed but has no root configuration'
        fi
    else
        _v_warn 'snapper is not installed (stage 14 was skipped)'
    fi

    if [[ -r $snap_pac ]]; then
        if grep -q '^\[home\]' "$snap_pac" 2>/dev/null; then
            _v_ok "snap-pac.ini has a [home] section: ${snap_pac}"
        else
            _v_fail "snap-pac.ini has no [home] section: ${snap_pac}"
        fi
    elif command -v snapper >/dev/null 2>&1; then
        _v_fail "snap-pac.ini is missing: ${snap_pac}"
    else
        _v_warn "snap-pac.ini is absent (stage 14 skipped)"
    fi

    if command -v grub-btrfsd >/dev/null 2>&1 || command -v grub-btrfs >/dev/null 2>&1; then
        if systemctl is-active --quiet grub-btrfsd 2>/dev/null; then
            _v_ok 'grub-btrfsd is active'
        else
            _v_fail 'grub-btrfsd is installed but not active'
        fi
    else
        _v_warn 'grub-btrfs is not installed (the snapshot menu in GRUB is unavailable)'
    fi
}

# ---------------------------------------------------------------------------
# network - 4 checks
# ---------------------------------------------------------------------------
_v_check_network() {
    local found=''

    if command -v nmcli >/dev/null 2>&1; then
        _v_ok 'NetworkManager is installed'
    else
        _v_fail 'NetworkManager is not installed (stage 12 was skipped?)'
    fi

    if systemctl is-enabled --quiet NetworkManager 2>/dev/null; then
        _v_ok 'NetworkManager is enabled at boot'
    else
        _v_fail 'NetworkManager is not enabled at boot'
    fi

    if systemctl is-active --quiet NetworkManager 2>/dev/null; then
        _v_ok 'NetworkManager is running'
    else
        _v_fail 'NetworkManager is not running'
    fi

    if command -v ip >/dev/null 2>&1; then
        found=$(ip -4 -o addr show 2>/dev/null | awk '$2 != "lo" { print $2; exit }' || true)
    fi
    if [[ -n $found ]]; then
        _v_ok "At least one non-lo interface has an IPv4 address (${found})"
    else
        _v_fail 'No non-lo interface has an IPv4 address'
    fi
}

# ---------------------------------------------------------------------------
# zram - 2 checks
# ---------------------------------------------------------------------------
_v_check_zram() {
    local zdev="${AIT_VERIFY_ZRAM:-/dev/zram0}"

    if [[ -e $zdev ]]; then
        _v_ok "zram0 device exists: ${zdev}"
        if (( _V_VERBOSE )) && command -v zramctl >/dev/null 2>&1; then
            while IFS= read -r line; do
                _v_detail "$line"
            done < <(zramctl 2>/dev/null | head -n 2 || true)
        fi
    else
        _v_fail "zram0 device is missing (stage 11 always configures it): ${zdev}"
    fi

    if command -v swapon >/dev/null 2>&1 \
        && swapon --show=NAME --noheadings 2>/dev/null | grep -qw 'zram0'; then
        _v_ok 'zram0 is in use as swap'
    else
        _v_fail 'zram0 is not in use as swap'
    fi
}

# ---------------------------------------------------------------------------
# GitHub520 (optional) - 2 checks
# ---------------------------------------------------------------------------
_v_check_github520() {
    local hosts="${AIT_VERIFY_HOSTS:-/etc/hosts}"
    local starts=0
    local ends=0

    if [[ -r $hosts ]]; then
        # grep -c already prints "0" when nothing matches (and exits 1); a
        # "|| printf '0'" would append a second zero and turn the count into
        # "0\n0", which blows up the [[ $starts -eq 0 ]] test below.
        starts=$(grep -c '^# github520 host start' "$hosts" 2>/dev/null) || starts=0
        ends=$(grep -c '^# github520 host end' "$hosts" 2>/dev/null) || ends=0
    fi
    starts=${starts:-0}
    ends=${ends:-0}

    if [[ $starts -eq 0 && $ends -eq 0 ]]; then
        _v_warn 'No GitHub520 block in /etc/hosts (stage 15 was skipped)'
    elif [[ $starts -eq 1 && $ends -eq 1 ]]; then
        _v_ok 'GitHub520 block is present and well-formed'
    else
        _v_fail "GitHub520 markers are unbalanced (start=${starts}, end=${ends})"
    fi

    if systemctl is-enabled --quiet github520-update.timer 2>/dev/null; then
        _v_ok 'github520-update.timer is enabled'
    else
        _v_warn 'github520-update.timer is not enabled (optional feature)'
    fi
}

# ---------------------------------------------------------------------------
# system state - 1 check (+ verbose failed-unit list)
# ---------------------------------------------------------------------------
_v_check_system() {
    local state=''
    local failed=''
    local line=''

    state=$(systemctl is-system-running 2>/dev/null || true)
    case "$state" in
        running)
            _v_ok 'systemd reports the system as running'
            ;;
        degraded)
            _v_fail 'systemd reports the system as degraded'
            ;;
        '')
            _v_warn 'systemctl is-system-running is unavailable or returned nothing'
            ;;
        *)
            _v_warn "systemd state is '${state}'"
            ;;
    esac

    if (( _V_VERBOSE )); then
        failed=$(systemctl --failed --no-legend 2>/dev/null || true)
        if [[ -n $failed ]]; then
            while IFS= read -r line; do
                [[ -n $line ]] || continue
                _v_detail "failed unit: ${line}"
            done <<<"$failed"
        fi
    fi
}

# ---------------------------------------------------------------------------
# summary - returns the documented exit status
# ---------------------------------------------------------------------------
_v_summary() {
    local total=$(( _V_OK + _V_WARN + _V_FAIL ))
    local result=''

    printf '\n  ------------------------------------------------------------\n'
    printf '  %d checks: %d ok, %d warnings, %d failures\n' \
        "$total" "$_V_OK" "$_V_WARN" "$_V_FAIL"

    if (( _V_FAIL > 0 )); then
        result='PROBLEMS FOUND - one or more [FAIL] checks need attention.'
    elif (( _V_WARN > 0 )); then
        result='HEALTHY WITH WARNINGS - [WARN] usually means an optional step was skipped.'
    else
        result='HEALTHY - every check passed.'
    fi
    printf '  Result: %s\n' "$result"

    if (( _V_FAIL > 0 )); then
        return 1
    elif (( _V_WARN > 0 )); then
        return 2
    fi
    return 0
}

# ---------------------------------------------------------------------------
# public entry point
# ---------------------------------------------------------------------------
# run_verify [verify] [--verbose|-v]
# Returns 0 (healthy), 1 (at least one FAIL), 2 (warnings only) or 64 (usage).
run_verify() {
    local arg=''

    for arg in "$@"; do
        case "$arg" in
            verify)
                ;;
            --verbose|-v)
                _V_VERBOSE=1
                ;;
            -h|--help)
                _v_usage
                return 0
                ;;
            *)
                printf '[ERROR ] Unknown argument: %s\n' "$arg" >&2
                _v_usage
                return 64
                ;;
        esac
    done

    _V_OK=0
    _V_WARN=0
    _V_FAIL=0

    _v_banner

    _v_group 'GRUB / UEFI boot'
    _v_check_grub

    _v_group 'fstab'
    _v_check_fstab

    _v_group 'mounts'
    _v_check_mounts

    _v_group 'snapper'
    _v_check_snapper

    _v_group 'network'
    _v_check_network

    _v_group 'zram'
    _v_check_zram

    _v_group 'GitHub520 (optional)'
    _v_check_github520

    _v_group 'system state'
    _v_check_system

    _v_summary
}
