#!/bin/bash
#PBS -N dry2_batch
#PBS -q lx
#PBS -b 1
#PBS -l elapstim_req=04:00:00
#PBS -j o
#PBS -m be
#PBS -M casey.john.rossiter.e1@tohoku.ac.jp
#PBS -v OMP_NUM_THREADS=1
#
# Phase 3 dry run, step 2: production-shaped mse_batch on LX.
#   20 samples x 69 strains = 1380 grid points, chunk 1 of a
#   20-samples-per-chunk config, 63 workers (core 0 reserved on LX).
# envFile/outRoot are overridden to the /uhome dry-run root because
# /short/un0969 is not provisioned yet (Phase 4 uses aobaConfig's
# /short root unmodified).
# The idempotent-skip contract makes this job the kill-test vehicle:
# qdel it mid-run, watch the Solution file count stop, resubmit the
# same script, and the rerun must skip the existing files.
#
# Submit from the repo checkout:  qsub test/aoba_dry_2_batch.sh

source /etc/profile.d/modules.sh
module purge
module load matlab/R2026b
cd "$PBS_O_WORKDIR" || exit 1

echo "=== dry run 2: mse_batch 20x69 @ 63 workers ==="
echo "HOST=$(hostname)  DATE=$(date)"
matlab -batch "addpath(genpath(pwd)); c = aobaConfig(1); c.nSamplesPerChunk = 20; c.envFile = '/uhome/a02127/mse_dry/env_master.mat'; c.outRoot = '/uhome/a02127/mse_dry'; f = mse_batch(c); fprintf('DRY2_DONE loggedFailures=%d\n', numel(f))"
rc=$?
echo "matlab rc=$rc"
echo "=== dry run 2 complete: $(date) ==="
exit "$rc"
