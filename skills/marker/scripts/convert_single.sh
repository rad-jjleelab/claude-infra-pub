#!/usr/bin/env bash
# convert_single.sh — high-fidelity single-paper Marker wrapper.
#
# Called by /pdf-convert. Wraps `marker_single` with the hifi.json
# settings, captures stdout/stderr into refs/.marker/logs/<stem>.log,
# and leaves the resulting markdown under refs/md/.
#
# Usage:
#   convert_single.sh <pdf> \
#     --output-dir <path> \
#     [--figure-policy extract|describe|skip] \
#     [--config <hifi.json>] \
#     [--log-dir <refs/.marker/logs>] \
#     [--force-ocr]     # re-OCR every block (scans / garbled layers)
#     [--cpu]           # force CPU backend (bypass MPS/CUDA)
#
# Env knobs:
#   CONDA_ENV        conda env to run marker in (default: marker)
#   MARKER_WORKERS   override worker count
#   TORCH_DEVICE     override auto-detect (cpu | mps | cuda)
#
# Device policy:
#   On Apple Silicon the wrapper auto-selects `mps` AND exports
#   `PYTORCH_ENABLE_MPS_FALLBACK=1` so surya's flash-attention path
#   falls back to CPU per-op on the (rare) kernels MPS can't handle,
#   instead of aborting the whole run with an AcceleratorError.
#   Use `--cpu` to force the CPU backend outright.

set -euo pipefail

log()  { printf '[convert_single] %s\n' "$*" >&2; }
fail() { printf '[convert_single:ERROR] %s\n' "$*" >&2; exit 1; }

CONDA_ENV="${CONDA_ENV:-marker}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DEFAULT_CONFIG="${SKILL_DIR}/config/hifi.json"

PDF=""
OUTPUT_DIR=""
FIGURE_POLICY="extract"
CONFIG="${DEFAULT_CONFIG}"
LOG_DIR=""
FORCE_OCR=0
FORCE_CPU=0

if [[ $# -lt 1 ]]; then
    fail "usage: convert_single.sh <pdf> --output-dir <path> [--figure-policy ...] [--config ...] [--log-dir ...] [--force-ocr] [--cpu]"
fi
PDF="$1"; shift

while (( $# )); do
    case "$1" in
        --output-dir)     OUTPUT_DIR="${2:-}"; shift 2 ;;
        --figure-policy)  FIGURE_POLICY="${2:-}"; shift 2 ;;
        --config)         CONFIG="${2:-}"; shift 2 ;;
        --log-dir)        LOG_DIR="${2:-}"; shift 2 ;;
        --force-ocr)      FORCE_OCR=1; shift ;;
        --cpu)            FORCE_CPU=1; shift ;;
        *) fail "unknown arg: $1" ;;
    esac
done

[[ -f "${PDF}" ]] || fail "PDF not found: ${PDF}"
[[ -n "${OUTPUT_DIR}" ]] || fail "--output-dir is required"
[[ -f "${CONFIG}" ]] || fail "config not found: ${CONFIG}"

STEM="$(basename -- "${PDF}")"
STEM="${STEM%.pdf}"

if [[ -z "${LOG_DIR}" ]]; then
    # Default: <project>/refs/.marker/logs/, where <project> is the
    # parent of OUTPUT_DIR's parent (refs/md → refs/.marker/logs).
    REFS_DIR="$(dirname -- "${OUTPUT_DIR}")"
    LOG_DIR="${REFS_DIR}/.marker/logs"
fi
mkdir -p -- "${OUTPUT_DIR}" "${LOG_DIR}"
LOG_FILE="${LOG_DIR}/${STEM}.log"

# --- Source llm_services.env so the wrapper can see the API keys -----
# Marker's LLM services read their key from a *config value*, not from
# the process environment, so we must thread it through the CLI below.
ENV_FILE="${SKILL_DIR}/config/llm_services.env"
if [[ -f "${ENV_FILE}" ]]; then
    # shellcheck disable=SC1090
    set -a; source "${ENV_FILE}"; set +a
