#!/bin/bash
#PBS -N canary0a3_pool
#PBS -q lx
#PBS -b 1
#PBS -l elapstim_req=00:10:00
#PBS -j o
#PBS -v OMP_NUM_THREADS=1
#
# Follow-up to canary 0a (485805) + 0a2 (485814). Established:
#   - node affinity mask = cores 1-63 (core 0 reserved) -> numCores=63
#   - parpool('local',63) creates; 64 is rejected (profile cap 63)
#   - nproc reports 1 despite 63-core affinity -> possible CFS quota;
#     if the job really has a 1-CPU quota, 63-way parallelism is an illusion
# 0a2's pool test then failed on script bugs (wait() is not a method on
# parallel.ProcessPool; Local cluster has no .save field in U1).
# This job:
#   - prints the job cgroup CPU quota / cpuset (resolves the nproc=1 mystery)
#   - runs a REAL 63-worker parfor with timing (throughput check: if the
#     wall time of 63 pause(0.25) iterations is ~0.25-1 s, cores are real;
#     if ~63x slower, a quota is throttling the job)

source /etc/profile.d/modules.sh
module purge
module load matlab/R2026b
cd "$PBS_O_WORKDIR" || exit 1

echo "=== canary 0a3: cgroup CPU quota + real 63-worker parfor ==="
echo "HOST=$(hostname)  DATE=$(date)"
echo "nproc=$(nproc)  nproc --all=$(nproc --all)"
echo "cgroup lines:"
cat /proc/self/cgroup
while IFS=: read -r _ ctl rel; do
    for q in "/sys/fs/cgroup/${ctl}${rel}/cpu.cfs_quota_us" \
             "/sys/fs/cgroup/${ctl}${rel}/cpu.cfs_period_us" \
             "/sys/fs/cgroup/${rel}/cpu.max" \
             "/sys/fs/cgroup/${ctl}${rel}/cpuset.cpus" \
             "/sys/fs/cgroup/${rel}/cpuset.cpus.effective"; do
        [ -r "$q" ] && echo "  $q = $(head -c 120 "$q" 2>/dev/null)"
    done
done < /proc/self/cgroup
echo "--- MATLAB: 63-worker parfor with timing ---"
matlab -batch "cl = parcluster('local'); fprintf('profile NumWorkers=%d numCores=%d\n', cl.NumWorkers, feature('numCores')); p = parpool('local', 63); nW = p.NumWorkers; fprintf('pool up: workers=%d (parpool blocked until ready)\n', nW); x = zeros(1, 63); t0 = tic; parfor i = 1:63, x(i) = i; pause(0.25), end; dt = toc(t0); assert(isequal(x, (1:63)'), 'parfor wrong values'); fprintf('PARFOR63_OK workers=%d wall_time=%.2fs (expect ~0.3-2s if 63 real cores; ~60s+ if quota-throttled)\n', nW, dt); delete(p); fprintf('PROBE_DONE\n');"
rc=$?
echo "matlab rc=$rc"
echo "=== canary 0a3 complete: $(date) ==="
exit "$rc"
