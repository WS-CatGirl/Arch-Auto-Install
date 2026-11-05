#!/usr/bin/env bash
#
# lib/config/stage-11-hardware.sh - stage 11: privilege, CPU and GPU detection.
#
# Implements Plan-Main.md stage 11:
#   1. privilege check (same rules as stage 0 of the installer)
#   2. CPU detection -> $CPU
#   3. GPU detection -> $GPU
#      3-1  scan /sys/bus/pci/devices/*/class for 0x0300xx / 0x0302xx / 0x0380xx
#           (VGA / 3D / display controller) and read the matching vendor id
#      3-2  map the vendor id: 0x10de NVIDIA, 0x1002 AMD, 0x8086 Intel,
#           0x80ee VirtualBox, 0x15ad VMware
#      3-3  fall back to `lspci | grep -Ei 'VGA compatible controller|
#           3D controller|Display controller'` when sysfs yields nothing
#      3-4  write $GPU
#   4. persist both values to state/hardware.env
#
# This module is sourced by lib/config/main.sh, never executed directly.
# Coding contract (Plan-Main.md appendix J): results come back through global
# variables (_HW_*), no helper writes diagnostics to stdout, every case has a
# *) arm.  Runtime text is pure ASCII (appendix C: the TTY has no CJK fonts).

# ---------------------------------------------------------------------------
# result variables - appendix J-1, never return values through stdout
# ---------------------------------------------------------------------------
_HW_CPU=''          # Intel / AMD / Unknown
_HW_GPU=''          # NVIDIA / AMD / Intel / VirtualBox / VMware / Unknown
_HW_GPU_VENDOR=''   # raw PCI vendor id of the first display controller found
_HW_GPU_SOURCE=''   # sysfs / lspci / none - which probe answered
_HW_DISPLAYS=0      # how many display controllers were seen

# ---------------------------------------------------------------------------
# privilege
# ---------------------------------------------------------------------------
# _hw_require_root - stage 11 runs from the tty1 auto-login shell, so it must
# already be root; unlike stage 0 this never re-execs through sudo (there is no
# interactive user to ask, and sudo -i style escalation is forbidden by R9).
_hw_require_root() {
    local uid=''

    uid="$(id -u 2>/dev/null || printf '')"
    case "$uid" in
        0) return 0 ;;
        '')
            die 'Cannot determine the current uid; stage 11 needs to run as root.'
            ;;
        *)
            die "Stage 11 must run as root (current uid is ${uid}). The tty1 hook should have logged you in as root."
            ;;
    esac
}

# ---------------------------------------------------------------------------
# CPU
# ---------------------------------------------------------------------------
# _hw_detect_cpu - identical rule to stage 0: the vendor string in
# /proc/cpuinfo decides, anything that mentions neither vendor stays Unknown.
_hw_detect_cpu() {
    local raw=''

    if [[ ! -r /proc/cpuinfo ]]; then
        _HW_CPU='Unknown'
        log_warn '/proc/cpuinfo is not readable; CPU detection skipped.'
        return 0
    fi

    raw="$(grep -m1 -E '^(vendor_id|CPU implementer|Hardware)' /proc/cpuinfo 2>/dev/null || true)"

    if grep -qi 'GenuineIntel' <<<"$raw"; then
        _HW_CPU='Intel'
    elif grep -qi 'AuthenticAMD' <<<"$raw"; then
        _HW_CPU='AMD'
    else
        _HW_CPU='Unknown'
    fi

    log_ok "CPU detected: ${_HW_CPU}."
}

# ---------------------------------------------------------------------------
# GPU
# ---------------------------------------------------------------------------
# _hw_pci_vendor_name <vendor-id>
# Map a PCI vendor id to the name the rest of the installer uses.  Anything
# unknown is reported back as an empty string so the caller can decide.
_hw_pci_vendor_name() {
    local vendor="${1,,}"

    case "$vendor" in
        0x10de) printf 'NVIDIA' ;;
        0x1002) printf 'AMD' ;;
        0x8086) printf 'Intel' ;;
        0x80ee) printf 'VirtualBox' ;;
        0x15ad) printf 'VMware' ;;
        *) return 1 ;;
    esac
}

