#!/bin/bash
#PBS -N dry3_compile
#PBS -q lx
#PBS -b 1
#PBS -l elapstim_req=01:00:00
#PBS -j o
#PBS -m be
#PBS -M casey.john.rossiter.e1@tohoku.ac.jp
#PBS -v OMP_NUM_THREADS=1
#
# Phase 3 dry run, step 3: compile the dry batch output.
#   compile_aoba_solutions over /uhome/a02127/mse_dry (chunk 1,
#   20 samples x 69 strains = 1380 expected), 10 workers, per-strain
#   FullSolution_<strain>.mat written to the dry root.
#
# Submit from the repo checkout:  qsub test/aoba_dry_3_compile.sh

source /etc/profile.d/modules.sh
module purge
module load matlab/R2026b
cd "$PBS_O_WORKDIR" || exit 1

echo "=== dry run 3: compile_aoba_solutions (dry root) ==="
echo "HOST=$(hostname)  DATE=$(date)"
matlab -batch "addpath(genpath(pwd)); [FS, missing] = compile_aoba_solutions('/uhome/a02127/mse_dry', '/uhome/a02127/mse_dry/env_master.mat', struct('nWorkers', 10, 'memLimitGB', 8)); fprintf('DRY3_DONE found=%d expected=%d missing=%d fails=%d strainFiles=%d\n', missing.nFound, missing.nExpected, numel(missing.missingIdx), numel(missing.failIdx), numel(FS.strainFiles))"
rc=$?
echo "matlab rc=$rc"
echo "=== dry run 3 complete: $(date) ==="
exit "$rc"
