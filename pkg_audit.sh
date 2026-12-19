#!/bin/bash
# Script: pkg_audit.sh
# Version: v2.0.0-dev
# Description: Audit RPM package consistency across cluster nodes.
#              Supports single-pair comparison or full partition sweep.
#              Outputs text, JSON, or CSV reports for Ansible integration.
# Author: Ghanghoon "Will" Paik
# Updated: Dec 2026
#
# Prerequisites:
#   - SSH public key authentication required between nodes
#   - If SSH requires sudo on your cluster, use the -s flag
#   - GNU Parallel (optional, falls back to xargs -P if unavailable)
#
# Usage:
#   Single comparison:   ./pkg_audit.sh -b <BASELINE> -t <TARGET>
#   Partition sweep:     ./pkg_audit.sh -p <PARTITION>
#   Options:
#     -b  Baseline node (required for single mode)
#     -t  Target node   (required for single mode)
#     -p  Slurm partition name (enables sweep mode)
#     -f  Output format: text (default), json, csv
#     -j  Parallel jobs (default: 1, use carefully on login nodes)
#     -o  Output directory for diff reports (default: ./pkg_audit_reports)
#     -s  Use sudo for SSH (needed on some clusters)
#     -v  Verbose: print full diff to terminal in addition to summary
#     -h  / --help     Show this help
#     --version        Show version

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
FORMAT="text"

# ===== Usage =====
usage() {
    awk '/^# Script:/{found=1} found && /^#/{print} found && /^[^#]/{exit}' "$0" \
        | sed 's/^# \{0,1\}//'
    exit $1
}

# ===== Argument Parsing =====
for arg in "$@"; do
    case "$arg" in
        --help)    usage 0;;
        --version) grep '^# Version:' "$0" | sed 's/^# //'; exit 0 ;;
    esac
done

while getopts "b:t:p:f:j:o:svh" opt; do
    case $opt in
        b) BASELINE_HOST="$OPTARG" ;;
        t) TARGET_HOST="$OPTARG" ;;
        p) PARTITION="$OPTARG"; SWEEP_MODE=true ;;
        f) FORMAT="$OPTARG" ;;
        j) PARALLEL_JOBS="$OPTARG" ;;
        o) OUTPUT_DIR="$OPTARG" ;;
        s) USE_SUDO=true ;;
        v) VERBOSE=true ;;
        h) usage 0;;
        *) usage 2;;
    esac
done

# ===== Validate format =====
case "$FORMAT" in
    text|json|csv) ;;
    *) echo -e "${RED}[ERROR] Invalid format '${FORMAT}'. Use: text, json, csv${NC}"; exit 2 ;;
esac

# ===== Resolve SSH command =====
if $USE_SUDO; then
    SSH_CMD="sudo ssh"
else
    SSH_CMD="ssh"
fi

# ===== Validation =====
if ! $SWEEP_MODE && { [[ -z "$BASELINE_HOST" ]] || [[ -z "$TARGET_HOST" ]]; }; then
    echo -e "${RED}[ERROR] Single mode requires -b and -t.${NC}"
    usage 2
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

# ===== Function: Version comparison helper =====
# Returns: "upgrade" if target < baseline, "downgrade" if target > baseline
get_version_action() {
    local BASE_VER=$1
    local TARG_VER=$2
    # Use rpm's built-in version comparison via python (available on all RPM distros)
    python3 -c "
import rpm
base = '$BASE_VER'
targ = '$TARG_VER'
result = rpm.labelCompare(('0', *base.split('-', 1)), ('0', *targ.split('-', 1)))
# result > 0 means base > targ, so target needs upgrade
# result < 0 means base < targ, so target needs downgrade
print('upgrade' if result > 0 else 'downgrade')
" 2>/dev/null || echo "upgrade"
}

