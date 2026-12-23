#!/bin/bash
#PBS -N canary0c2_bisect
#PBS -q lx
#PBS -b 1
#PBS -l elapstim_req=00:10:00
#PBS -j o
#PBS -v OMP_NUM_THREADS=1
#
# Follow-up to canary 0c (req 485807, FAIL: time guard at 424 s, flat
# 1.21 GB RSS, no phase-2 temp file, zero stdout). This job bisects WHERE
# it hangs, with per-step open/write/close of steps.log (durable; MATLAB
# has no fflush('stdout') and -batch stdout is block-buffered until
# exit) and full per-thread forensics if the guard fires:
#   STEP_A: MATLAB up, version printed
#   STEP_B: 'w'-written control file on disk
#   STEP_C: fgetl read-back of the 'w'-written file (local SAFE control)
#   STEP_D: append-written file on disk (phase-2 trigger setup)
#   STEP_E: fgetl read-back of the append-written file (local TRIGGER)
#   STEP_F: clean exit
# Guard: 150 s time watchdog (clean run finishes ~60-90 s) + 12 GB RSS.
# On fire: per-thread CPU (ps -L), FULL eu-stack (120+ threads), fds,
# cgroup cpu quota.

source /etc/profile.d/modules.sh
module purge
module load matlab/R2026b
cd "$PBS_O_WORKDIR" || exit 1

REPO="$PBS_O_WORKDIR"
SCRATCH="$REPO/canary0c2_scratch_$$"
mkdir -p "$SCRATCH" || exit 1

echo "=== canary 0c2: fgetl bisection (fflush probes) ==="
echo "HOST=$(hostname)  DATE=$(date)"
echo "cgroup lines:"
cat /proc/self/cgroup
echo

cd "$SCRATCH"
# Step logging via per-step open/write/close of steps.log (guaranteed
# durable; MATLAB has no fflush('stdout') and -batch stdout is
# block-buffered until exit).
setsid matlab -batch "fidL = fopen('steps.log', 'w'); fprintf(fidL, 'STEP_A matlab up, version=%s, numCores=%d\n', version, feature('numCores')); fclose(fidL); fid = fopen('probe_w.txt', 'w'); fprintf(fid, '4\tline one\n'); fprintf(fid, '18\tline two\n'); fclose(fid); fidL = fopen('steps.log', 'a'); fprintf(fidL, 'STEP_B w-file written\n'); fclose(fidL); fid = fopen('probe_w.txt', 'r'); line = fgetl(fid); fidL = fopen('steps.log', 'a'); fprintf(fidL, 'STEP_C1 first fgetl (w-file): [%s]\n', line); fclose(fidL); n = 1; while ~isempty(line), line = fgetl(fid); n = n + 1, end; fclose(fid); fidL = fopen('steps.log', 'a'); fprintf(fidL, 'STEP_C2 safe control done, %d lines\n', n); fclose(fidL); fid = fopen('probe_a.txt', 'a'); fprintf(fid, '4\tline one\n'); fprintf(fid, '18\tline two\n'); fclose(fid); fidL = fopen('steps.log', 'a'); fprintf(fidL, 'STEP_D append-file written\n'); fclose(fidL); fid = fopen('probe_a.txt', 'r'); line = fgetl(fid); fidL = fopen('steps.log', 'a'); fprintf(fidL, 'STEP_E1 first fgetl (append-file): [%s]\n', line); fclose(fidL); n = 1; while ~isempty(line), line = fgetl(fid); n = n + 1, end; fclose(fid); fidL = fopen('steps.log', 'a'); fprintf(fidL, 'STEP_E2 append fgetl done, %d lines - BUG NOT PRESENT\n', n); fclose(fidL); fidL = fopen('steps.log', 'a'); fprintf(fidL, 'STEP_F done\n'); fclose(fidL);" > matlab.out 2>&1 &
MGPID=$!
sleep 3
PGID=$(ps -o pgid= -p "$MGPID" 2>/dev/null | tr -d ' ')
if [ -z "$PGID" ]; then
    echo "FATAL: matlab pid $MGPID not found after 3 s"
    cat matlab.out
    exit 1
fi
OWN_PGID=$(ps -o pgid= -p $$ | tr -d ' ')
if [ "$PGID" = "$OWN_PGID" ]; then
    echo "FATAL: setsid did not separate the process group"
    kill "$MGPID" 2>/dev/null
    exit 1
fi
echo "matlab pid=$MGPID pgid=$PGID (guard: time=150s rss=12GB)"
echo

RSS_LIMIT_KB=$((12 * 1024 * 1024))
T_LIMIT=150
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
    for p in $(ps -o pid= -g "$PGID" 2>/dev/null); do
        echo "--- pid $p: status ---"
        grep -E '^(Name|State|VmRSS|VmSize|Threads):' "/proc/$p/status" 2>/dev/null
    done
    echo "--- per-thread CPU (top first; the spin form shows one tid at ~100%) ---"
    ps -L -o pid,tid,pcpu,stat,comm -p "$MGPID" 2>/dev/null | sort -k3 -rn | head -20
    echo "--- open fds of main ---"
    ls -l "/proc/$MGPID/fd" 2>/dev/null | tail -12
    if command -v eu-stack >/dev/null 2>&1; then
        echo "--- FULL eu-stack -p $MGPID (all threads) ---"
        timeout 30 eu-stack -p "$MGPID" 2>&1 | head -400
    else
        echo "(eu-stack not installed)"
    fi
    kill -TERM -"$PGID" 2>/dev/null
    sleep 5
    kill -KILL -"$PGID" 2>/dev/null
    echo "=== guard kill done ==="
fi

wait "$MGPID" 2>/dev/null
rc=$?
echo "matlab exit code: $rc (guard=${guard})"
echo "=== step log (durable; last STEP = hang point if guard fired) ==="
cat "$SCRATCH/steps.log" 2>/dev/null || echo "(no steps.log - did not reach STEP_A)"
echo "=== MATLAB stdout (block-buffered; may be partial if killed) ==="
cat "$SCRATCH/matlab.out"
echo "=== scratch contents ==="
ls -la "$SCRATCH"
echo

if [ "$guard" = none ] && [ "$rc" -eq 0 ] && grep -q "STEP_F done" "$SCRATCH/steps.log" 2>/dev/null; then
    echo "=== canary 0c2 PASS: all steps completed, bug absent: $(date) ==="
else
    echo "=== canary 0c2 FAIL/INCONCLUSIVE: guard=${guard} rc=$rc; last flushed STEP above names the hang point: $(date) ==="
fi