# _hw_gpu_from_sysfs - plan item 3-1 / 3-2.
# Walk every PCI device whose class is a display controller and remember the
# first vendor we can name.  Returns 1 when sysfs produced no usable answer.
_hw_gpu_from_sysfs() {
    local dev=''
    local class=''
    local vendor=''
    local name=''
    local base='/sys/bus/pci/devices'
    local seen=0

    if [[ ! -d $base ]]; then
        return 1
    fi

    for dev in "$base"/*; do
        [[ -r "${dev}/class" ]] || continue
        class="$(cat "${dev}/class" 2>/dev/null || printf '')"
        class="${class,,}"

        case "$class" in
            # 0x030000 VGA, 0x030200 3D, 0x038000 other display controller.
            # The class file is written as 0x030000 with trailing zeros; match
            # on the prefix so 0x030001..0x0300ff are covered too.
            0x0300*|0x0302*|0x0380*) ;;
            *) continue ;;
        esac

        seen=$(( seen + 1 ))

        [[ -r "${dev}/vendor" ]] || continue
        vendor="$(cat "${dev}/vendor" 2>/dev/null || printf '')"
        if [[ -z $vendor ]]; then
            continue
        fi

        if name="$(_hw_pci_vendor_name "$vendor")"; then
            _HW_DISPLAYS=$seen
            _HW_GPU_VENDOR="${vendor,,}"
            _HW_GPU="$name"
            _HW_GPU_SOURCE='sysfs'
            return 0
        fi
    done

    _HW_DISPLAYS=$seen
    return 1
}

# _hw_gpu_from_lspci - plan item 3-3.
# Fragile but works on every Arch ISO: lspci ships in pciutils, which is part
# of base.  Only the vendor keywords are trusted, never the model string.
_hw_gpu_from_lspci() {
    local line=''

    if ! command -v lspci >/dev/null 2>&1; then
        log_warn 'lspci is not available and sysfs had no usable display controller.'
        return 1
    fi

    line="$(lspci 2>/dev/null \
        | grep -Ei 'VGA compatible controller|3D controller|Display controller' \
        | head -n 1 || true)"

    if [[ -z $line ]]; then
        return 1
    fi

    case "$line" in
        *NVIDIA*|*nVidia*) _HW_GPU='NVIDIA' ;;
        *AMD*|*ATI*)       _HW_GPU='AMD' ;;
        *Intel*)           _HW_GPU='Intel' ;;
        *VirtualBox*)      _HW_GPU='VirtualBox' ;;
        *VMware*)          _HW_GPU='VMware' ;;
        *)                 return 1 ;;
    esac

    _HW_GPU_SOURCE='lspci'
    return 0
}

# _hw_detect_gpu - plan items 3-1 .. 3-4.
_hw_detect_gpu() {
    _HW_GPU=''
    _HW_GPU_VENDOR=''
    _HW_GPU_SOURCE='none'
    _HW_DISPLAYS=0

    if _hw_gpu_from_sysfs; then
        if (( _HW_DISPLAYS > 1 )); then
            log_info "Found ${_HW_DISPLAYS} display controllers; using the first one (${_HW_GPU_VENDOR})."
        fi
        log_ok "GPU detected: ${_HW_GPU} (sysfs vendor ${_HW_GPU_VENDOR})."
        return 0
    fi

    if _hw_gpu_from_lspci; then
        log_ok "GPU detected: ${_HW_GPU} (lspci fallback)."
        return 0
    fi

    _HW_GPU='Unknown'
    _HW_GPU_SOURCE='none'
    if (( _HW_DISPLAYS == 0 )); then
        log_warn 'No display controller found; GPU set to Unknown.'
        log_warn 'Stage 13 will skip driver installation for an Unknown GPU.'
    else
        log_warn "Display controller vendor ${_HW_GPU_VENDOR:-unknown} is not mapped; GPU set to Unknown."
        log_warn 'Stage 13 will skip driver installation for an Unknown GPU.'
    fi
    return 0
}

# ---------------------------------------------------------------------------
# persistence
# ---------------------------------------------------------------------------
# _hw_write_state - plan item 4.
# state/hardware.env is a plain key=value file that stage 12 and 13 source.
# Written through a temp file + mv so a crash never leaves a truncated file.
_hw_write_state() {
    local state_dir="${AIT_STAGE2_ROOT}/state"
    local file="${state_dir}/hardware.env"
    local tmp=''

    mkdir -p "$state_dir" || die "Cannot create ${state_dir}."
    tmp="${file}.tmp.$$"

    {
        printf '# Generated by stage 11 of Arch-Auto-Install. Do not edit by hand.\n'
        printf '# Re-run stage 11 to regenerate it.\n'
        printf 'CPU=%q\n' "$_HW_CPU"
        printf 'GPU=%q\n' "$_HW_GPU"
        printf 'GPU_VENDOR=%q\n' "$_HW_GPU_VENDOR"
        printf 'GPU_SOURCE=%q\n' "$_HW_GPU_SOURCE"
        printf 'DISPLAY_CONTROLLERS=%q\n' "$_HW_DISPLAYS"
    } >"$tmp" || die "Cannot write ${tmp}."

    mv -f "$tmp" "$file" || die "Cannot move ${tmp} to ${file}."

    log_ok "Hardware state written: ${file} (CPU=${_HW_CPU} GPU=${_HW_GPU})."
}

# ---------------------------------------------------------------------------
# stage entry point
# ---------------------------------------------------------------------------
# stage_11_hardware - Plan-Main.md stage 11 entry point (no arguments).
stage_11_hardware() {
    printf '\n' >&2
    log_info 'Stage 11: check privileges, detect CPU and GPU'

    _hw_require_root
    _hw_detect_cpu
    _hw_detect_gpu
    _hw_write_state

    # The installer's earlier stages exported CPU as a plain variable; stage 12
    # and 13 read the same name, so keep it in sync with what we just detected.
    CPU="$_HW_CPU"
    GPU="$_HW_GPU"
    export CPU GPU

    log_ok 'Stage 11 finished.'
}
