#!/bin/bash
#PBS -N canary0a_env
#PBS -q lx
#PBS -b 1
#PBS -l elapstim_req=00:10:00
#PBS -j o
#PBS -m be
#PBS -M casey.john.rossiter.e1@tohoku.ac.jp
#PBS -v OMP_NUM_THREADS=1
#
# Phase 0 canary job 0a - environment arbiter on AOBA-S LX (NQSV).
#
# First MATLAB run on the cluster (LX guide sec 4.1: no MATLAB on sfront).
# Checks, in one MATLAB session:
#   - in-job module load of matlab/R2026b
#   - exact version string (update-level parity vs local R2026b U3)
#   - license feature tests (both known PCT feature names + Optimization)
#   - OMP_NUM_THREADS=1 in job and worker
#   - parpool('local', 64) up + trivial 64-iteration parfor
#
# Submit from the repo checkout:  qsub test/aoba_canary_0a_env.sh
# Log: canary0a_env.o<RequestID> in the submission directory.
# PASS: CANARY0A_OK printed, rc=0.

source /etc/profile.d/modules.sh
module purge
module load matlab/R2026b
cd "$PBS_O_WORKDIR" || exit 1

echo "=== canary 0a: environment ==="
echo "HOST=$(hostname)"
echo "DATE=$(date)"
echo "WORKDIR=$PBS_O_WORKDIR"
echo "OMP_NUM_THREADS=${OMP_NUM_THREADS:-unset}"
echo "nproc=$(nproc)"
echo
echo "=== modules ==="
module list
echo
echo "=== MATLAB: version + license + 64-worker pool ==="
matlab -batch "disp(version); fprintf('lic Parallel_Computing_Toolbox: %d\n', license('test','Parallel_Computing_Toolbox')); fprintf('lic Distrib_Computing_Toolbox: %d\n', license('test','Distrib_Computing_Toolbox')); fprintf('lic Optimization_Toolbox: %d\n', license('test','Optimization_Toolbox')); p = parpool('local', 64); wait(p); fprintf('pool workers = %d\n', p.NumWorkers); x = zeros(1, 64); parfor i = 1:64, x(i) = i; if i == 1, fprintf('worker OMP_NUM_THREADS: %s\n', getenv('OMP_NUM_THREADS')), end; if mod(i, 16) == 0, pause(0.25), end, end; assert(isequal(x, (1:64)'), 'parfor produced wrong values'); delete(p); fprintf('CANARY0A_OK\n');"
rc=$?
echo "matlab rc=$rc"
echo
if [ "$rc" -eq 0 ]; then
    echo "=== canary 0a PASS: $(date) ==="
else
    echo "=== canary 0a FAIL rc=$rc: $(date) ==="
fi
exit "$rc"
