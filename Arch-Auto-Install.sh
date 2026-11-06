#!/usr/bin/env bash
#
# Arch-Auto-Install - stage 1 entry point (runs inside the Arch Live ISO).
#
# All runtime messages MUST be pure ASCII: the installer runs on a TTY that
# has no CJK fonts.  See Config/Main/Plan-Main.md appendix C.
#
# Stage 1 responsibilities are described in Plan-Main.md stages 0-10.

set -o errexit
set -o nounset
set -o pipefail

AIT_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly AIT_ROOT
AIT_LIB="${AIT_ROOT}/lib"
readonly AIT_LIB
AIT_NAME="Arch-Auto-Install"
readonly AIT_NAME
AIT_VERSION="beta v0.1"
readonly AIT_VERSION

export AIT_ROOT AIT_LIB AIT_NAME AIT_VERSION

# ---------------------------------------------------------------------------
# Stage 1 log
# ---------------------------------------------------------------------------
# AIT_LOG_FILE must exist before anything can fail.  lib/config/main.sh only
# sets it for stage 2, so during stage 1 it used to stay empty and every stage
# wrote to the tty only: the 2026/11/06 real-machine run left no file to read
# afterwards and had to be debugged from the source.  The live ISO keeps /var/log
# in a tmpfs, so the file disappears on reboot - that is acceptable, being able
# to "tail" it right after a failure is what matters.
#
# Never fatal: a read-only or full filesystem must not stop the installer, it
# only costs us the log.
AIT_LOG_DIR='/var/log/arch-auto-install'
AIT_LOG_FILE="${AIT_LOG_FILE:-${AIT_LOG_DIR}/stage1-$(date '+%Y%m%d-%H%M%S').log}"
readonly AIT_LOG_DIR

if ! mkdir -p "$AIT_LOG_DIR" 2>/dev/null; then
    printf '[WARN  ] Cannot create %s; stage 1 output will not be logged to disk.\n' "$AIT_LOG_DIR" >&2
    AIT_LOG_FILE=''
elif ! : >>"$AIT_LOG_FILE" 2>/dev/null; then
    printf '[WARN  ] Cannot write %s; stage 1 output will not be logged to disk.\n' "$AIT_LOG_FILE" >&2
    AIT_LOG_FILE=''
else
    printf '[INFO  ] Stage 1 log: %s\n' "$AIT_LOG_FILE" >&2
fi
export AIT_LOG_FILE

# shellcheck source=lib/common.sh
source "${AIT_LIB}/common.sh"
# shellcheck source=lib/install/main.sh
source "${AIT_LIB}/install/main.sh"

main_install "$@"
