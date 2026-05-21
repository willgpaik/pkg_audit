#!/bin/bash
# Script: pkg_audit.sh
# Description: Audit RPM package consistency across cluster nodes.
#              Supports single-pair comparison or full partition sweep.
# Author: Ghanghoon "Will" Paik
# Updated: May 2026
# Version: v1.0
#
# Prerequisites:
#   - SSH public key authentication required between nodes
#   - If SSH requires sudo on your cluster, use the --sudo flag
#   - GNU Parallel (optional, falls back to xargs -P if unavailable)
#
# Usage:
#   Single comparison:   ./pkg_audit.sh -b <BASELINE> -t <TARGET>
#   Partition sweep:     ./pkg_audit.sh -p <PARTITION>
#   Options:
#     -b  Baseline node (required for single mode)
#     -t  Target node   (required for single mode)
#     -p  Slurm partition name (enables sweep mode)
#     -j  Parallel jobs (default: 1, use carefully on login nodes)
#     -o  Output directory for diff reports (default: ./pkg_audit_reports)
#     -s  Use sudo for SSH (needed on some clusters)
#     -v  Verbose: print full diff to terminal in addition to summary
#     -h  Show this help

# ===== Color Codes =====
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# ===== Defaults =====
BASELINE_HOST=""
TARGET_HOST=""
PARTITION=""
PARALLEL_JOBS=1
OUTPUT_DIR="./pkg_audit_reports"
VERBOSE=false
SWEEP_MODE=false
USE_SUDO=false

# ===== Usage =====
usage() {
    # Print only the file header block (up to first non-comment line)
    awk '/^# Script:/{found=1} found && /^#/{print} found && /^[^#]/{exit}' "$0" \
        | sed 's/^# \{0,1\}//'
    exit 0
}

# ===== Argument Parsing =====
# Handle long options before getopts (getopts only supports single-dash flags)
for arg in "$@"; do
    case "$arg" in
        --help)    usage ;;
        --version) grep '^# Version:' "$0" | sed 's/^# //'; exit 0 ;;
    esac
done

while getopts "b:t:p:j:o:svh" opt; do
    case $opt in
        b) BASELINE_HOST="$OPTARG" ;;
        t) TARGET_HOST="$OPTARG" ;;
        p) PARTITION="$OPTARG"; SWEEP_MODE=true ;;
        j) PARALLEL_JOBS="$OPTARG" ;;
        o) OUTPUT_DIR="$OPTARG" ;;
        s) USE_SUDO=true ;;
        v) VERBOSE=true ;;
        h) usage ;;
        *) usage ;;
    esac
done

# ===== Resolve SSH command =====
if $USE_SUDO; then
    SSH_CMD="sudo ssh"
else
    SSH_CMD="ssh"
fi

# ===== Validation =====
if ! $SWEEP_MODE && { [[ -z "$BASELINE_HOST" ]] || [[ -z "$TARGET_HOST" ]]; }; then
    echo -e "${RED}[ERROR] Single mode requires -b and -t.${NC}"
    usage
fi

# ===== Temp workspace =====
WORK_DIR=$(mktemp -d)
trap "rm -rf ${WORK_DIR}" EXIT

# ===== Function: Fetch package list =====
# Output format: "<name> <version>-<release>" one per line, sorted by name
fetch_packages() {
    local HOST=$1
    local OUT_FILE=$2

    if [[ "$HOST" == "$(hostname)" ]] || [[ "$HOST" == "localhost" ]]; then
        rpm -qa --queryformat '%{NAME} %{VERSION}-%{RELEASE}\n' | sort -k1,1 > "${OUT_FILE}" 2>&1
    else
        $SSH_CMD -o ConnectTimeout=5 -o BatchMode=yes -q "${HOST}" \
            "rpm -qa --queryformat '%{NAME} %{VERSION}-%{RELEASE}\n' | sort -k1,1" > "${OUT_FILE}" 2>&1
        local SSH_EXIT=$?
        if [[ $SSH_EXIT -ne 0 ]] || [[ ! -s "${OUT_FILE}" ]]; then
            echo -e "${RED}[ERROR] Failed to fetch packages from ${HOST} (exit: ${SSH_EXIT}).${NC}"
            return 1
        fi
    fi
    return 0
}