# ===== Function: Compare two nodes =====
# Returns: 0 = no differences, 1 = drift found, 2 = could not fetch package lists
compare_nodes() {
    local BASELINE=$1
    local TARGET=$2
    local REPORT_FILE=$3

    local BASE_PKG="${WORK_DIR}/${BASELINE}.txt"
    local TARG_PKG="${WORK_DIR}/${TARGET}.txt"

    fetch_packages "${BASELINE}" "${BASE_PKG}" || return 2
    fetch_packages "${TARGET}"   "${TARG_PKG}" || return 2

    awk '{print $1}' "${BASE_PKG}" | sort > "${WORK_DIR}/${BASELINE}.names"
    awk '{print $1}' "${TARG_PKG}" | sort > "${WORK_DIR}/${TARGET}.names"

    comm -23 "${WORK_DIR}/${BASELINE}.names" "${WORK_DIR}/${TARGET}.names" > "${WORK_DIR}/only_baseline.txt"
    comm -13 "${WORK_DIR}/${BASELINE}.names" "${WORK_DIR}/${TARGET}.names" > "${WORK_DIR}/only_target.txt"
    comm -12 "${WORK_DIR}/${BASELINE}.names" "${WORK_DIR}/${TARGET}.names" > "${WORK_DIR}/common_names.txt"

    # Version mismatch: store name, baseline ver, target ver, action
    : > "${WORK_DIR}/version_diff.txt"
    while IFS= read -r pkg; do
        BASE_VER=$(grep "^${pkg} " "${BASE_PKG}" | awk '{print $2}')
        TARG_VER=$(grep "^${pkg} " "${TARG_PKG}" | awk '{print $2}')
        if [[ "$BASE_VER" != "$TARG_VER" ]]; then
            ACTION=$(get_version_action "$BASE_VER" "$TARG_VER")
            echo "${pkg}|${BASE_VER}|${TARG_VER}|${ACTION}" >> "${WORK_DIR}/version_diff.txt"
        fi
    done < "${WORK_DIR}/common_names.txt"

    local MISSING_COUNT=$(wc -l < "${WORK_DIR}/only_baseline.txt")
    local EXTRA_COUNT=$(wc -l < "${WORK_DIR}/only_target.txt")
    local DIFF_COUNT=$(wc -l < "${WORK_DIR}/version_diff.txt")
    local TOTAL_DIFF=$(( MISSING_COUNT + EXTRA_COUNT + DIFF_COUNT ))

    case "$FORMAT" in
        json) write_report_json "$BASELINE" "$TARGET" "$BASE_PKG" "$TARG_PKG" "$REPORT_FILE" ;;
        csv)  write_report_csv  "$BASELINE" "$TARGET" "$BASE_PKG" "$TARG_PKG" "$REPORT_FILE" ;;
        *)    write_report_text "$BASELINE" "$TARGET" "$BASE_PKG" "$TARG_PKG" "$REPORT_FILE" ;;
    esac

    if [[ $TOTAL_DIFF -gt 0 ]]; then
        return 1
    fi
    return 0
}

# ===== Function: Write text report =====
write_report_text() {
    local BASELINE=$1 TARGET=$2 BASE_PKG=$3 TARG_PKG=$4 REPORT_FILE=$5

    local MISSING_COUNT=$(wc -l < "${WORK_DIR}/only_baseline.txt")
    local EXTRA_COUNT=$(wc -l < "${WORK_DIR}/only_target.txt")
    local DIFF_COUNT=$(wc -l < "${WORK_DIR}/version_diff.txt")
    local TOTAL_DIFF=$(( MISSING_COUNT + EXTRA_COUNT + DIFF_COUNT ))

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
            while IFS='|' read -r pkg bver tver action; do
                printf "  %-40s  baseline: %-30s  target: %-30s  action: %s\n" \
                    "$pkg" "$bver" "$tver" "$action"
            done < "${WORK_DIR}/version_diff.txt"
        fi

        echo ""
        echo "======================================================"
    } > "${REPORT_FILE}"
}

