#!/bin/bash
#PBS -N canary0c_fgetl
#PBS -q lx
#PBS -b 1
#PBS -l elapstim_req=00:15:00
#PBS -j o
#PBS -m be
#PBS -M casey.john.rossiter.e1@tohoku.ac.jp
#PBS -v OMP_NUM_THREADS=1
#
# Phase 0 canary job 0c - fgetl runaway repro on Linux, dual guard.
#
# Runs test/matlab_r2025b_fgetl_repro.m (phase 1: safe 'w'-written control;
# phase 2: append-written file fgetl read-back) under the two-form guard
# established on macOS 20261221 - the bug has two resource signatures and
# memory-based guards alone cannot catch the spin:
#   RSS guard : > 12 GB across the MATLAB process group -> kill (ramp form)
#   time guard: T+420 s since launch                    -> kill (spin form)
# The repro's own tail (pause(300) after a clean phase 2) ends before the
# time guard, so a clean pass is not cut off.
#
# Submit from the repo checkout:  qsub test/aoba_canary_0c_fgetl.sh
# Log: canary0c_fgetl.o<RequestID> in the submission directory.
# PASS = both phases print, flat memory, exit 0 (bug absent on Linux).
# FAIL (ramp or spin) = bug is cross-platform; non-blocking for the
# pipeline (no first-party fgetl) but recorded before the 500k run.

source /etc/profile.d/modules.sh
module purge
module load matlab/R2026b
cd "$PBS_O_WORKDIR" || exit 1

REPO="$PBS_O_WORKDIR"
SCRATCH="$REPO/canary0c_scratch_$$"
mkdir -p "$SCRATCH" || exit 1

echo "=== canary 0c: fgetl repro (dual guard) ==="
echo "HOST=$(hostname)"
echo "DATE=$(date)"
echo "WORKDIR=$REPO  SCRATCH=$SCRATCH"
echo

# Run the repro in its own session/process group from a scratch dir, so
# its temp files never land in the repo and the whole process tree is
# pollable/killable as one group.
cd "$SCRATCH"
setsid matlab -batch "addpath('${REPO}/test'); run('matlab_r2025b_fgetl_repro.m')" > matlab.out 2>&1 &
MGPID=$!
sleep 3
PGID=$(ps -o pgid= -p "$MGPID" 2>/dev/null | tr -d ' ')
if [ -z "$PGID" ]; then
    echo "FATAL: matlab pid $MGPID not found after 3 s (startup failed?)"
    cat matlab.out
    exit 1
fi
OWN_PGID=$(ps -o pgid= -p $$ | tr -d ' ')
if [ "$PGID" = "$OWN_PGID" ]; then
    echo "FATAL: setsid did not separate the process group (would kill this script)"
    kill "$MGPID" 2>/dev/null
    exit 1
fi
echo "matlab pid=$MGPID pgid=$PGID (guard limits: rss=12GB time=420s)"
echo

RSS_LIMIT_KB=$((12 * 1024 * 1024))
T_LIMIT=420
t0=$(date +%s)
guard=none

group_rss_kb() {
    local s=0 p r
    for p in $(ps -o pid= -g "$PGID" 2>/dev/null); do
        r=$(awk '/^VmRSS:/{print $2}' "/proc/$p/status" 2>/dev/null)
        [ -n "$r" ] && s=$((s + r))
    done
    echo "$s"
}

while kill -0 "$MGPID" 2>/dev/null; do
    now=$(date +%s)
    el=$((now - t0))
    rss=$(group_rss_kb)
    echo "t=${el}s rss=${rss}KB"
    if [ "$rss" -gt "$RSS_LIMIT_KB" ]; then guard=rss; break; fi
    if [ "$el" -ge "$T_LIMIT" ]; then guard=time; break; fi
    sleep 5
done

if [ "$guard" != none ]; then
    echo "=== GUARD FIRED: ${guard} at t=$(($(date +%s) - t0))s ==="
    # Mid-failure forensics (best effort, all non-fatal)
    for p in $(ps -o pid= -g "$PGID" 2>/dev/null); do
        echo "--- pid $p: status ---"
        grep -E '^(Name|State|VmRSS|VmSize|Threads):' "/proc/$p/status" 2>/dev/null
        echo "--- pid $p: open fds ---"
        ls -l "/proc/$p/fd" 2>/dev/null | tail -8
    done
    if command -v eu-stack >/dev/null 2>&1; then
        for p in $(ps -o pid= -g "$PGID" 2>/dev/null); do
            echo "--- eu-stack -p $p ---"
            timeout 10 eu-stack -p "$p" 2>&1 | head -25
        done
    else
        echo "(eu-stack not installed; kernel-side stacks not captured)"
    fi
    echo "--- pmap -x main (tail; 3MB-region ramp form shows as uniform anon regions) ---"
    pmap -x "$MGPID" 2>/dev/null | tail -12
    kill -TERM -"$PGID" 2>/dev/null
    sleep 5
    kill -KILL -"$PGID" 2>/dev/null
    echo "=== guard kill done; MATLAB output so far ==="
fi

wait "$MGPID" 2>/dev/null
rc=$?
echo "matlab exit code: $rc (guard=${guard})"
echo "=== MATLAB stdout (block-buffered; may be partial if killed) ==="
cat "$SCRATCH/matlab.out"
echo "=== scratch contents ==="
ls -la "$SCRATCH"
echo

if [ "$guard" = none ] && [ "$rc" -eq 0 ] && grep -q "without runaway" "$SCRATCH/matlab.out"; then
    echo "=== canary 0c PASS: fgetl bug absent on this Linux build: $(date) ==="
elif [ "$guard" = none ] && [ "$rc" -eq 0 ]; then
    echo "=== canary 0c INCONCLUSIVE: exit 0 but expected marker missing: $(date) ==="
else
    echo "=== canary 0c FAIL: guard=${guard} rc=$rc: $(date) ==="
fi