# ===== Function: Compare two nodes =====
compare_nodes() {
    local BASELINE=$1
    local TARGET=$2
    local REPORT_FILE=$3

    local BASE_PKG="${WORK_DIR}/${BASELINE}.txt"
    local TARG_PKG="${WORK_DIR}/${TARGET}.txt"

    fetch_packages "${BASELINE}" "${BASE_PKG}" || return 1
    fetch_packages "${TARGET}"   "${TARG_PKG}" || return 1

    # Extract name-only lists for set operations
    awk '{print $1}' "${BASE_PKG}" | sort > "${WORK_DIR}/${BASELINE}.names"
    awk '{print $1}' "${TARG_PKG}" | sort > "${WORK_DIR}/${TARGET}.names"

    # Three groups: baseline-only, target-only, common names
    comm -23 "${WORK_DIR}/${BASELINE}.names" "${WORK_DIR}/${TARGET}.names" > "${WORK_DIR}/only_baseline.txt"
    comm -13 "${WORK_DIR}/${BASELINE}.names" "${WORK_DIR}/${TARGET}.names" > "${WORK_DIR}/only_target.txt"
    comm -12 "${WORK_DIR}/${BASELINE}.names" "${WORK_DIR}/${TARGET}.names" > "${WORK_DIR}/common_names.txt"

    # Among common names, find version mismatches
    : > "${WORK_DIR}/version_diff.txt"
    while IFS= read -r pkg; do
        BASE_VER=$(grep "^${pkg} " "${BASE_PKG}" | awk '{print $2}')
        TARG_VER=$(grep "^${pkg} " "${TARG_PKG}" | awk '{print $2}')
        if [[ "$BASE_VER" != "$TARG_VER" ]]; then
            printf "%-40s  baseline: %-30s  target: %s\n" \
                "${pkg}" "${BASE_VER}" "${TARG_VER}" >> "${WORK_DIR}/version_diff.txt"
        fi
    done < "${WORK_DIR}/common_names.txt"

    local MISSING_COUNT=$(wc -l < "${WORK_DIR}/only_baseline.txt")
    local EXTRA_COUNT=$(wc -l < "${WORK_DIR}/only_target.txt")
    local DIFF_COUNT=$(wc -l < "${WORK_DIR}/version_diff.txt")
    local TOTAL_DIFF=$(( MISSING_COUNT + EXTRA_COUNT + DIFF_COUNT ))

    # Write report
    {
        echo "======================================================"
        echo "  Package Audit Report"
        echo "  Baseline : ${BASELINE}"
        echo "  Target   : ${TARGET}"
        echo "  Generated: $(date)"
        echo "======================================================"

        if [[ $TOTAL_DIFF -eq 0 ]]; then
            echo ""
            echo "[OK] No differences found. ${TARGET} matches baseline."
        fi

        if [[ $MISSING_COUNT -gt 0 ]]; then
            echo ""
            echo "[MISSING] ${MISSING_COUNT} package(s) in baseline but NOT in ${TARGET}:"
            echo "------------------------------------------------------"
            while IFS= read -r pkg; do
                BASE_VER=$(grep "^${pkg} " "${BASE_PKG}" | awk '{print $2}')
                printf "  %-40s  (baseline: %s)\n" "${pkg}" "${BASE_VER}"
            done < "${WORK_DIR}/only_baseline.txt"

            PKG_NAMES=$(grep -v "^gpg-pubkey$" "${WORK_DIR}/only_baseline.txt" | tr '\n' ' ')
            if [[ -n "$PKG_NAMES" ]]; then
                echo ""
                echo "  >> Quick Fix:"
                echo "  ssh ${TARGET} 'sudo dnf install -y ${PKG_NAMES}'"
            fi
        fi

        if [[ $EXTRA_COUNT -gt 0 ]]; then
            echo ""
            echo "[EXTRA] ${EXTRA_COUNT} package(s) on ${TARGET} not in baseline:"
            echo "------------------------------------------------------"
            while IFS= read -r pkg; do
                TARG_VER=$(grep "^${pkg} " "${TARG_PKG}" | awk '{print $2}')
                printf "  %-40s  (target: %s)\n" "${pkg}" "${TARG_VER}"
            done < "${WORK_DIR}/only_target.txt"
        fi

        if [[ $DIFF_COUNT -gt 0 ]]; then
            echo ""
            echo "[VERSION MISMATCH] ${DIFF_COUNT} package(s) with different versions:"
            echo "------------------------------------------------------"
            cat "${WORK_DIR}/version_diff.txt" | sed 's/^/  /'
        fi

        echo ""
        echo "======================================================"
    } > "${REPORT_FILE}"

    return $TOTAL_DIFF
}

