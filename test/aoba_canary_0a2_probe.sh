#!/bin/bash
#PBS -N canary0a2_probe
#PBS -q lx
#PBS -b 1
#PBS -l elapstim_req=00:10:00
#PBS -j o
#PBS -v OMP_NUM_THREADS=1
#
# Follow-up to canary 0a (req 485805). 0a found:
#   - parpool('local',64) rejected: local profile NumWorkers capped at 63
#   - the job's `nproc` reports 1 (MATLAB clearly sees ~64 cores)
# This job pins down:
#   - how many cores the job actually has (shell vs MATLAB views, cpuset)
#   - whether a 63-worker pool runs cleanly
#   - whether 64 workers is achievable by raising the profile cap
#     (cl.save persists in ~/.matlab across jobs -> fixes production)
#
# Submit from the repo checkout:  qsub test/aoba_canary_0a2_probe.sh

source /etc/profile.d/modules.sh
module purge
module load matlab/R2026b
cd "$PBS_O_WORKDIR" || exit 1

echo "=== canary 0a2: CPU/topology + worker cap probe ==="
echo "HOST=$(hostname)"
echo "DATE=$(date)"
echo "--- shell view ---"
type nproc 2>&1 | head -2
echo "nproc=$(nproc)  nproc --all=$(nproc --all)"
lscpu 2>/dev/null | grep -E '^(CPU\(s\)|Model name|Thread|Core|Socket|CPU MHz)'
echo "taskset self: $(taskset -p $$ 2>/dev/null)"
echo "cgroup line: $(head -1 /proc/self/cgroup 2>/dev/null)"
cgrel=$(head -1 /proc/self/cgroup 2>/dev/null | awk -F: '{print $3}')
for f in "/sys/fs/cgroup/cpuset${cgrel}/cpuset.cpus" "/sys/fs/cgroup${cgrel}/cpuset.cpus.effective" "/sys/fs/cgroup/cpuset${cgrel}/cpuset.cpus"; do
    [ -r "$f" ] && echo "cpuset file $f: $(head -c 120 "$f" 2>/dev/null)"
done
echo "cpuinfo processors: $(grep -c '^processor' /proc/cpuinfo)"
echo "--- MATLAB view + pool probes ---"
matlab -batch "fprintf('PROBE1 numCores=%d profile_NumWorkers=%d\n', feature('numCores'), parcluster('local').NumWorkers); try, p = parpool('local', 63); wait(p); x = zeros(1, 63); parfor i = 1:63, x(i) = i, end; assert(isequal(x, (1:63)'), 'parfor63 wrong'); fprintf('PROBE2 pool63 OK workers=%d\n', p.NumWorkers); delete(p); catch e, fprintf('PROBE2 pool63 FAIL: %s\n', e.message), end; try, cl = parcluster('local'); cl.NumWorkers = 64; cl.save; p = parpool('local', 64); wait(p); x = zeros(1, 64); parfor i = 1:64, x(i) = i, end; assert(isequal(x, (1:64)'), 'parfor64 wrong'); fprintf('PROBE3 pool64 OK workers=%d (profile cap raised and saved)\n', p.NumWorkers); delete(p); catch e, fprintf('PROBE3 pool64 FAIL: %s\n', e.message), end; fprintf('PROBE_DONE\n');"
rc=$?
echo "matlab rc=$rc"
echo "=== canary 0a2 complete: $(date) ==="
exit "$rc"
