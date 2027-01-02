#!/usr/bin/env bash
# tests/test_checkpoint.sh — Test checkpoint mechanism (set/reached/validate/migrate)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

export _FREEBSD_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib"
export DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="/tmp/void-test-checkpoint.log"
export DRY_RUN=1
export NON_INTERACTIVE=1

# Use temp dirs for testing (avoid touching real system)
TEST_TMPDIR="$(mktemp -d)"
export CHECKPOINT_DIR="${TEST_TMPDIR}/checkpoints"
export CHECKPOINT_DIR_SUFFIX="/tmp/freebsd-installer-checkpoints"
export MOUNTPOINT="${TEST_TMPDIR}/mnt"
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"

PASS=0
FAIL=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "${expected}" == "${actual}" ]]; then
        echo "  PASS: ${desc}"
        (( PASS++ )) || true
    else
        echo "  FAIL: ${desc} — expected '${expected}', got '${actual}'"
        (( FAIL++ )) || true
    fi
}

echo "=== Test: checkpoint_set / checkpoint_reached ==="

checkpoint_set "test_phase"
assert_eq "Checkpoint file created" "true" "$([[ -f "${CHECKPOINT_DIR}/test_phase" ]] && echo true || echo false)"
assert_eq "checkpoint_reached returns true" "true" "$(checkpoint_reached "test_phase" && echo true || echo false)"
assert_eq "Non-existent checkpoint returns false" "false" "$(checkpoint_reached "nonexistent" && echo true || echo false)"

echo ""
echo "=== Test: checkpoint_clear ==="

checkpoint_clear
assert_eq "Checkpoint dir removed" "false" "$([[ -d "${CHECKPOINT_DIR}" ]] && echo true || echo false)"
assert_eq "checkpoint_reached false after clear" "false" "$(checkpoint_reached "test_phase" && echo true || echo false)"

echo ""
echo ""
echo "=== Test: checkpoint_migrate_to_target ==="

# Reset checkpoint dir to /tmp style
CHECKPOINT_DIR="${TEST_TMPDIR}/checkpoints"
mkdir -p "${CHECKPOINT_DIR}"
checkpoint_set "disks"
checkpoint_set "rootfs_extract"

local_target="${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}"

# Migrate
checkpoint_migrate_to_target

assert_eq "CHECKPOINT_DIR updated" "${local_target}" "${CHECKPOINT_DIR}"
assert_eq "disks checkpoint migrated" "true" "$([[ -f "${local_target}/disks" ]] && echo true || echo false)"
assert_eq "rootfs_extract checkpoint migrated" "true" "$([[ -f "${local_target}/rootfs_extract" ]] && echo true || echo false)"
assert_eq "Old dir removed" "false" "$([[ -d "${TEST_TMPDIR}/checkpoints" ]] && echo true || echo false)"

echo ""
echo "=== Test: checkpoint_migrate idempotency ==="

# Second call should be a no-op (already on target)
checkpoint_migrate_to_target
assert_eq "Idempotent migrate succeeds" "true" "$(checkpoint_reached "disks" && echo true || echo false)"

# Cleanup
rm -rf "${TEST_TMPDIR}"
rm -f "${LOG_FILE}"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