# ===== Function: Print summary line =====
print_summary_line() {
    local TARGET=$1
    local DIFF=$2
    if [[ $DIFF -eq 0 ]]; then
        echo -e "  ${GREEN}[OK]  ${TARGET}${NC}"
    else
        echo -e "  ${RED}[DIFF]${NC} ${TARGET}  (${DIFF} issue(s))"
    fi
}

# ===== Single Mode =====
run_single() {
    echo -e "${BLUE}${BOLD}[INFO] Starting Package Audit (Single Mode)${NC}"
    echo -e "       Baseline : ${BASELINE_HOST}"
    echo -e "       Target   : ${TARGET_HOST}"
    echo -e "       SSH      : ${SSH_CMD}"
    echo "======================================================"

    local REPORT_FILE="${WORK_DIR}/report_${TARGET_HOST}.txt"
    compare_nodes "${BASELINE_HOST}" "${TARGET_HOST}" "${REPORT_FILE}"
    local DIFF=$?

    if $VERBOSE || [[ $DIFF -gt 0 ]]; then
        cat "${REPORT_FILE}"
    fi

    if [[ $DIFF -gt 0 ]]; then
        mkdir -p "${OUTPUT_DIR}"
        cp "${REPORT_FILE}" "${OUTPUT_DIR}/audit_${TARGET_HOST}.txt"
        echo -e "\n${YELLOW}Report saved: ${OUTPUT_DIR}/audit_${TARGET_HOST}.txt${NC}"
    else
        echo -e "\n${GREEN}[OK] ${TARGET_HOST} matches baseline. No report file generated.${NC}"
    fi
}

