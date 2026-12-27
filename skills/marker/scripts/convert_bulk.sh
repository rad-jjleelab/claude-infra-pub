#!/usr/bin/env bash
# convert_bulk.sh — folder-level Marker wrapper for /pdf-bulk (local mode).
#
# Invokes the `marker` bulk CLI over an input directory (or a glob),
# using the cheaper bulk.json settings. Produces one .md per .pdf in
# the output directory. Logs per-file output under <refs>/.marker/logs/.
#
# Usage:
#   convert_bulk.sh --input <dir> --output <dir> [--config <bulk.json>]
#
# Env knobs:
#   CONDA_ENV        conda env to run marker in (default: marker)
#   MARKER_WORKERS   override worker count

set -euo pipefail

log()  { printf '[convert_bulk] %s\n' "$*" >&2; }
fail() { printf '[convert_bulk:ERROR] %s\n' "$*" >&2; exit 1; }

CONDA_ENV="${CONDA_ENV:-marker}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DEFAULT_CONFIG="${SKILL_DIR}/config/bulk.json"

INPUT=""
OUTPUT=""
CONFIG="${DEFAULT_CONFIG}"

while (( $# )); do
    case "$1" in
        --input)  INPUT="${2:-}";  shift 2 ;;
        --output) OUTPUT="${2:-}"; shift 2 ;;
        --config) CONFIG="${2:-}"; shift 2 ;;
        *) fail "unknown arg: $1" ;;
    esac
done

[[ -n "${INPUT}"  ]] || fail "--input is required"
[[ -n "${OUTPUT}" ]] || fail "--output is required"
[[ -e "${INPUT}"  ]] || fail "input does not exist: ${INPUT}"
[[ -f "${CONFIG}" ]] || fail "config not found: ${CONFIG}"

mkdir -p -- "${OUTPUT}"

# Resolve log dir relative to the refs tree (output is typically refs/md).
REFS_DIR="$(dirname -- "${OUTPUT}")"
LOG_DIR="${REFS_DIR}/.marker/logs"
mkdir -p -- "${LOG_DIR}"
LOG_FILE="${LOG_DIR}/bulk-$(date -u +%Y%m%dT%H%M%SZ).log"

WORKER_FLAGS=()
if [[ -n "${MARKER_WORKERS:-}" ]]; then
    WORKER_FLAGS+=(--workers "${MARKER_WORKERS}")
fi

log "bulk-converting ${INPUT} → ${OUTPUT}"
log "log: ${LOG_FILE}"

start_ts=$(date +%s)

if ! conda run --no-capture-output -n "${CONDA_ENV}" marker \
        "${INPUT}" \
        --output_format markdown \
        --output_dir "${OUTPUT}" \
        --config_json "${CONFIG}" \
        ${WORKER_FLAGS[@]+"${WORKER_FLAGS[@]}"} \
        >"${LOG_FILE}" 2>&1; then
    log "marker bulk failed; tail of log follows:"
    tail -n 20 "${LOG_FILE}" >&2 || true
    fail "bulk conversion failed"
fi

end_ts=$(date +%s)
runtime=$((end_ts - start_ts))

# Flatten nested output folders: marker bulk writes <OUTPUT>/<stem>/<stem>.md.
shopt -s nullglob
for d in "${OUTPUT}"/*/; do
    stem="$(basename -- "${d%/}")"
    nested="${d}${stem}.md"
    flat="${OUTPUT}/${stem}.md"
    if [[ -f "${nested}" && ! -f "${flat}" ]]; then
        mv -- "${nested}" "${flat}"
        mv -- "${d%/}" "${OUTPUT}/${stem}-assets" 2>/dev/null || true
    fi
done
shopt -u nullglob

log "done in ${runtime}s"
