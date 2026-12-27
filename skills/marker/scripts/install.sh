#!/usr/bin/env bash
# install.sh — one-time bootstrap for the Marker × Claude Code skill.
#
# Conda-first. Creates a dedicated env (default: "marker") with Marker
# installed via pip [full] extras, pre-warms surya weights so the first
# real conversion is fast, and stages llm_services.env if missing.
#
# Idempotent: each step checks before acting. Safe to re-run after a
# partial failure.
#
# Environment knobs (set before invocation to override):
#   CONDA_ENV        name of the target conda env.      default: marker
#   PYTHON_VERSION   Python minor for the env.          default: 3.12
#   MARKER_EXTRAS    pip extras.                         default: [full]
#   SKIP_WARMUP      if "1", don't pre-fetch surya.     default: unset
#   DRY_RUN          if "1", print but don't execute.   default: unset
#
# Exit codes:
#   0  success (including "already installed")
#   1  hard failure (conda missing, network, etc.)
#   2  partial success — human intervention needed (e.g. populate keys)

set -euo pipefail

log() { printf '[install.sh] %s\n' "$*" >&2; }
run() {
    if [[ "${DRY_RUN:-}" == "1" ]]; then
        printf 'DRY: %s\n' "$*" >&2
    else
        eval "$@"
    fi
}

CONDA_ENV="${CONDA_ENV:-marker}"
PYTHON_VERSION="${PYTHON_VERSION:-3.12}"
MARKER_EXTRAS="${MARKER_EXTRAS:-[full]}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_EXAMPLE="${SKILL_DIR}/config/llm_services.env.example"
ENV_REAL="${SKILL_DIR}/config/llm_services.env"

# --- 1. Conda presence -------------------------------------------------
if ! command -v conda >/dev/null 2>&1; then
    log "ERROR: conda not on PATH. Install miniforge (recommended) or"
    log "miniconda, then re-run. See https://github.com/conda-forge/miniforge."
    exit 1
fi
# shellcheck disable=SC1091
source "$(conda info --base)/etc/profile.d/conda.sh"

# --- 2. Conda env (create or reuse) -----------------------------------
if conda env list | awk '{print $1}' | grep -qx "${CONDA_ENV}"; then
    log "conda env '${CONDA_ENV}' already exists — reusing"
else
    log "creating conda env '${CONDA_ENV}' (python=${PYTHON_VERSION})"
    run "conda create -n '${CONDA_ENV}' 'python=${PYTHON_VERSION}' -y"
fi

# --- 3. marker-pdf install --------------------------------------------
#   We always invoke pip through `conda run -n <env>` so the env is not
#   mutated by ambient activation state.
if conda run -n "${CONDA_ENV}" python -c 'import marker' >/dev/null 2>&1; then
    INSTALLED_VERSION="$(conda run -n "${CONDA_ENV}" python -c 'from importlib.metadata import version; print(version("marker-pdf"))' 2>/dev/null || true)"
    log "marker-pdf already installed (${INSTALLED_VERSION:-version unknown}) — skipping install step"
else
    log "installing marker-pdf${MARKER_EXTRAS} into '${CONDA_ENV}'"
    run "conda run -n '${CONDA_ENV}' pip install -U 'marker-pdf${MARKER_EXTRAS}'"
fi

# --- 4. Ancillary deps for /pdf-verify's page rasterization ------------
#   pymupdf is a small, self-contained page-renderer used by
#   sample_equations.py. Keep this separate so an OS with pdftoppm can
#   skip it.
if ! conda run -n "${CONDA_ENV}" python -c 'import fitz' >/dev/null 2>&1; then
    log "installing pymupdf (for /pdf-verify page rendering)"
    run "conda run -n '${CONDA_ENV}' pip install pymupdf"
fi

# --- 5. Surya weight pre-warm ------------------------------------------
if [[ "${SKIP_WARMUP:-}" == "1" ]]; then
    log "SKIP_WARMUP=1 — not pre-fetching surya weights"
else
    log "pre-warming surya weights (first run may take several minutes)"
    run "conda run -n '${CONDA_ENV}' python -c 'from marker.models import create_model_dict; create_model_dict()'"
fi

# --- 6. Stage llm_services.env if missing ------------------------------
if [[ ! -f "${ENV_REAL}" ]]; then
    if [[ -f "${ENV_EXAMPLE}" ]]; then
        log "staging ${ENV_REAL} from example; populate API keys before /pdf-convert"
        run "cp '${ENV_EXAMPLE}' '${ENV_REAL}'"
        run "chmod 600 '${ENV_REAL}'"
        EXIT=2
    else
        log "WARNING: no llm_services.env.example found at ${ENV_EXAMPLE}"
        EXIT=2
    fi
else
    EXIT=0
fi

# --- 7. Final hints ----------------------------------------------------
log "done. Activate the env with: conda activate ${CONDA_ENV}"
log "or run commands via:          conda run -n ${CONDA_ENV} marker_single --help"
if [[ "${EXIT}" == "2" ]]; then
    log "NEXT: edit ${ENV_REAL} and populate at least ANTHROPIC_API_KEY."
fi

exit "${EXIT}"
