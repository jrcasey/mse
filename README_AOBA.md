# Running MSE on AOBA-S (LX)

**Branch: `aoba-s-batch`.** All functionality for running on AOBA-S — the
wrappers, loaders, compiler, submission/transfer scripts, job drivers, and
this readme — lives on the **`aoba-s-batch`** branch. Check it out (and keep
it pulled) before doing anything in this file; none of it is on `main`.
Note that the branch also carries some unrelated work-in-progress (the
GECKO/surrogate plan docs, `Copy_of_*.m`, `Surrogate_BatchSetup.m`) that is
**not** part of the AOBA-S functionality and is not used by any file below.

## Overview

Batch deployment of the existing per-point MSE solver (`runMSE`) over
**500,000 environmental samples × 69 GEM/StrMod strains = 34.5 M grid points**
on AOBA-S's LX queue (NQSV, Tohoku):

- **295 qsub jobs**, one per sample chunk (1,700 samples × all 69 strains).
  Each job = one LX node, one MATLAB instance, a 63-worker local parpool.
- **Per-point checkpointing:** every completed grid point writes its own
  `Solution_<idx>.mat` the moment it finishes, and existing files are
  skipped on any rerun → kills, timeouts, and NQSV maintenance reruns are
  idempotent (verified by the Phase 3 kill test on LX).
- **Output:** `/uhome/a02127/mse_prod<runTag>/` (the 5 TB home — same Lustre
  filesystem as `/short`, which was never provisioned for this project;
  decision 20261224). The full result set (~2 TB) **stays on LX**; raw
  results transfer to the local NAS as per-chunk tarballs
  (`transfer_chunks.sh`).
- **Sizing** (measured on LX, Phase 2): 22.8 s/point median →
  **3,468 node-hours ≈ 76,300 JPY**, ~25.6 h full-cluster wall (136 nodes),
  15 h hard kill per job.

The full rationale, phase-by-phase history, and operational forensics are in
`docs/developmentPlans/activePlans/aoba_s_deployment_plan.md`; day-to-day
cluster commands are in `usefulCommands.md`.

## Requirements

- **Mac:** ssh alias `Aoba-sfront` (used by `transfer_chunks.sh` and ad-hoc
  scp/ssh); the GitHub key in the ssh-agent (git on sfront uses the
  forwarded agent — `ssh -A`).
- **sfront (login node):** a checkout of this branch at `~/mse`;
  MATLAB R2026b as a module (`module load matlab/R2026b`; the license
  covers Parallel Computing + Optimization). **MATLAB cannot run on the
  login node** (even `disp(version)` aborts) — every MATLAB execution
  happens inside a qsub job.
- **LX queue access** under the default project `un0969` (`#PBS -A` omitted).
- **Data:** the 500k-sample CSV, currently on LX at
  `/uhome/a02127/mse_dry/data/envData/ECCODarwin_HullSampling/hitandrun_samples_6d.csv`
  (59 MB; gitignored user data, so it is not in the repo checkout). The
  strain models (`data/GEM/StrMod/*.mat`, 69 files) are in the repo.

## Code organization

### The wrapped pipeline (existing core — untouched except one data fix)

`runMSE.m` + `toolbox/core/*` (LPs, TpOpt/PhysOpt, uptake, temperature
correction, …) + `data/GEM/StrMod/` (69 strain models). The only core change
on this branch is a one-line data fix in `runMSE` (`StrMod5_growth` uses
`TCorr(1)` — the first OGT row is authoritative; user decision 20261224).
Everything below is new wrapper code around that pipeline; the per-point
input contract is `envDat = {Ammonia, Nitrite, Nitrate, Orthophosphate, T, Ed}`.

### The AOBA-S batch layer

