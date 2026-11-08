#!/usr/bin/env bash
#
# lib/config/stage-14-snapshot.sh - stage 14: snapper snapshots.
#
# Implements Plan-Main.md chapter 14 (lines 746-782):
#   1-1  install snapper, snap-pac, btrfs-assistant, grub-btrfs, inotify-tools
#   5-1  ALLOW_GROUPS="wheel" on both snapper configurations
#   5-2  dependence/snap-pac.ini -> /etc/snap-pac.ini
#   5-3  filesystem UUID of / (findmnt first, blkid as a fallback)
#   5-4  dependence/btrfs-assistant.conf -> /etc/btrfs-assistant.conf with
#        EVERY $ROOT_UUID placeholder replaced (awk gsub, not one substitution)
#   6-1  grub-btrfsd.service enabled
#   7-3  snapper -c root list / snapper -c home list prove the setup works
#
# Why the configurations are written directly instead of through
# "snapper -c <name> create-config <dir>":
#
#   create-config insists on creating its own ".snapshots" subvolume.  Plan
#   steps 2 and 4 work around that by unmounting the pre-made @snapshots
#   subvolume, letting snapper create a fresh one, then deleting snapper's
#   subvolume and mounting @snapshots back.  Each of those steps can delete a
#   subvolume, and none of them can be exercised from a fake root.
#
#   Stage 6 already mounted @snapshots on /.snapshots and @home_snapshots on
#   /home/.snapshots, which is exactly the layout snapper expects
#   (SUBVOLUME plus a .snapshots directory inside it).  Writing the config
#   files directly therefore produces the same end state without touching any
#   subvolume, and it is idempotent: a second run rewrites nothing.
#
# This module is sourced by lib/config/main.sh, never executed directly.
# Coding contract (Plan-Main.md appendix J): results come back through global
# variables (_SNAP14_*), no helper writes diagnostics to stdout, every case has
# a *) arm.  Runtime text is pure ASCII (appendix C: the TTY has no CJK fonts).

# ---------------------------------------------------------------------------
# locations - AIT_SNAP14_ETC exists so a test can point the whole stage at a
# fake root; the real run always uses /etc (stage 12 uses the same idea with
# AIT_NET_PACMAN_CONF).
# ---------------------------------------------------------------------------
AIT_SNAP14_ETC="${AIT_SNAP14_ETC:-/etc}"
AIT_SNAP14_SNAPPER_CONF_DIR="${AIT_SNAP14_ETC}/snapper/configs"
AIT_SNAP14_SNAP_PAC_CONF="${AIT_SNAP14_ETC}/snap-pac.ini"
AIT_SNAP14_ASSISTANT_CONF="${AIT_SNAP14_ETC}/btrfs-assistant.conf"

# Plan 14 item 1-1.  grub-btrfs and inotify-tools are needed by grub-btrfsd,
# which item 6-1 enables; they are installed here so stage 14 stays one unit.
AIT_SNAP14_PACKAGES=(
    snapper
    snap-pac
    btrfs-assistant
    grub-btrfs
    inotify-tools
)

# Retention.  TIMELINE_CREATE is off on purpose (task note 5-5 and the stage
# contract): snapshots are taken by snap-pac around pacman transactions, not by
# the clock, so a timeline timer would only create noise.  The number limits
# still apply, and they are what snap-pac's cleanup_algorithm=number uses.
AIT_SNAP14_NUMBER_LIMIT='10'
AIT_SNAP14_NUMBER_LIMIT_IMPORTANT='10'

# ---------------------------------------------------------------------------
# result variables - appendix J-1
# ---------------------------------------------------------------------------
_SNAP14_UUID=''        # filesystem UUID of the btrfs volume
_SNAP14_PACKAGES=''    # installed / already-installed
_SNAP14_ROOT_CONF=''   # written / updated / kept
_SNAP14_HOME_CONF=''
_SNAP14_SNAP_PAC=''    # written / kept
_SNAP14_ASSISTANT=''   # written / kept
_SNAP14_TIMERS=''      # enabled / skipped
_SNAP14_WRITE_RESULT=''  # written / kept, set by _snap14_write_snapper_conf
_SNAP14_REPO_FILE=''     # template path found by _snap14_repo_file
_SNAP14_SEARCHED=''      # the paths _snap14_repo_file actually tried

