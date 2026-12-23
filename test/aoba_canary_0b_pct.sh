#!/bin/bash
#PBS -N canary0b_pct
#PBS -q lx
#PBS -b 1
#PBS -l elapstim_req=00:20:00
#PBS -j o
#PBS -m be
#PBS -M casey.john.rossiter.e1@tohoku.ac.jp
#PBS -v OMP_NUM_THREADS=1
#
# Phase 0 canary job 0b - PCT quirk battery on AOBA-S LX (NQSV).
#
# Runs the committed test/pct_canary.m quirk modes, one MATLAB session per
# mode (same protocol as the local 20261221 battery, so results are
# directly comparable in the quirk table):
#   emptyfor     - empty-for mis-execution (fixed on local R2026b U3)
#   parenassign  - paren-indexed char->cell assign (broken locally)
#   assignin     - assignin('local') + whos('base') (broken locally)
#   saveparfor   - save() in a parfor body (broken locally; compile-time
#                  transparency check - production path uses callee-save)
# The 'scale' mode is covered by job 0a's 64-worker pool; the 'ab' mode
# needs the production CSV and is deferred to the Phase 3 dry run.
#
# Submit from the repo checkout:  qsub test/aoba_canary_0b_pct.sh
# Log: canary0b_pct.o<RequestID> in the submission directory.
# Any result is data: nothing in the shipped code depends on the quirks.

source /etc/profile.d/modules.sh
module purge
module load matlab/R2026b
cd "$PBS_O_WORKDIR" || exit 1

echo "=== canary 0b: PCT quirk battery ==="
echo "HOST=$(hostname)"
echo "DATE=$(date)"
echo "WORKDIR=$PBS_O_WORKDIR"
echo "MATLAB: $(command -v matlab)"
echo

status=0
for mode in emptyfor parenassign assignin saveparfor; do
    echo "----- MODE=$mode -----"
    matlab -batch "MODE='${mode}'; run('test/pct_canary.m')"
    rc=$?
    echo "rc=$rc (mode $mode)"
    [ "$rc" -ne 0 ] && status=$rc
    echo
done
echo "=== canary 0b complete: $(date) (status=$status) ==="
exit "$status"
