#!/bin/bash
#PBS -N sched_probe
#PBS -q lx
#PBS -b 1
#PBS -l elapstim_req=00:30:00
#PBS -j o
#PBS -m be
#PBS -M casey.john.rossiter.e1@tohoku.ac.jp
#PBS -v OMP_NUM_THREADS=1
#
# Phase 2 side probe: parfor wave-quantization A/B on 63 LX workers
# (test/parfor_sched_probe.m). One-off.
#
# Submit from the repo checkout:  qsub test/aoba_sched_probe.sh

source /etc/profile.d/modules.sh
module purge
module load matlab/R2026b
cd "$PBS_O_WORKDIR" || exit 1

matlab -batch "addpath(genpath(pwd)); run('test/parfor_sched_probe.m')"
rc=$?
echo "matlab rc=$rc"
exit "$rc"