# UUID shape used by both the resolver and the verification step.
AIT_SNAP14_UUID_RE='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

# ---------------------------------------------------------------------------
# preflight
# ---------------------------------------------------------------------------
# _snap14_require_var - refuse to run when the dispatcher did not set what this
# stage needs.  Naming the missing variable is the whole point: a bare
# "unbound variable" from set -u would not tell the operator which one.
_snap14_require_var() {
    local name=''
    local value=''

    for name in AIT_STAGE2_ROOT AIT_SNAP14_ETC; do
        case "$name" in
            AIT_STAGE2_ROOT) value="${AIT_STAGE2_ROOT:-}" ;;
            AIT_SNAP14_ETC) value="${AIT_SNAP14_ETC:-}" ;;
            *)
                die "Internal error: _snap14_require_var does not know ${name}."
                ;;
        esac
        if [[ -z $value ]]; then
            die "Stage 14 needs ${name}, but it is empty. Run it through lib/config/main.sh."
        fi
    done

    if [[ ! -d ${AIT_STAGE2_ROOT} ]]; then
        die "Stage 14 needs AIT_STAGE2_ROOT to exist; ${AIT_STAGE2_ROOT} is not a directory."
    fi
}

# _snap14_require_root - stage 2 runs from the tty1 auto-login shell as root.
_snap14_require_root() {
    local uid=''

    uid="$(id -u 2>/dev/null || printf '')"
    case "$uid" in
        0) return 0 ;;
        '')
            die 'Cannot determine the current uid; stage 14 needs to run as root.'
            ;;
        *)
            die "Stage 14 must run as root (current uid is ${uid})."
            ;;
    esac
}

