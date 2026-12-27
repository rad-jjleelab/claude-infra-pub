#!/usr/bin/env bash
# preflight.sh — env + inputs sanity checks called by every slash command.
#
# Reads ~/.claude/skills/marker/config/llm_services.env into the
# environment. Auto-fixes trivial config issues and reports them; exits
# loudly on real blockers.
#
# Arguments (all optional):
#   --pdf <path>       verify that the PDF exists, is readable, and is
#                      not password-protected.
#   --require-llm      require ANTHROPIC_API_KEY (or whichever key matches
#                      the configured llm_service) to be set.
#   --refs <dir>       ensure refs/{pdf,md,images,.marker/logs,.marker/samples}
#                      exists under <dir>; create if absent.
#
# Exit codes:
#   0  pass
#   1  hard blocker (reported on stderr)
#   2  auto-fix applied (reported on stderr; safe to continue)

set -euo pipefail

log()  { printf '[preflight] %s\n' "$*" >&2; }
fix()  { printf '[preflight:FIX] %s\n' "$*" >&2; AUTO_FIXED=1; }
fail() { printf '[preflight:ERROR] %s\n' "$*" >&2; exit 1; }

AUTO_FIXED=0

CONDA_ENV="${CONDA_ENV:-marker}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${SKILL_DIR}/config/llm_services.env"

PDF_PATH=""
REQUIRE_LLM=0
REFS_DIR=""

while (( $# )); do
    case "$1" in
        --pdf)         PDF_PATH="${2:-}"; shift 2 ;;
        --require-llm) REQUIRE_LLM=1; shift ;;
        --refs)        REFS_DIR="${2:-}"; shift 2 ;;
        *) fail "unknown arg: $1" ;;
    esac
done

# --- 1. Conda env activation (soft) ------------------------------------
if ! command -v conda >/dev/null 2>&1; then
    fail "conda not on PATH; run install.sh first"
fi
# shellcheck disable=SC1091
source "$(conda info --base)/etc/profile.d/conda.sh"
if [[ "${CONDA_DEFAULT_ENV:-}" != "${CONDA_ENV}" ]]; then
    if conda env list | awk '{print $1}' | grep -qx "${CONDA_ENV}"; then
        fix "activating conda env '${CONDA_ENV}'"
        conda activate "${CONDA_ENV}"
    else
        fail "conda env '${CONDA_ENV}' does not exist; run install.sh"
    fi
fi

# --- 2. marker_single present ------------------------------------------
if ! command -v marker_single >/dev/null 2>&1; then
    fail "marker_single not on PATH inside '${CONDA_ENV}'; run install.sh"
fi

# --- 3. llm_services.env -----------------------------------------------
if [[ -f "${ENV_FILE}" ]]; then
    # shellcheck disable=SC1090
    set -a; source "${ENV_FILE}"; set +a
else
    if (( REQUIRE_LLM )); then
        fail "no llm_services.env at ${ENV_FILE}; run install.sh and populate keys"
    fi
fi

if (( REQUIRE_LLM )); then
    if [[ -z "${ANTHROPIC_API_KEY:-}" && -z "${GOOGLE_API_KEY:-}" && -z "${OPENAI_API_KEY:-}" && -z "${OLLAMA_BASE_URL:-}" ]]; then
        fail "--require-llm but none of ANTHROPIC_API_KEY / GOOGLE_API_KEY / OPENAI_API_KEY / OLLAMA_BASE_URL is set. Edit ${ENV_FILE}."
    fi
fi

# --- 4. Torch device ---------------------------------------------------
TORCH_DEVICE="${TORCH_DEVICE:-}"
if [[ -z "${TORCH_DEVICE}" ]]; then
    # Best-effort auto-detect without importing torch twice.
    TORCH_DEVICE="$(conda run -n "${CONDA_ENV}" python - <<'PY' 2>/dev/null || true
import torch
if torch.cuda.is_available():
    print("cuda")
elif getattr(torch.backends, "mps", None) and torch.backends.mps.is_available():
    print("mps")
else:
    print("cpu")
PY
)"
    if [[ -n "${TORCH_DEVICE}" ]]; then
        fix "TORCH_DEVICE auto-detected: ${TORCH_DEVICE}"
        export TORCH_DEVICE
    fi
fi

# --- 5. Target PDF -----------------------------------------------------
if [[ -n "${PDF_PATH}" ]]; then
    [[ -f "${PDF_PATH}" ]] || fail "PDF not found: ${PDF_PATH}"
    [[ -r "${PDF_PATH}" ]] || fail "PDF not readable: ${PDF_PATH}"
    # Password-protected PDFs have %%EOF but start with /Encrypt in the trailer.
    # Quick heuristic using grep on the tail bytes.
    if tail -c 8192 -- "${PDF_PATH}" | grep -aq '/Encrypt'; then
        fail "PDF appears password-protected; cannot convert: ${PDF_PATH}"
    fi
fi

# --- 6. refs tree ------------------------------------------------------
if [[ -n "${REFS_DIR}" ]]; then
    for sub in pdf md images .marker/logs .marker/samples; do
        if [[ ! -d "${REFS_DIR}/${sub}" ]]; then
            fix "creating ${REFS_DIR}/${sub}"
            mkdir -p -- "${REFS_DIR}/${sub}"
        fi
    done
fi

if (( AUTO_FIXED )); then
    log "preflight passed with auto-fixes"
    exit 2
fi

log "preflight passed"
exit 0
