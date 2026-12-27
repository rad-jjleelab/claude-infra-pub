#!/usr/bin/env bash
#SBATCH --job-name=marker-bulk
# The SLURM account is a site value: pass it at submission, `sbatch --account=<account> ...`.
#SBATCH --partition=general-gpu
#SBATCH --gres=gpu:h100:1
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=16
#SBATCH --mem=64G
#SBATCH --time=04:00:00
#SBATCH --output=%x-%j.out
#SBATCH --error=%x-%j.err
#
# RIS Compute 2 SLURM template for Marker bulk conversion.
#
# RIS Compute 2 uses SLURM (NOT LSF — an earlier version of this template
# was .bsub, which was wrong). Partition reference:
#
#   general-gpu      15 d wall  H100×4 per node
#   general-cpu      15 d wall  no GPU
#   general-short    30 min     mixed
#
# Expected inputs (pass via `sbatch --export=ALL,...`):
#   PROJECT_NAME    basename of the project on RIS storage
#                   (e.g., idif2026).
#   CONFIG          name of the config JSON under
#                   $PROJECT_ROOT/config/  (default: bulk.json).
#   CONDA_ENV       conda env on RIS with marker-pdf installed
#                   (default: marker).
#
# Directory layout (persistent storage; NOT /scratch2 which has 28 d TTL):
#   <ris storage>/<user>/Active/<PROJECT_NAME>/
#     pdf/           <- rsync'd from local refs/pdf/
#     md/            <- marker writes here
#     images/        <- marker writes here
#     config/        <- config JSONs + llm_services.env
#     logs/          <- stdout/stderr per marker job
#
# llm_services.env MUST be staged into $PROJECT_ROOT/config/ before
# submission and MUST NOT be committed to any repo.

set -euo pipefail
umask 0077

PROJECT_NAME="${PROJECT_NAME:?must pass PROJECT_NAME via --export}"
CONFIG="${CONFIG:-bulk.json}"
CONDA_ENV="${CONDA_ENV:-marker}"

STORAGE_ROOT="${STORAGE_ROOT:?set STORAGE_ROOT to your RIS storage root (site file: RIS_SCRATCH)}"
PROJECT_ROOT="${STORAGE_ROOT}/${PROJECT_NAME}"
CONFIG_PATH="${PROJECT_ROOT}/config/${CONFIG}"
ENV_FILE="${PROJECT_ROOT}/config/llm_services.env"
LOG_DIR="${PROJECT_ROOT}/logs"
mkdir -p -- "${LOG_DIR}"

if [[ ! -f "${CONFIG_PATH}" ]]; then
    echo "ERROR: config not found at ${CONFIG_PATH}" >&2
    exit 1
fi

# Activate marker env. RIS conda lives under /storage3/.../miniforge3.
if [[ -z "${CONDA_PREFIX_1:-}" ]]; then
    # shellcheck disable=SC1091
    source "${STORAGE_ROOT}/miniforge3/etc/profile.d/conda.sh"
fi
conda activate "${CONDA_ENV}"

# Source API keys (llm_services.env format: KEY="value").
if [[ -f "${ENV_FILE}" ]]; then
    # shellcheck disable=SC1090
    set -a; source "${ENV_FILE}"; set +a
fi

# Map env-file keys to Marker CLI flags.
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

export TORCH_DEVICE="cuda"

echo "[$(date -u +%FT%TZ)] starting marker bulk on ${PROJECT_ROOT} (device=${TORCH_DEVICE}, env=${CONDA_ENV})"
echo "[$(date -u +%FT%TZ)] SLURM job ${SLURM_JOB_ID:-N/A} on ${SLURM_NODELIST:-N/A}"

marker \
    "${PROJECT_ROOT}/pdf" \
    --output_format markdown \
    --output_dir "${PROJECT_ROOT}/md" \
    --config_json "${CONFIG_PATH}" \
    --workers 16 \
    ${LLM_KEY_FLAGS[@]+"${LLM_KEY_FLAGS[@]}"} \
    2>&1 | tee -a "${LOG_DIR}/bulk-$(date -u +%Y%m%dT%H%M%SZ).log"

status=${PIPESTATUS[0]}
echo "[$(date -u +%FT%TZ)] marker exit: ${status}"
exit "${status}"