# ===== Function: Write JSON report =====
write_report_json() {
    local BASELINE=$1 TARGET=$2 BASE_PKG=$3 TARG_PKG=$4 REPORT_FILE=$5

    local MISSING_COUNT=$(wc -l < "${WORK_DIR}/only_baseline.txt")
    local EXTRA_COUNT=$(wc -l < "${WORK_DIR}/only_target.txt")
    local DIFF_COUNT=$(wc -l < "${WORK_DIR}/version_diff.txt")

    {
        echo "{"
        echo "  \"node\": \"${TARGET}\","
        echo "  \"baseline\": \"${BASELINE}\","
        echo "  \"generated\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\","

        # Missing
        echo "  \"missing\": ["
        local first=true
        if [[ $MISSING_COUNT -gt 0 ]]; then
            while IFS= read -r pkg; do
                [[ "$pkg" == "gpg-pubkey" ]] && continue
                BASE_VER=$(grep "^${pkg} " "${BASE_PKG}" | awk '{print $2}')
                $first || echo ","
                printf '    {"name": "%s", "baseline_ver": "%s", "action": "install"}' \
                    "$pkg" "$BASE_VER"
                first=false
            done < "${WORK_DIR}/only_baseline.txt"
        fi
        echo ""
        echo "  ],"

        # Extra
        echo "  \"extra\": ["
        first=true
        if [[ $EXTRA_COUNT -gt 0 ]]; then
            while IFS= read -r pkg; do
                TARG_VER=$(grep "^${pkg} " "${TARG_PKG}" | awk '{print $2}')
                $first || echo ","
                printf '    {"name": "%s", "target_ver": "%s"}' "$pkg" "$TARG_VER"
                first=false
            done < "${WORK_DIR}/only_target.txt"
        fi
        echo ""
        echo "  ],"

        # Version mismatches
        echo "  \"version_mismatch\": ["
        first=true
        if [[ $DIFF_COUNT -gt 0 ]]; then
            while IFS='|' read -r pkg bver tver action; do
                $first || echo ","
                printf '    {"name": "%s", "baseline_ver": "%s", "target_ver": "%s", "action": "%s"}' \
                    "$pkg" "$bver" "$tver" "$action"
                first=false
            done < "${WORK_DIR}/version_diff.txt"
        fi
        echo ""
        echo "  ]"
        echo "}"
    } > "${REPORT_FILE}"
}

# ===== Function: Write CSV report =====
write_report_csv() {
    local BASELINE=$1 TARGET=$2 BASE_PKG=$3 TARG_PKG=$4 REPORT_FILE=$5

    {
        echo "node,category,package,baseline_ver,target_ver,action"

        while IFS= read -r pkg; do
            [[ "$pkg" == "gpg-pubkey" ]] && continue
            BASE_VER=$(grep "^${pkg} " "${BASE_PKG}" | awk '{print $2}')
            echo "${TARGET},missing,${pkg},${BASE_VER},,install"
        done < "${WORK_DIR}/only_baseline.txt"

        while IFS= read -r pkg; do
            TARG_VER=$(grep "^${pkg} " "${TARG_PKG}" | awk '{print $2}')
            echo "${TARGET},extra,${pkg},,${TARG_VER},"
        done < "${WORK_DIR}/only_target.txt"

        while IFS='|' read -r pkg bver tver action; do
            echo "${TARGET},version_mismatch,${pkg},${bver},${tver},${action}"
        done < "${WORK_DIR}/version_diff.txt"
    } > "${REPORT_FILE}"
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

# ===== Function: Get file extension for format =====
get_ext() {
    case "$FORMAT" in
        json) echo "json" ;;
        csv)  echo "csv"  ;;
        *)    echo "txt"  ;;
    esac
}