# _snap14_repo_file <relative path>
# Print the repository copy of a template.  Both stage 8 and stage 9 stage the
# whole repository (dependence/ included), so ${AIT_STAGE2_ROOT}/dependence is
# the only place that has to be searched.  The searched paths are recorded so a
# failure can name them instead of printing an empty placeholder such as the
# "//dependence/grub" bug fixed in t82.
_snap14_repo_file() {
    local rel="$1"
    local candidate="${AIT_STAGE2_ROOT}/${rel}"

    _SNAP14_REPO_FILE=''
    _SNAP14_SEARCHED="$candidate"
    if [[ -s $candidate ]]; then
        _SNAP14_REPO_FILE="$candidate"
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# item 1-1
# ---------------------------------------------------------------------------
_snap14_install_packages() {
    local pkg=''
    local missing=0

    if ! command -v pacman >/dev/null 2>&1; then
        die 'pacman is not available; stage 14 cannot install snapper.'
    fi

    log_info "Stage 14: installing ${AIT_SNAP14_PACKAGES[*]}"
    # --needed makes the call a no-op for packages that are already there, so a
    # second run does not reinstall anything.
    if ! pacman -S --needed --noconfirm "${AIT_SNAP14_PACKAGES[@]}" >&2; then
        die "pacman failed to install ${AIT_SNAP14_PACKAGES[*]}."
    fi

    for pkg in "${AIT_SNAP14_PACKAGES[@]}"; do
        if ! pacman -Q "$pkg" >/dev/null 2>&1; then
            missing=$(( missing + 1 ))
            log_warn "Package ${pkg} is still not installed after pacman returned 0."
        fi
    done

    if (( missing > 0 )); then
        die "${missing} package(s) are missing after the install; snapper would not work."
    fi
    _SNAP14_PACKAGES='installed'
    log_ok 'Snapshot packages are installed'
}

# ---------------------------------------------------------------------------
# item 5-3
# ---------------------------------------------------------------------------
# _snap14_resolve_uuid - the UUID btrfs-assistant must see.
# Plan 5-3-1 insists on the FILESYSTEM uuid (the one genfstab -U writes into
# fstab), never a PARTUUID.  ROOT_UUID wins when an earlier stage exported it;
# otherwise ask findmnt, then blkid.
_snap14_resolve_uuid() {
    local uuid=''
    local src=''
    local UUID_RE="$AIT_SNAP14_UUID_RE"

    uuid="${ROOT_UUID:-}"
    if [[ -n $uuid ]]; then
        log_info "Using ROOT_UUID exported by an earlier stage: ${uuid}"
    fi

    if [[ -z $uuid ]] && command -v findmnt >/dev/null 2>&1; then
        uuid="$(findmnt -n -o UUID --target / 2>/dev/null || true)"
        [[ -n $uuid ]] && log_info "Filesystem UUID of / from findmnt: ${uuid}"
    fi

    if [[ -z $uuid ]] && command -v blkid >/dev/null 2>&1 && command -v findmnt >/dev/null 2>&1; then
        src="$(findmnt -n -o SOURCE --target / 2>/dev/null || true)"
        if [[ -n $src ]]; then
            uuid="$(blkid -s UUID -o value -- "$src" 2>/dev/null || true)"
            [[ -n $uuid ]] && log_info "Filesystem UUID of ${src} from blkid: ${uuid}"
        fi
    fi

    if [[ -z $uuid ]]; then
        die 'Cannot determine the filesystem UUID of /; btrfs-assistant.conf cannot be written.'
    fi

    if [[ ! $uuid =~ $UUID_RE ]]; then
        die "The filesystem UUID '${uuid}' does not look like a UUID; refusing to write it."
    fi

    _SNAP14_UUID="$uuid"
}

# ---------------------------------------------------------------------------
# items 3-1, 3-2, 5-1, 5-5 - snapper configurations
# ---------------------------------------------------------------------------
# _snap14_snapper_body <subvolume> - print a complete snapper configuration.
# The keys are the ones shipped in /etc/snapper/config-templates/default;
# leaving a key out makes snapper fall back to its built-in default, which is
# how a half-written file stays silently wrong, so the whole file is written.
_snap14_snapper_body() {
    local subvolume="$1"

    cat <<SNAPPEREOF
SUBVOLUME="${subvolume}"
FSTYPE="btrfs"
QGROUP=""
SPACE_LIMIT="0.5"
FREE_LIMIT="0.2"
ALLOW_USERS=""
ALLOW_GROUPS="wheel"
SYNC_ACL="no"
BACKGROUND_COMPARISON="yes"
NUMBER_CLEANUP="yes"
NUMBER_MIN_AGE="1800"
NUMBER_LIMIT="${AIT_SNAP14_NUMBER_LIMIT}"
NUMBER_LIMIT_IMPORTANT="${AIT_SNAP14_NUMBER_LIMIT_IMPORTANT}"
TIMELINE_CREATE="no"
TIMELINE_CLEANUP="yes"
TIMELINE_MIN_AGE="1800"
TIMELINE_LIMIT_HOURLY="10"
TIMELINE_LIMIT_DAILY="10"
TIMELINE_LIMIT_WEEKLY="0"
TIMELINE_LIMIT_MONTHLY="10"
TIMELINE_LIMIT_YEARLY="10"
EMPTY_PRE_POST_CLEANUP="yes"
EMPTY_PRE_POST_MIN_AGE="1800"
SNAPPEREOF
}

# _snap14_write_snapper_conf <name> <subvolume>
# Idempotent: when the file already holds exactly this content nothing is
# written.  Result goes to _SNAP14_WRITE_RESULT (written / kept).
_snap14_write_snapper_conf() {
    local name="$1"
    local subvolume="$2"
    local target="${AIT_SNAP14_SNAPPER_CONF_DIR}/${name}"
    local tmp=''

    _SNAP14_WRITE_RESULT=''
    mkdir -p -- "$AIT_SNAP14_SNAPPER_CONF_DIR" \
        || die "Cannot create ${AIT_SNAP14_SNAPPER_CONF_DIR}."

    tmp="$(mktemp "${AIT_SNAP14_SNAPPER_CONF_DIR}/.${name}.XXXXXX")" \
        || die "Cannot create a temporary file in ${AIT_SNAP14_SNAPPER_CONF_DIR}."

    if ! _snap14_snapper_body "$subvolume" >"$tmp"; then
        rm -f -- "$tmp"
        die "Cannot write the snapper configuration for ${name}."
    fi

    if [[ -f $target ]] && cmp -s -- "$tmp" "$target"; then
        rm -f -- "$tmp"
        _SNAP14_WRITE_RESULT='kept'
        log_info "${target} is already up to date."
        return 0
    fi

    chmod 644 -- "$tmp" || true
    if ! mv -f -- "$tmp" "$target"; then
        rm -f -- "$tmp"
        die "Cannot move the snapper configuration into ${target}."
    fi
    _SNAP14_WRITE_RESULT='written'
    log_ok "${target} written (SUBVOLUME=\"${subvolume}\")"
}

# _snap14_snapper_configs
_snap14_snapper_configs() {
    _snap14_write_snapper_conf 'root' '/'
    _SNAP14_ROOT_CONF="$_SNAP14_WRITE_RESULT"

    _snap14_write_snapper_conf 'home' '/home'
    _SNAP14_HOME_CONF="$_SNAP14_WRITE_RESULT"
}

# ---------------------------------------------------------------------------
# item 5-2 - snap-pac.ini
# ---------------------------------------------------------------------------
# _snap14_install_snap_pac
_snap14_install_snap_pac() {
    local src=''
    local dst="$AIT_SNAP14_SNAP_PAC_CONF"

    _SNAP14_SNAP_PAC=''
    if ! _snap14_repo_file 'dependence/snap-pac.ini'; then
        die "Cannot find dependence/snap-pac.ini; looked in ${_SNAP14_SEARCHED}."
    fi
    src="$_SNAP14_REPO_FILE"

    mkdir -p -- "$AIT_SNAP14_ETC" || die "Cannot create ${AIT_SNAP14_ETC}."

    if [[ -f $dst ]] && cmp -s -- "$src" "$dst"; then
        _SNAP14_SNAP_PAC='kept'
        log_info "${dst} is already up to date."
        return 0
    fi

    install -m 644 -- "$src" "$dst" \
        || die "Cannot install ${src} as ${dst}."

    if ! grep -q '^\[home\]' "$dst"; then
        log_warn "${dst} has no [home] section; home snapshots would be off."
    fi
    _SNAP14_SNAP_PAC='written'
    log_ok "${dst} installed from dependence/snap-pac.ini"
}

# ---------------------------------------------------------------------------
# item 5-4 - btrfs-assistant.conf, every $ROOT_UUID replaced
# ---------------------------------------------------------------------------
# _snap14_install_assistant_conf
# The template has TWO placeholders (root and home share one btrfs volume, so
# both lines carry the same UUID).  gsub replaces every occurrence; a plain
# "first match only" substitution leaves home pointing at the literal
# "$ROOT_UUID", which btrfs-assistant silently ignores - the config looks
# written but the home mapping is dead.  The post-write check therefore asserts
# both facts: no placeholder survives, and the UUID appears exactly twice.
_snap14_install_assistant_conf() {
    local src=''
    local dst="$AIT_SNAP14_ASSISTANT_CONF"
    local tmp=''
    local left=0
    local hits=0

    _SNAP14_ASSISTANT=''
    if ! _snap14_repo_file 'dependence/btrfs-assistant.conf'; then
        die "Cannot find dependence/btrfs-assistant.conf; looked in ${_SNAP14_SEARCHED}."
    fi
    src="$_SNAP14_REPO_FILE"

    mkdir -p -- "$AIT_SNAP14_ETC" || die "Cannot create ${AIT_SNAP14_ETC}."
    tmp="$(mktemp "${AIT_SNAP14_ETC}/.btrfs-assistant.conf.XXXXXX")" \
        || die "Cannot create a temporary file in ${AIT_SNAP14_ETC}."

    # No "--" before the file name: this awk (gawk and mawk alike) treats a
    # bare -- as an input file, which is how the first run of this stage died
    # with "cannot open file `--'".  The template path never starts with a dash.
    if ! awk -v uuid="$_SNAP14_UUID" '{ gsub(/\$ROOT_UUID/, uuid); print }' \
        "$src" >"$tmp"; then
        rm -f -- "$tmp"
        die "Cannot substitute the root UUID in ${src}."
    fi

    left="$(grep -c -F '$ROOT_UUID' -- "$tmp" 2>/dev/null || true)"
    hits="$(grep -c -F -- "$_SNAP14_UUID" "$tmp" 2>/dev/null || true)"
    if [[ $left != '0' ]]; then
        rm -f -- "$tmp"
        die "The btrfs-assistant template still has ${left} unresolved \$ROOT_UUID placeholder(s)."
    fi
    if [[ $hits != '2' ]]; then
        rm -f -- "$tmp"
        die "Expected 2 root/homed UUID entries in btrfs-assistant.conf, found ${hits}; the template changed."
    fi

    if [[ -f $dst ]] && cmp -s -- "$tmp" "$dst"; then
        rm -f -- "$tmp"
        _SNAP14_ASSISTANT='kept'
        log_info "${dst} is already up to date."
        return 0
    fi

    chmod 644 -- "$tmp" || true
    if ! mv -f -- "$tmp" "$dst"; then
        rm -f -- "$tmp"
        die "Cannot move the btrfs-assistant configuration into ${dst}."
    fi
    _SNAP14_ASSISTANT='written'
    log_ok "${dst} written (2 UUID entries: root + home)"
}

# ---------------------------------------------------------------------------
# items 6-1, and the cleanup timer
# ---------------------------------------------------------------------------
# _snap14_timers
# snapper-cleanup.timer is enabled unconditionally: NUMBER_CLEANUP="yes" is what
# removes old snap-pac snapshots, so without it the snapshots accumulate
# forever.  snapper-timeline.timer is NOT enabled because TIMELINE_CREATE="no";
# the timer would fire every hour and do nothing.
_snap14_timers() {
    local unit=''
    local failed=0

    if ! command -v systemctl >/dev/null 2>&1; then
        log_warn 'systemctl is not available; the snapper and grub-btrfs units were not enabled.'
        _SNAP14_TIMERS='skipped'
        return 0
    fi

    for unit in snapper-cleanup.timer grub-btrfsd.service; do
        if systemctl enable --now "$unit" >&2; then
            log_ok "${unit} enabled"
        else
            failed=$(( failed + 1 ))
            log_warn "systemctl could not enable ${unit}."
        fi
    done

    if (( failed > 0 )); then
        die "${failed} unit(s) could not be enabled; snapshots would not be maintained."
    fi
    log_info 'snapper-timeline.timer is not enabled: TIMELINE_CREATE="no", snap-pac takes the snapshots.'
    _SNAP14_TIMERS='enabled'
}

# ---------------------------------------------------------------------------
# item 7-3
# ---------------------------------------------------------------------------
# _snap14_verify - snapper must be able to read both configurations.
# An empty list is a pass: what is checked here is that snapper accepts the
# configuration, not that a snapshot exists.
_snap14_verify() {
    local name=''
    local errf=''

    if ! command -v snapper >/dev/null 2>&1; then
        die 'snapper is not available; the configuration cannot be verified.'
    fi

    errf="$(mktemp "${TMPDIR:-/tmp}/snapper-verify.XXXXXX")" \
        || die 'Cannot create a temporary file to capture snapper output.'

    for name in root home; do
        if ! snapper -c "$name" list >/dev/null 2>"$errf"; then
            log_error "snapper -c ${name} list failed; its stderr was:"
            while IFS= read -r line; do
                log_error "  ${line}"
            done <"$errf"
            rm -f -- "$errf"
            die "snapper cannot use the '${name}' configuration."
        fi
        log_ok "snapper -c ${name} list works"
    done

    rm -f -- "$errf"
}

# ---------------------------------------------------------------------------
# entry point
# ---------------------------------------------------------------------------
stage_14_snapshot() {
    _snap14_require_var
    _snap14_require_root

    printf '\n' >&2
    log_info 'Stage 14: snapper snapshots (snap-pac + btrfs-assistant)'

    _snap14_resolve_uuid
    _snap14_install_packages
    _snap14_snapper_configs
    _snap14_install_snap_pac
    _snap14_install_assistant_conf
    _snap14_timers
    _snap14_verify

    log_ok 'Stage 14 finished: root and home snapshots are configured'
    log_info "snapper configs: ${_SNAP14_ROOT_CONF} / ${_SNAP14_HOME_CONF}; snap-pac: ${_SNAP14_SNAP_PAC}; btrfs-assistant: ${_SNAP14_ASSISTANT}"
}
