#!/bin/bash
#PBS -N p2_bench
#PBS -q lx
#PBS -b 1
#PBS -l elapstim_req=01:00:00
#PBS -j o
#PBS -m be
#PBS -M casey.john.rossiter.e1@tohoku.ac.jp
#PBS -v OMP_NUM_THREADS=1
#
# Phase 2 benchmark (aoba_s_deployment_plan.md): per-point t_run
# distribution + per-worker peak RSS on LX production hardware.
# 300 real grid points (30 samples x 10 strains), 63 workers.
#
# Precondition: /uhome/a02127/mse_bench/bench_master30.mat exists
# (built locally with buildEnvMaster over the 30-row CSV slice; the
# slice is kept alongside for provenance).
#
# Submit from the repo checkout:  qsub test/aoba_bench_p2.sh

source /etc/profile.d/modules.sh
module purge
module load matlab/R2026b
cd "$PBS_O_WORKDIR" || exit 1

echo "=== Phase 2 benchmark: 300 points @ 63 workers ==="
echo "HOST=$(hostname)  DATE=$(date)"

# Per-worker RSS sampler (3 s ticks): timestamp + pid/rss/comm for every
# MATLAB process (main + Local-cluster workers). The main process is
# identifiable as the parent of the workers; per-worker peak RSS is the
# max over the run per non-parent PID. Stop-file termination: a plain
# `kill $RSS_PID` did NOT stop the subshell on LX (bench job 486691
# hung ~10 min post-matlab until qdel), so the loop also checks for a
# stop file every tick.
STOPFILE=/uhome/a02127/mse_bench/rss_stop
rm -f "$STOPFILE"
( while [ ! -f "$STOPFILE" ]; do
    date +%s.%N
    ps -eo pid,rss,comm | grep -i matlab | grep -v grep
    sleep 3
  done ) > /uhome/a02127/mse_bench/rss_sampler.log 2>&1 &
RSS_PID=$!

matlab -batch "addpath(genpath(pwd)); run('test/bench_phase2.m')"
rc=$?

touch "$STOPFILE"
kill "$RSS_PID" 2>/dev/null
echo "matlab rc=$rc"
echo "=== Phase 2 benchmark complete: $(date) ==="
exit "$rc"