# ===== Single Mode =====
run_single() {
    echo -e "${BLUE}${BOLD}[INFO] Starting Package Audit (Single Mode)${NC}"
    echo -e "       Baseline : ${BASELINE_HOST}"
    echo -e "       Target   : ${TARGET_HOST}"
    echo -e "       SSH      : ${SSH_CMD}"
    echo -e "       Format   : ${FORMAT}"
    echo "======================================================"

    local EXT=$(get_ext)
    local REPORT_FILE="${WORK_DIR}/report_${TARGET_HOST}.${EXT}"
    compare_nodes "${BASELINE_HOST}" "${TARGET_HOST}" "${REPORT_FILE}"
    local STATUS=$?

    case $STATUS in
        0)
            $VERBOSE && cat "${REPORT_FILE}"
            echo -e "\n${GREEN}[OK] ${TARGET_HOST} matches baseline. No report file generated.${NC}"
            exit 0
            ;;
        1)
            cat "${REPORT_FILE}"
            mkdir -p "${OUTPUT_DIR}"
            cp "${REPORT_FILE}" "${OUTPUT_DIR}/audit_${TARGET_HOST}.${EXT}"
            echo -e "\n${YELLOW}Report saved: ${OUTPUT_DIR}/audit_${TARGET_HOST}.${EXT}${NC}"
            exit 1
            ;;
        *)
            echo -e "\n${RED}[ERROR] Audit could not be completed for ${TARGET_HOST}. No report generated.${NC}"
            exit 2
            ;;
    esac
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
    echo -e "       Format   : ${FORMAT}"
    echo ""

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

    local EXT=$(get_ext)

    audit_one_node() {
        local TARGET=$1
        local REPORT="${WORK_DIR}/report_${TARGET}.${EXT}"
        compare_nodes "${BASELINE_HOST}" "${TARGET}" "${REPORT}"
        echo "$? ${TARGET} ${REPORT}"
    }
    export -f audit_one_node fetch_packages compare_nodes
    export -f write_report_text write_report_json write_report_csv get_version_action
    export WORK_DIR SSH_CMD BASELINE_HOST FORMAT EXT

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
    # extras_summary.txt: collect all EXTRA packages across nodes
    local EXTRAS_FILE="${OUTPUT_DIR}/extras_summary.txt"
    : > "${EXTRAS_FILE}.tmp"

    echo ""
    echo -e "${BOLD}Summary:${NC}"
    for result in "${RESULTS[@]}"; do
        DIFF_COUNT=$(echo "$result" | awk '{print $1}')
        TARGET=$(echo "$result" | awk '{print $2}')
        REPORT=$(echo "$result" | awk '{print $3}')

        print_summary_line "$TARGET" "$DIFF_COUNT"

        if [[ $DIFF_COUNT -gt 0 ]]; then
            DIFF_NODES+=("$TARGET")
            cp "${REPORT}" "${OUTPUT_DIR}/audit_${TARGET}.${EXT}"
            $VERBOSE && cat "${REPORT}"

            # Collect extras for summary
            if [[ -s "${WORK_DIR}/only_target.txt" ]]; then
                EXTRA_PKGS=$(paste -sd',' "${WORK_DIR}/only_target.txt")
                echo "${TARGET}: ${EXTRA_PKGS}" >> "${EXTRAS_FILE}.tmp"
            fi
        else
            CLEAN_NODES+=("$TARGET")
        fi
    done

    # Write extras_summary.txt only if there are any extras
    if [[ -s "${EXTRAS_FILE}.tmp" ]]; then
        {
            echo "# Extra packages by node (not present in baseline: ${BASELINE_HOST})"
            echo "# Generated: $(date)"
            echo ""
            cat "${EXTRAS_FILE}.tmp"
        } > "${EXTRAS_FILE}"
    fi
    rm -f "${EXTRAS_FILE}.tmp"

    echo ""
    echo "======================================================"
    echo -e "${BOLD}Results:${NC}"
    echo -e "  Clean : ${GREEN}${#CLEAN_NODES[@]}${NC} / ${TOTAL}"
    echo -e "  Diffs : ${RED}${#DIFF_NODES[@]}${NC} / ${TOTAL}"
    if [[ ${#DIFF_NODES[@]} -gt 0 ]]; then
        echo ""
        echo -e "${YELLOW}Reports saved to: ${OUTPUT_DIR}/${NC}"
        for n in "${DIFF_NODES[@]}"; do
            echo "  ${OUTPUT_DIR}/audit_${n}.${EXT}"
        done
        if [[ -f "${EXTRAS_FILE}" ]]; then
            echo ""
            echo -e "${YELLOW}Extras summary: ${EXTRAS_FILE}${NC}"
        fi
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