# ===== Sweep Mode =====
run_sweep() {
    if ! command -v sinfo &> /dev/null; then
        echo -e "${RED}[ERROR] sinfo not found. Is Slurm installed?${NC}"
        exit 1
    fi

    echo -e "${BLUE}${BOLD}[INFO] Fetching node list for partition: ${PARTITION}${NC}"
    NODE_LIST=$(sinfo -p "${PARTITION}" -h -o "%N" -t idle,allocated,mixed 2>/dev/null)
    if [[ -z "$NODE_LIST" ]]; then
        echo -e "${RED}[ERROR] No active nodes found in partition '${PARTITION}'.${NC}"
        exit 1
    fi

    NODES=($(scontrol show hostnames "${NODE_LIST}"))
    TOTAL=${#NODES[@]}

    echo -e "       Found ${TOTAL} active node(s): ${NODE_LIST}"
    echo -e "       SSH      : ${SSH_CMD}"
    echo ""

    # Interactive baseline selection
    echo -e "${CYAN}Select a baseline node:${NC}"
    for i in "${!NODES[@]}"; do
        printf "  [%3d] %s\n" "$((i+1))" "${NODES[$i]}"
    done
    echo ""
    read -rp "Enter node number or hostname: " BASELINE_INPUT

    if [[ "$BASELINE_INPUT" =~ ^[0-9]+$ ]]; then
        IDX=$(( BASELINE_INPUT - 1 ))
        if [[ $IDX -lt 0 ]] || [[ $IDX -ge $TOTAL ]]; then
            echo -e "${RED}[ERROR] Invalid selection.${NC}"
            exit 1
        fi
        BASELINE_HOST="${NODES[$IDX]}"
    else
        BASELINE_HOST="$BASELINE_INPUT"
    fi

    TARGETS=()
    for node in "${NODES[@]}"; do
        [[ "$node" != "$BASELINE_HOST" ]] && TARGETS+=("$node")
    done

    echo ""
    echo -e "${BLUE}${BOLD}[INFO] Starting Partition Sweep${NC}"
    echo -e "       Partition : ${PARTITION}"
    echo -e "       Baseline  : ${BASELINE_HOST}"
    echo -e "       Targets   : ${#TARGETS[@]} node(s)"
    echo -e "       Parallel  : ${PARALLEL_JOBS} job(s)"
    echo "======================================================"

    mkdir -p "${OUTPUT_DIR}"

    audit_one_node() {
        local TARGET=$1
        local REPORT="${WORK_DIR}/report_${TARGET}.txt"
        compare_nodes "${BASELINE_HOST}" "${TARGET}" "${REPORT}"
        echo "$? ${TARGET} ${REPORT}"
    }
    export -f audit_one_node fetch_packages compare_nodes
    export WORK_DIR SSH_CMD BASELINE_HOST

    RESULTS=()
    if [[ $PARALLEL_JOBS -gt 1 ]]; then
        if command -v parallel &> /dev/null; then
            echo -e "${BLUE}[INFO] Using GNU Parallel (jobs: ${PARALLEL_JOBS})${NC}"
            mapfile -t RESULTS < <(printf '%s\n' "${TARGETS[@]}" | \
                parallel -j "${PARALLEL_JOBS}" audit_one_node {})
        else
            echo -e "${YELLOW}[WARN] GNU Parallel not found, falling back to xargs -P${NC}"
            mapfile -t RESULTS < <(printf '%s\n' "${TARGETS[@]}" | \
                xargs -P "${PARALLEL_JOBS}" -I{} bash -c 'audit_one_node "$@"' _ {})
        fi
    else
        for node in "${TARGETS[@]}"; do
            RESULTS+=("$(audit_one_node "$node")")
        done
    fi

    DIFF_NODES=()
    CLEAN_NODES=()
    echo ""
    echo -e "${BOLD}Summary:${NC}"
    for result in "${RESULTS[@]}"; do
        DIFF_COUNT=$(echo "$result" | awk '{print $1}')
        TARGET=$(echo "$result" | awk '{print $2}')
        REPORT=$(echo "$result" | awk '{print $3}')

        print_summary_line "$TARGET" "$DIFF_COUNT"

        if [[ $DIFF_COUNT -gt 0 ]]; then
            DIFF_NODES+=("$TARGET")
            cp "${REPORT}" "${OUTPUT_DIR}/audit_${TARGET}.txt"
            $VERBOSE && cat "${REPORT}"
        else
            CLEAN_NODES+=("$TARGET")
        fi
    done

    echo ""
    echo "======================================================"
    echo -e "${BOLD}Results:${NC}"
    echo -e "  Clean : ${GREEN}${#CLEAN_NODES[@]}${NC} / ${TOTAL}"
    echo -e "  Diffs : ${RED}${#DIFF_NODES[@]}${NC} / ${TOTAL}"
    if [[ ${#DIFF_NODES[@]} -gt 0 ]]; then
        echo ""
        echo -e "${YELLOW}Reports saved to: ${OUTPUT_DIR}/${NC}"
        for n in "${DIFF_NODES[@]}"; do
            echo "  ${OUTPUT_DIR}/audit_${n}.txt"
        done
    else
        echo -e "\n${GREEN}[OK] All nodes match baseline. No report files generated.${NC}"
    fi
    echo "======================================================"
}

# ===== Entry Point =====
if $SWEEP_MODE; then
    run_sweep
else
    run_single
fi
