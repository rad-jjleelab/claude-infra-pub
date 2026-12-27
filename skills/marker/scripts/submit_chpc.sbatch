#!/usr/bin/env bash
#SBATCH --job-name=marker-bulk
# The SLURM account is a site value: pass it at submission, `sbatch --account=<account> ...`.
#SBATCH --partition=tier2_cpu
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=16
#SBATCH --mem=32G
#SBATCH --time=08:00:00
#SBATCH --output=%x-%j.out
#SBATCH --error=%x-%j.err
#
# CHPC SLURM template for Marker bulk conversion.
#
# Expected inputs (pass via `sbatch --export=ALL,...`):
#   PROJECT_NAME    basename of the project on scratch
#                   (e.g., idif2026).
#   CONFIG          name of the config JSON bundled under
#                   $CHPC_SCRATCH/$PROJECT_NAME/config/
#                   (e.g., bulk.json).
#   APPTAINER_IMAGE path to the marker .sif on CHPC
#                   (default: $HOME/containers/marker.sif).
#
# Directory layout expected under $CHPC_SCRATCH:
#   $CHPC_SCRATCH/$PROJECT_NAME/
#     pdf/           <- rsync'd from local refs/pdf/
#     md/            <- marker writes here
#     images/        <- marker writes here
#     config/        <- config JSONs
#     logs/          <- stdout/stderr per marker job

set -euo pipefail
umask 0077

PROJECT_NAME="${PROJECT_NAME:?must pass PROJECT_NAME via --export}"
CONFIG="${CONFIG:-bulk.json}"
APPTAINER_IMAGE="${APPTAINER_IMAGE:-$HOME/containers/marker.sif}"

SCRATCH_ROOT="${CHPC_SCRATCH:-/scratch/$USER}"
PROJECT_ROOT="${SCRATCH_ROOT}/${PROJECT_NAME}"
CONFIG_PATH="${PROJECT_ROOT}/config/${CONFIG}"
LOG_DIR="${PROJECT_ROOT}/logs"
mkdir -p -- "${LOG_DIR}"

if [[ ! -f "${APPTAINER_IMAGE}" ]]; then
    echo "ERROR: apptainer image not found at ${APPTAINER_IMAGE}" >&2
    echo "       Run once on a login node:" >&2
    echo "       apptainer pull ${APPTAINER_IMAGE} docker://datalab/marker:latest" >&2
    exit 1
fi
if [[ ! -f "${CONFIG_PATH}" ]]; then
    echo "ERROR: config not found at ${CONFIG_PATH}" >&2
    exit 1
fi

module load apptainer 2>/dev/null || true

echo "[$(date -u +%FT%TZ)] starting marker bulk on ${PROJECT_ROOT}"

apptainer exec \
    --nv \
    --bind "${PROJECT_ROOT}:/work" \
    --bind "${PROJECT_ROOT}/config:/config:ro" \
    "${APPTAINER_IMAGE}" \
    marker \
        /work/pdf \
        --output_format markdown \
        --output_dir /work/md \
        --config_json "/config/${CONFIG}" \
        --workers 16 \
    2>&1 | tee -a "${LOG_DIR}/bulk-$(date -u +%Y%m%dT%H%M%SZ).log"

status=${PIPESTATUS[0]}
echo "[$(date -u +%FT%TZ)] marker exit: ${status}"
exit "${status}"