fi

# --- LLM key → Marker CLI flag -----------------------------------------
LLM_KEY_FLAGS=()
if [[ -n "${ANTHROPIC_API_KEY:-}" ]]; then
    LLM_KEY_FLAGS+=(--claude_api_key "${ANTHROPIC_API_KEY}")
fi
if [[ -n "${GOOGLE_API_KEY:-}" ]]; then
    LLM_KEY_FLAGS+=(--gemini_api_key "${GOOGLE_API_KEY}")
fi
if [[ -n "${OPENAI_API_KEY:-}" ]]; then
    LLM_KEY_FLAGS+=(--openai_api_key "${OPENAI_API_KEY}")
fi
# LLM math/figure repair is OPT-IN on the presence of an API key.
# Operator directive 2026-07-16: Claude API access is DISABLED by default
# (the key is commented out in llm_services.env), and MinerU is the preferred
# first-pass extractor (see the MinerU-first gate at the top of SKILL.md). With
# no key we run Marker LLM-FREE (surya only) rather than failing; re-enable the
# LLM path simply by populating a key in llm_services.env.
LLM_ENABLE_FLAGS=()
if [[ ${#LLM_KEY_FLAGS[@]} -gt 0 ]]; then
    LLM_ENABLE_FLAGS=(--use_llm --redo_inline_math --llm_service marker.services.claude.ClaudeService)
else
    log "no LLM API key present → Marker running LLM-free (surya only); LLM inline-math repair skipped"
fi

# --- Model name → Marker CLI flag --------------------------------------
# Marker's LLM math/table sub-processors ignore the `claude_model_name`
# field nested under `llm_service` in the JSON config and hardcode a
# default of `claude-3-7-sonnet-20250219` (long retired → 404). The
# per-service CLI flag `--ClaudeService_claude_model_name` overrides
# every processor reliably. Read the desired model from the JSON config
# and force it on the CLI.
MODEL_NAME=$(conda run -n "${CONDA_ENV}" python - "${CONFIG}" <<'PY' 2>/dev/null
import json, sys
try:
    cfg = json.load(open(sys.argv[1]))
    print(cfg.get("llm_service", {}).get("claude_model_name", "claude-sonnet-4-6"))
except Exception:
    print("claude-sonnet-4-6")
PY
)
MODEL_NAME="${MODEL_NAME:-claude-sonnet-4-6}"
LLM_MODEL_FLAGS=(--ClaudeService_claude_model_name "${MODEL_NAME}")
log "claude_model_name: ${MODEL_NAME}"

# --- Figure-policy → Marker CLI flags ---------------------------------
FIGURE_FLAGS=()
case "${FIGURE_POLICY}" in
    extract)  ;;  # no extra flags
    describe) FIGURE_FLAGS+=(--disable_image_extraction)  # LLM describes figures only when a key is present (LLM_ENABLE_FLAGS); no key → figures skipped, not described
             if [[ ${#LLM_KEY_FLAGS[@]} -eq 0 ]]; then
                 log "WARN: --figure-policy describe needs an LLM key; none present (API disabled) → figures skipped, not described"
             fi ;;
    skip)     FIGURE_FLAGS+=(--disable_image_extraction) ;;
    *) fail "invalid --figure-policy: ${FIGURE_POLICY} (expected extract|describe|skip)" ;;
esac

# --- Worker count override -------------------------------------------
WORKER_FLAGS=()
if [[ -n "${MARKER_WORKERS:-}" ]]; then
    WORKER_FLAGS+=(--workers "${MARKER_WORKERS}")
fi

# --- OCR policy --------------------------------------------------------
# Opt-in: only for true scans / garbled embedded text. Born-digital
# journal PDFs have a clean text layer; re-OCRing them wastes time
# and can corrupt math glyphs.
OCR_FLAGS=()
if (( FORCE_OCR )); then
    OCR_FLAGS+=(--force_ocr)
fi

# --- Device policy -----------------------------------------------------
# Honor an explicit TORCH_DEVICE if the caller set one. Otherwise pick
# the best available backend, preferring MPS on Apple Silicon with a
# per-op CPU fallback so surya's occasional MPS-unsupported kernels
# don't abort the run (ref: PYTORCH_ENABLE_MPS_FALLBACK).
if (( FORCE_CPU )); then
    export TORCH_DEVICE=cpu
    log "device: cpu (--cpu)"
elif [[ -z "${TORCH_DEVICE:-}" ]]; then
    DETECTED=$(conda run -n "${CONDA_ENV}" python - <<'PY' 2>/dev/null || true
import torch
if torch.cuda.is_available():
    print("cuda")
elif getattr(torch.backends, "mps", None) and torch.backends.mps.is_available():
    print("mps")
else:
    print("cpu")
PY
)
    export TORCH_DEVICE="${DETECTED:-cpu}"
    log "device: ${TORCH_DEVICE} (auto-detected)"
else
    log "device: ${TORCH_DEVICE} (from env)"
fi
if [[ "${TORCH_DEVICE}" == "mps" ]]; then
    # Per-op fallback to CPU on MPS-unsupported ops (flash attention
    # variants, some index ops). Cheap belt-and-suspenders vs. running
    # the whole conversion on CPU.
    export PYTORCH_ENABLE_MPS_FALLBACK=1
    log "PYTORCH_ENABLE_MPS_FALLBACK=1 (MPS per-op CPU fallback enabled)"
fi

# --- Invoke marker_single inside the conda env ------------------------
log "converting ${PDF} → ${OUTPUT_DIR}"
log "log: ${LOG_FILE}"

start_ts=$(date +%s)

# We pass --config_json by path; Marker's CLI accepts JSON options there.
if ! conda run --no-capture-output -n "${CONDA_ENV}" marker_single \
        "${PDF}" \
        --output_format markdown \
        --output_dir "${OUTPUT_DIR}" \
        ${LLM_ENABLE_FLAGS[@]+"${LLM_ENABLE_FLAGS[@]}"} \
        --config_json "${CONFIG}" \
        ${LLM_KEY_FLAGS[@]+"${LLM_KEY_FLAGS[@]}"} \
        ${LLM_MODEL_FLAGS[@]+"${LLM_MODEL_FLAGS[@]}"} \
        ${FIGURE_FLAGS[@]+"${FIGURE_FLAGS[@]}"} \
        ${WORKER_FLAGS[@]+"${WORKER_FLAGS[@]}"} \
        ${OCR_FLAGS[@]+"${OCR_FLAGS[@]}"} \
        >"${LOG_FILE}" 2>&1; then
    log "marker_single failed; tail of log follows:"
    tail -n 20 "${LOG_FILE}" >&2 || true
    fail "conversion failed: ${PDF}"
fi

end_ts=$(date +%s)
runtime=$((end_ts - start_ts))

# Marker writes to <OUTPUT_DIR>/<stem>/<stem>.md by default in single mode.
# Normalize to <OUTPUT_DIR>/<stem>.md for downstream tooling.
NESTED_MD="${OUTPUT_DIR}/${STEM}/${STEM}.md"
FLAT_MD="${OUTPUT_DIR}/${STEM}.md"
if [[ -f "${NESTED_MD}" && ! -f "${FLAT_MD}" ]]; then
    mv -- "${NESTED_MD}" "${FLAT_MD}"
    # Move any sibling assets (images/, json sidecars) into a flat
    # <OUTPUT_DIR>/<stem>-assets/ directory rather than leaving them in
    # the nested output folder.
    if [[ -d "${OUTPUT_DIR}/${STEM}" ]]; then
        mv -- "${OUTPUT_DIR}/${STEM}" "${OUTPUT_DIR}/${STEM}-assets" 2>/dev/null || true
    fi
fi

if [[ ! -f "${FLAT_MD}" ]]; then
    fail "conversion completed but no markdown found at ${FLAT_MD} (check ${LOG_FILE})"
fi

log "done in ${runtime}s → ${FLAT_MD}"
printf '%s\n' "${FLAT_MD}"
