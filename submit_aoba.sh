#!/bin/bash
# submit_aoba.sh — submit MSE sample-chunk jobs to AOBA-S LX (NQSV).
#
# Run from the mse checkout on sfront (the repo root; this script cd's
# into its own directory):
#
#   bash submit_aoba.sh              # submit chunks START..END below
#   bash submit_aoba.sh 10 20        # submit chunks 10..20
#
# Each chunk = one qsub job = one LX node (63 usable cores: the cluster
# reserves core 0 - canary 0a3, 20261223), running
#   matlab -batch "mse_batch(aobaConfig(<chunkID>))"
# with the #PBS header generated per chunk below. The MATLAB-side config
# (nSamplesPerChunk, runTag, /short root) lives in
# toolbox/wrappers/aobaConfig.m — keep the two in sync.
#
# NQSV notes (LX batch guide):
#   - single node only (-b 1), queue lx, elapstim_req is a hard kill
#   - stdout/stderr capped at 1 GB each (-j o merges them into one file)
#   - logs land as <JobName>.o<RequestID> in the submission directory
#   - status: reqstat ; cancel: qdel <RequestID>

set -u

# ---- run configuration (edit per run; must match aobaConfig.m) ----
queue=lx
ProjectCode=TODO_project      # from `project` on sfront; leave empty to use your primary project (#PBS -A is then omitted)
runTag=_v20261216             # must match aobaConfig.m runTag (set at production run start, Phase 4)
nSamplesPerChunk=1700         # Phase 2 (20261224): 12 h target job wall at the measured
                              # 22.8 s median t_run (63 workers; chunk wall ~11.8 h).
                              # 295 jobs for 500k samples (last chunk 200).
elapstim=15:00:00             # hard kill; Phase 2 set this (12 h target + 25%)
email=casey.john.rossiter.e1@tohoku.ac.jp
# -------------------------------------------------------------------

START=${1:-1}
END=${2:-$(( (500000 + nSamplesPerChunk - 1) / nSamplesPerChunk ))}  # chunk count
SLEEP=10                       # seconds between qsub calls

cd "$(cd "$(dirname "$0")" && pwd)" || exit 1

# Optional project directive (omit if ProjectCode is unset/placeholder).
AFLAG=""
if [[ -n "${ProjectCode}" && ! "${ProjectCode}" == TODO* ]]; then
    AFLAG="#PBS -A ${ProjectCode}"
fi

for chunk in $(seq "$START" "$END"); do
    script="/tmp/mse_aoba_${chunk}.sh"
    {
        echo '#!/bin/bash'
        echo "#PBS -N mse_${chunk}"
        echo "#PBS -q ${queue}"
        echo "#PBS -b 1"
        echo "#PBS -l elapstim_req=${elapstim}"
        echo "#PBS -j o"
        echo "#PBS -m be"
        echo "#PBS -M ${email}"
        echo "#PBS -v OMP_NUM_THREADS=1"
        [[ -n "$AFLAG" ]] && echo "$AFLAG"
        echo 'source /etc/profile.d/modules.sh'
        echo 'module purge'
        echo 'module load matlab/R2026b'
        echo 'cd "$PBS_O_WORKDIR" || exit 1'
        echo "matlab -batch \"mse_batch(aobaConfig(${chunk}))\""
    } > "$script"

    qsub "$script" || { echo "qsub failed for chunk ${chunk}"; break; }
    echo "submitted chunk ${chunk} (RequestID printed by qsub; log: mse_${chunk}.o<RequestID>)"
    rm -f "$script"
    sleep "$SLEEP"
done

echo "done. Track with: reqstat"
