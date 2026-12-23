#!/bin/bash
#PBS -N dry1_master
#PBS -q lx
#PBS -b 1
#PBS -l elapstim_req=01:00:00
#PBS -j o
#PBS -m be
#PBS -M casey.john.rossiter.e1@tohoku.ac.jp
#PBS -v OMP_NUM_THREADS=1
#
# Phase 3 dry run, step 1: buildEnvMaster end-to-end on LX.
# First real execution of the script (the 20261221 save-bug fix gets
# its first end-to-end test here): 500k-row CSV -> env_master.mat
# (SampleID/PAR/T/NH4/NO2/NO3/PO4 + Ed 500k x 144 + run config, v7).
# Output root: /uhome/a02127/mse_dry (/short/un0969 not provisioned yet).
#
# Submit from the repo checkout:  qsub test/aoba_dry_1_masterbuild.sh

source /etc/profile.d/modules.sh
module purge
module load matlab/R2026b
cd "$PBS_O_WORKDIR" || exit 1

echo "=== dry run 1: buildEnvMaster (500k) ==="
echo "HOST=$(hostname)  DATE=$(date)"
matlab -batch "addpath(genpath(pwd)); buildEnvMaster('/uhome/a02127/mse_dry/data/envData/ECCODarwin_HullSampling/hitandrun_samples_6d.csv', '/uhome/a02127/mse_dry/env_master.mat')"
rc=$?
echo "matlab rc=$rc"
echo "=== dry run 1 complete: $(date) ==="
exit "$rc"
