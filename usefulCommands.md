# Connecting to the MIT server
ssh -F $HOME/eofe-cluster/linux/config eofe7.mit.edu

# Submitting a batch job array using SLURM
## For a specified interval (e.g., iterations 15-29)
sbatch --array=15-29 -p sched_mit_darwin2 --time=12:00:00 job2.sh

## Looping through intervals
sh Job_loop.sh

#### Cancel a job
scancel -u jrcasey

#### compress results for download
zip -r All_Solutions.zip /nobackup1/jrcasey/

#Downloading data from MIT server locally
## Copying a single file to a local directory
scp -i /Users/jrcasey/eofe-cluster/linux/eofe-key jrcasey@eofe7.mit.edu:~/mse_AMT/All_Solutions.zip ~/Documents/MATLAB/CBIOMES/Data/Environmental_Data/Cruises/AMT13/

## Copying all results files to a local directory
scp -i /Users/jrcasey/eofe-cluster/linux/eofe-key -r jrcasey@eofe7.mit.edu:/nobackup1/jrcasey/. ~/Documents/MATLAB/CBIOMES/Data/Environmental_Data/Cruises/AMT13/mse_Results/

# Clean up scratch and home dir
rm -r /nobackup1/jrcasey/*

### Clean up mse (while logged in)
rm ~/mse_AMT/*.out
rm ~/mse_AMT/*.err
find . -name "matlab_crash*" -exec rm {} \;

##### List too long?
cd ~/
find . -name "*.out" -print0 | xargs -0 rm
find . -name "*.err" -print0 | xargs -0 rm
cd ~/mse_AMT/
find . -name "matlab_crash*" -exec rm {} \;

#### How many files?
ls -f . | wc -l

#### List top n files from sorted list
ls -ltu | head -10

# AOBA-S LX (NQSV)
## Connect
ssh casey.john.rossiter.e1@sfront.cc.tohoku.ac.jp

## Repository setup (one time)
git clone git@github.com:jrcasey/mse.git
cd mse
# if the checkout was edited on Windows: nkf --overwrite -Lu <script>

## Billing project / quota
project          # record the billing project code (needed for #PBS -A; un0969
                 # is the default project, so the flag is omitted)
uquota           # home dir quota (5 TB)

## Storage
/uhome/a02127/   # home dir, 5 TB quota — the run lives here
                 # (/short/un0969 was never provisioned; decision 20261224:
                 #  /short and /uhome are the same Lustre filesystem)
Layout used by the wrappers:
  /uhome/a02127/mse_prod<version>/env_master.mat
  /uhome/a02127/mse_prod<version>/Solution/<chunkID>/Solution_<globalIdx>.mat
  /uhome/a02127/mse_prod<version>/FullSolution_<strain>.mat
  /uhome/a02127/mse_prod<version>/transfer/   # transient per-chunk tarballs
The dry-run tree /uhome/a02127/mse_dry/ is kept as reference.

## Submit
bash submit_aoba.sh            # chunks per the header block (edit it first)
bash submit_aoba.sh 10 20      # chunks 10..20 only
# one job per chunk: 1 node, -b 1, queue lx, OMP_NUM_THREADS=1
# MATLAB R2026b is loaded inside the job via:
#   source /etc/profile.d/modules.sh; module purge; module load matlab/R2026b

## Status / cancel
reqstat                  # QUE / RUN / EXT (exited) / gone
qdel <RequestID>         # cancel one job
qdel -u casey.john.rossiter.e1   # cancel all of your jobs (careful)

## Logs
# merged stdout+stderr: <JobName>.o<RequestID> in the submission dir
ls -lt mse_*.o* | head
tail -50 mse_<chunkID>.o<RequestID>
# stdout/stderr are capped at 1 GB each; the wrappers log scalar progress only

## Cost
22 JPY per node-hour on lx (vs 100 on the VE queues).
node-hours = total core-hours / 63 (63 usable cores per node — core 0 is
reserved by the cluster). See the sizing table in
docs/developmentPlans/activePlans/aoba_s_deployment_plan.md.

## Per-chunk completion check
# a finished chunk has 69 x chunk_size files:
ls /uhome/a02127/mse_prod<version>/Solution/<chunkID>/ | wc -l

## Transfer to local (from the Mac, not on sfront)
bash transfer_chunks.sh ~/mse_chunks          # all 295 chunks, as tarballs
bash transfer_chunks.sh ~/mse_chunks 1 5 9    # specific chunks
# One tarball per chunk (~3.4 GB, ~50 s on the measured ~1 Gbps link; the
# full 1 TB raw set ~16 min). Idempotent/resumable; tarballs are deleted
# on LX after transfer, raw .mat files stay (decision 20261224).

## Local test pipeline (identical code path to the server jobs)
matlab -batch "run('test/test_mse_batch.m')"   # Phase 1 regression + smoke
matlab -batch "run_local"                       # chunk 1 with localConfig()