| File | What it does |
|---|---|
| `toolbox/core/loadEnvSamples.m` | The 500k CSV → per-sample environment. Explicit unit declaration (nutrients are ln-transformed µM → `exp` + ×1000 → nM, which is what `runMSE` consumes), `SampleID` handling, NaN-exclusion log. |
| `toolbox/core/parEdFromPAR.m` | PAR → 400:2:686 nm downwelling spectrum (144 bands) per sample via a fixed reference shape → the `500000 × 144` `Ed` matrix. |
| `toolbox/wrappers/buildEnvMaster.m` | `buildEnvMaster(csvPath, outFile)` — loads the CSV via the two functions above and saves `env_master.mat`: per-sample state variables (nM, µmol photons m⁻² s⁻¹, °C), `Ed`, spectral grid, `FileNames`/`Gridding`/`Options` (passed to `runMSE` unchanged), and provenance. The single input to `mse_batch`. |
| `toolbox/wrappers/mse_batch.m` | **The single shared entry point** (local and AOBA-S): `mse_batch(cfg)`. Loads the chunk's env slice + all 69 strain models, `parpool('local', cfg.nWorkers)`, `parfor` over chunk × strain; each iteration runs `runMSE`, saves `Solution_<globalIdx>.mat` (idempotent skip-existing), catches failures to `failures.log`, and prints scalar progress every `cfg.progressEvery` iterations. |
| `toolbox/wrappers/aobaConfig.m` | The server `cfg`: `runTag`, `nSamplesPerChunk = 1700`, `nWorkers = 63`, `progressEvery = 630` (must be ≥ the worker count), `outRoot = /uhome/a02127/mse_prod<runTag>`. Called from the job script: `matlab -batch "mse_batch(aobaConfig(<chunkID>))"`. |
| `toolbox/wrappers/localConfig.m` | The local `cfg` (10 workers, small chunk, `data/output/local_test/`). |
| `run_local.m` | Local test harness: `run_local(chunkID)` runs the exact same code path as the server jobs (`mse_batch(localConfig(...))`) from the repo root — for Mac-side development, not part of the AOBA-S run. |
| `toolbox/analysis/compile_aoba_solutions.m` | `compile_aoba_solutions(solRoot, envFile, opts)` — metadata-driven compiler: reads each `Solution_<idx>.mat` (coordinates from the stored `strName`/`sampleID` fields, no legacy index arithmetic), compiles `FullSolution_<strain>.mat` per strain (500k-row arrays; one strain at a time, ~7–8 GB per strain at 500k), and reports the missing set (missing files cross-checked against each chunk's `failures.log`) to `missingIdx.mat` for resubmission. |
| `submit_aoba.sh` | Builds a `#PBS` script per chunk and `qsub`s it: `bash submit_aoba.sh [START END]` (default: all 295; 10 s between submissions → ~50 min). The config block at the top (queue, `runTag`, `elapstim`, …) must match `aobaConfig.m`. |
| `transfer_chunks.sh` | Mac-side transfer helper: for each completed chunk, `tar -cf` its `Solution/<chunkID>/` dir on LX (117,300 files → one ~3.4 GB stream), `scp` the tarball home, delete the tarball on LX (raw files stay). Idempotent/resumable; warns when a chunk's file count is short. `bash transfer_chunks.sh <localDir> [chunkID ...]`. |
| `test/test_mse_batch.m` | Local test suite: spectrum + loader unit tests, serial regression vs direct `runMSE`, idempotency, failure path, AMT13 smoke, real-data smoke. |
| `test/pct_canary.m` | Parallel Computing Toolbox health probe (run locally and in LX jobs). |
| `usefulCommands.md` | Cluster command reference: quota, status, cancel, logs, cost, per-chunk completion check, transfer. |
| `docs/developmentPlans/activePlans/aoba_s_deployment_plan.md` | The full plan: decomposition rationale, sizing table, phase-by-phase execution record (canary → dry run → benchmark), operational forensics. |

### One-off job drivers (`test/`)

Committed as the record of Phases 0–3; not needed for the production run,
but they are the templates for the production job scripts (master build,
compile) and for any rerun:

- `aoba_canary_0*.sh` — Phase 0 LX probes (env/modules, CPU affinity, 63-worker pool, PCT quirks, fgetl bug repro)
- `aoba_dry_1_masterbuild.sh` — dry run: env master build
- `aoba_dry_2_batch.sh` — dry run: 20-sample × 69-strain batch
- `aoba_dry_3_compile.sh` — dry run: compile
- `aoba_bench_p2.sh` + `bench_phase2.m` — Phase 2 benchmark (300-point `t_run` + per-worker RSS)
- `aoba_sched_probe.sh` + `parfor_sched_probe.m` — parfor wave-quantization A/B (why `progressEvery` is 630)

## Data layout on AOBA-S

```
/uhome/a02127/mse_prod_v<yyyymmdd>/
  env_master.mat                       # ~570 MB; built once per run
  Solution/<chunkID>/                  # chunkID = 1..295
      Solution_<globalIdx>.mat         # one per grid point, ~30 KB;
                                       # globalIdx = (strain-1)*500000 + sampleIdx
      failures.log                     # only if a point failed
  FullSolution_<strain>.mat            # 69 files, compiled at the end (~0.7-1 TB)
  missingIdx.mat                       # missing set for resubmission
  transfer/                           # transient per-chunk tarballs (deleted after transfer)
```

The dry-run reference tree is kept at `/uhome/a02127/mse_dry/`
(20 samples × 69 strains, fully compiled; its `env_master.mat` is also the
transfer-test payload used to measure the link speed).

## How to run

### Step 0 — one-time setup

1. **Mac:** confirm `ssh Aoba-sfront` works and the GitHub key is in
   `ssh-agent` (git on sfront needs the forwarded agent).
2. **sfront:** `cd ~/mse && git fetch origin && git checkout aoba-s-batch && git pull`.
3. Confirm the 500k CSV is on LX:
   `ls -l /uhome/a02127/mse_dry/data/envData/ECCODarwin_HullSampling/hitandrun_samples_6d.csv`.

### Step 1 — set the run tag

`runTag = _v<yyyymmdd>` (run start date) in **three** places — keep them in
sync, then commit/push and `git pull` on sfront:

- `toolbox/wrappers/aobaConfig.m` (`runTag`)
- `submit_aoba.sh` (`runTag`)
- `transfer_chunks.sh` (`RUNTAG` default)

### Step 2 — build the production env master (one node, ~2 min)

MATLAB cannot run on the login node, so this is a small qsub job. From
`~/mse` on sfront, create `prod_master.sh` (template:
`test/aoba_dry_1_masterbuild.sh`) and `qsub prod_master.sh`:

```bash
#!/bin/bash
#PBS -N prod_master
#PBS -q lx
#PBS -b 1
#PBS -l elapstim_req=00:10:00
#PBS -j o
#PBS -M casey.john.rossiter.e1@tohoku.ac.jp
source /etc/profile.d/modules.sh
module purge
module load matlab/R2026b
cd "$PBS_O_WORKDIR" || exit 1
ROOT=/uhome/a02127/mse_prod_v20261224      # match runTag
mkdir -p $ROOT/data/envData/ECCODarwin_HullSampling
cp /uhome/a02127/mse_dry/data/envData/ECCODarwin_HullSampling/hitandrun_samples_6d.csv \
   $ROOT/data/envData/ECCODarwin_HullSampling/
matlab -batch "addpath(genpath(pwd)); buildEnvMaster('$ROOT/data/envData/ECCODarwin_HullSampling/hitandrun_samples_6d.csv', '$ROOT/env_master.mat')"
echo "matlab rc=$?"
```

Check the `.o` log: 500,000 rows kept (3,351 sub-zero-°C rows flagged but
kept — see the plan doc's open items) and `env_master.mat` ≈ 570 MB.

### Step 3 — submit the chunk jobs (the run itself)

From `~/mse` on sfront:

```bash
bash submit_aoba.sh 1 20      # submit in waves; watch reqstat
bash submit_aoba.sh 21 60
...
bash submit_aoba.sh           # or all 295 at once (~50 min of submitting)
```

NQSV behavior at ~300 concurrent/outstanding jobs is the one unverified
item — submit in waves and watch `reqstat` queue depth (the plan doc lists
this as the only open question).

### Step 4 — monitor

- `reqstat` — QUE/RUN/EXT; cancel one job with `qdel <RequestID>`.
- `.o` logs flush only at job exit, so **progress is the file counts on
  disk**:
  ```bash
  ls /uhome/a02127/mse_prod_v20261224/Solution/1/ | wc -l   # target 117,300 (= 69 x 1700)
  # chunk 295 target is 13,800 (= 69 x 200)
  ```
- Per-point failures land in `Solution/<chunkID>/failures.log` (the run
  continues; the missing set ends up in `missingIdx.mat` at compile time).
- Kills and maintenance reruns are **safe**: existing files are skipped, so
  a restarted chunk recomputes only what is missing (Phase 3 kill test:
  `qdel` mid-run → resubmit skipped exactly the 570 completed points).

### Step 5 — transfer raw results to the local NAS (from the Mac)

As chunks finish, or after the run:

```bash
bash transfer_chunks.sh ~/mse_chunks          # all 295 chunks
bash transfer_chunks.sh ~/mse_chunks 1 5 9    # or specific chunks
```

Measured link ~1 Gbps: one 3.4 GB chunk tarball ≈ 50 s; the full ~1 TB
raw set ≈ 16 min. The script is idempotent — rerun it freely (it skips
chunks already local, reuses existing LX tarballs, and resumes after a
failed scp). On the NAS, `tar -xf Solution_chunk<N>.tar` from the target
results root recreates `Solution/<chunkID>/…`.

### Step 6 — compile the per-strain results (after all chunks complete)

Another small qsub job (template: `test/aoba_dry_3_compile.sh`). The
production compile reads 34.5 M small files, so it is a multi-hour task —
give it `elapstim_req=24:00:00` (the queue-bucket cap):

```bash
#!/bin/bash
#PBS -N prod_compile
#PBS -q lx
#PBS -b 1
#PBS -l elapstim_req=24:00:00
#PBS -j o
#PBS -M casey.john.rossiter.e1@tohoku.ac.jp
source /etc/profile.d/modules.sh
module purge
module load matlab/R2026b
cd "$PBS_O_WORKDIR" || exit 1
matlab -batch "addpath(genpath(pwd)); [FS, missing] = compile_aoba_solutions('/uhome/a02127/mse_prod_v20261224', '/uhome/a02127/mse_prod_v20261224/env_master.mat', struct('nWorkers', 63, 'memLimitGB', 8)); fprintf('COMPILE_DONE found=%d missing=%d fails=%d strainFiles=%d\n', missing.nFound, numel(missing.missingIdx), numel(missing.failIdx), numel(FS.strainFiles))"
echo "matlab rc=$?"
```

`memLimitGB=8` keeps only the small summary struct in memory; all 69
strains are always saved to disk as `FullSolution_<strain>.mat`, and the
missing set to `missingIdx.mat`.

### Step 7 — resubmit missing (if `missingIdx.mat` is non-empty)

`bash submit_aoba.sh <chunkID> <chunkID>` for the affected chunks
(skip-existing means only the missing points recompute), then re-run
Step 6. Typically this is a handful of chunks.

### Step 8 — transfer compiled results + acceptance

- rsync the 69 `FullSolution_<strain>.mat` (0.7–1 TB) home — resumable
  per file (unlike scp).
- Acceptance checks: file count 34,500,000 (minus the documented missing
  set); spot-check the growth surface (rises with nutrient enrichment at
  fixed light/T, unimodal in T, saturates in PAR); total cost within the
  ~76k JPY estimate. Record the git commit + run tag + env-master checksum
  in the plan doc's execution record.

## Operational notes (learned on LX — read before the first run)

- **No MATLAB on the login node** — even `disp(version)` aborts (rc 134).
  All MATLAB runs are qsub jobs; verify results on pulled files.
- **`.o` logs flush at job exit** — empty mid-run. Monitor by file counts
  on disk.
- **63 workers, not 64** — the cluster reserves core 0 (affinity mask
  1–63). Every job sets `OMP_NUM_THREADS=1` (one thread per worker, no
  oversubscription).
- **`elapstim_req` is a hard kill** (15 h for chunk jobs) — combined with
  skip-existing, a timeout loses nothing already flushed.
- **`progressEvery` must be ≥ the worker count** — with 25, the parfor
  runs in 25-point waves idling 38 of 63 workers per wave (2.53× wall
  slowdown, Phase 2 A/B probe 486727). The config uses 630.
- **NQSV auto-reruns jobs on maintenance** — safe by the same
  skip-existing argument.
- **sfront load-balances** sfront1/sfront2 and reaps idle ssh sessions
  (~1–2 h); reconnect is a quick passphrase.
- **Cost:** 22 JPY/node-hour on `lx` (vs 100 on the VE queues). Total run
  ≈ 76,300 JPY.

## Sizing (measured on LX, Phase 2 — 20261224)

| Quantity | Value |
|---|---|
| `t_run` per grid point | median 22.8 s (mean 22.8, p95 46.1, p99 64.6, max 103.3; n=300, 0 failures) |
| Worker peak RSS | median 1.09 GB, max 1.48 GB (0 of 63 above the plan's 3.5 GB rule) |
| Total work | 34.5 M × 22.8 s = 218,500 core-hours = 3,468 node-hours (63 cores/node) |
| Cost | ≈ 76,300 JPY @ 22 JPY/node-hour |
| Full-cluster wall (136 nodes) | ≈ 25.6 h (likely less with backfill) |
| Chosen chunk shape | 1,700 samples/chunk → chunk wall ≈ 11.8 h; 295 jobs; `elapstim_req` 15 h; last chunk 200 samples |
| Output volume | raw ~1 TB (34.5 M × ~30 KB); compiled ~0.7–1 TB (69 files) |
| sfront↔Mac transfer | ~1 Gbps measured → full raw set ≈ 16 min |
