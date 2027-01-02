#!/usr/bin/env bash
# logging.sh — Logging functions with file + stderr output
source "${LIB_DIR}/protection.sh"

# Core log function
_log() {
    local level="$1" color="$2"
    shift 2
    local msg="$*"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"

    # Log to file (no colors)
    # A full /tmp is no reason to stop in the middle of a phase
    { echo "[${timestamp}] [${level}] ${msg}" >> "${LOG_FILE}"; } 2>/dev/null || true

    # Log to stderr (with colors if terminal)
    if [[ -t 2 ]]; then
        echo -e "${color}[${level}]${RESET} ${msg}" >&2
    else
        echo "[${level}] ${msg}" >&2
    fi
}

# Color codes
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[0;33m'
readonly BLUE='\033[0;34m'
readonly CYAN='\033[0;36m'
readonly BOLD='\033[1m'
readonly RESET='\033[0m'

elog() {
    _log "LOG" "${CYAN}" "$@"
}

einfo() {
    _log "INFO" "${GREEN}" "$@"
}

ewarn() {
    _log "WARN" "${YELLOW}" "$@"
}

eerror() {
    _log "ERROR" "${RED}" "$@"
}

# die — print error and exit
die() {
    eerror "$@"
    exit 1
}

# die_trace — print error with call stack and exit
die_trace() {
    local msg="$1"
    eerror "${msg}"
    eerror "--- Call stack ---"
    local i
    for ((i = 1; i < ${#BASH_SOURCE[@]}; i++)); do
        eerror "  ${BASH_SOURCE[$i]}:${BASH_LINENO[$((i - 1))]} in ${FUNCNAME[$i]:-main}"
    done
    eerror "------------------"
    exit 1
}

# init_logging — A new log. The one before it is kept: it says why the last run stopped.
#
# /tmp is open to everybody: the name can be a link to a file that matters, and it was
# emptied. Another installer that is running goes on writing to its own.
init_logging() {
    mkdir -p "$(dirname "${LOG_FILE}")"
    if [[ -n "$(_other_installer)" ]]; then
        LOG_FILE="${LOG_FILE}.$$"
    elif [[ "${LOG_FILE}" == /dev/* && -c "${LOG_FILE}" && ! -L "${LOG_FILE}" ]]; then
        return 0      # /dev/null: written to as it is, never deleted. A link to a disk is not that
    elif [[ -s "${LOG_FILE}" || -L "${LOG_FILE}" ]]; then
        # Of root, and this is --configure without: one of our own then
        if ! { rm -f "${LOG_FILE}.old" && mv -f "${LOG_FILE}" "${LOG_FILE}.old"; } 2>/dev/null; then LOG_FILE="${LOG_FILE}.$$"; fi
    fi
    rm -f "${LOG_FILE}" 2>/dev/null || true
    # noclobber: not one that somebody has put there in between
    if ! ( umask 077; set -C; : > "${LOG_FILE}" ) 2>/dev/null; then
        echo "The log ${LOG_FILE} cannot be written" >&2
        exit 1
    fi
    einfo "Logging to ${LOG_FILE}"
    if [[ -f "${LOG_FILE}.old" ]]; then einfo "The log of the run before this one: ${LOG_FILE}.old"; fi
}
