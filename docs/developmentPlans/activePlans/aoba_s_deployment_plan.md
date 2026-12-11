# Plan: Deploy MSE on AOBA-S LX (NQSV x86 Vector Host queue)

> **Status (2026-12-09):** drafted with the user; all locked decisions below are
> user-confirmed. Not yet started.

**Locked decisions:**

- **Workload:** `N_samples = 500,000` synthetic environmental samples × **69 strains** (current `data/db/strainList.mat`) = **34.5 M grid points**
- **Target:** AOBA-S LX environment (from 2026-12-01): front-end `sfront.cc.tohoku.ac.jp`, queue `lx`, 136 nodes × 64 AMD EPYC cores / 240 GB RAM per node, 22 JPY/node-hour
- **One MATLAB instance per node**; inner parallelism via `parfor` + `parpool('local', 64)` (Parallel Computing Toolbox). Local test build uses **10 workers** (14-core machine)
- **MATLAB version on AOBA-S: R2026b** (`module load matlab/R2026b`)
- **Light:** the dataset provides **PAR only** → synthesize the 400–686 nm (2 nm bands) downwelling spectrum per sample from a fixed canonical spectral shape (`parEdFromPAR.m`). Spectral quality is held constant across the hull — a deliberate modeling choice, to be documented in the paper
- **Data:** synthetic sampling of a hull around the state-variable distribution; **no spatial or temporal component**; each row = one sample of (PAR, T, NH4, NO2, NO3, PO4). Input format: long CSV, see §Input data spec
- **Decomposition:** one `qsub` job = **sample-chunk × all 69 strains**; chunk size set in Phase 2 so each job lands at ~6–12 h wall-time (tight `elapstim_req` improves NQSV backfill priority)
- **Checkpointing:** per-grid-point `Solution_<idx>.mat` written by each worker on every completed iteration (idempotent: existing files are skipped) → NQSV's default automatic rerun (`-r y`) is safe; a time-limit kill loses nothing already flushed
- **Threads:** `#PBS -v OMP_NUM_THREADS=1` → 64 workers × 1 OMP thread = exactly 64 cores, no oversubscription (the LPs and `fmincon` are single-threaded)
- **Output:** `/short/<ProjectCode>/mse/<version>/` (avoids the 5 TB `/uhome` quota). `version = _v<yyyymmdd>`, matching the existing `BatchSetup` convention
- **Email notifications:** `casey.john.rossiter.e1@tohoku.ac.jp`
- **No changes** to `runMSE`, the GEMs, or the RAVEN bundle — only new wrappers/loaders/compilers around the existing pipeline
- **Local/server parity:** one shared MATLAB entry point (`mse_batch`) for the 10-worker local runs and the 64-worker server jobs

## Background / current state

Current deployment (MIT, SLURM):

- `toolbox/wrappers/BatchSetup.m` — defines `FileNames`, `Gridding`, `Options`, loads + formats the AMT13 environmental data into `CruiseData`; saves all four to `data/output/`
- `toolbox/wrappers/mse.m` — one grid point per SLURM array task: reads `SLURM_ARRAY_TASK_ID`, maps it to (station, depth, strain) via `ind2sub`, loads the strain model, builds `envDat` with `getEnvVars`, calls `runMSE`, saves `Solution_<idx>.mat` to `/nobackup1/jrcasey/`
- `job2.sh` / `Job_loop.sh` — SLURM array submission in batches
- `toolbox/analysis/get_AMT_Results_server.m` — compiles the per-grid-point files into one `FullSolution` struct (fragile points: assumes `Solution_1.mat` is in the CWD, and hard-codes the legacy (station, depth, strain) index arithmetic)

Per-grid-point compute (`runMSE`): 2× `fmincon` (TpOpt, PhysOpt) + ~6 `linprog` LPs, single-threaded. Strain models are small (~240 KB on disk; `data/GEM/StrMod.mat`, 16 MB for all 69; **measured 2026-12-09:** 4.36 MB in memory per StrMod, 1484 rxns / 1282 mets, so all 69 ≈ 300 MB). A `Solution` struct is ~25–30 KB on disk (fluxes + shadow vectors dominate). The only per-grid-point input contract is `envDat = {Ammonia, Nitrite, Nitrate, Orthophosphate, T, Ed}` — everything else is reused as-is.

Key differences on AOBA-S:

| Aspect | MIT (SLURM) | AOBA-S LX (NQSV) |
|---|---|---|
| Parallelism model | one MATLAB per array task, no inner parallelism | **one MATLAB per node**, `parfor` inside (64 cores) |
| Submission | `sbatch --array` | `qsub` + `#PBS` directives, queue `lx`, `#PBS -b 1` |
| Status/cancel | `squeue` / `scancel` | `reqstat` (QUE/RUN/EXT/gone) / `qdel <RequestID>` |
| Scratch storage | `/nobackup1` | `/short/<ProjectCode>` (large data) vs `/uhome` (5 TB quota) |
| MATLAB | `module load mit/matlab/2019a` | `source /etc/profile.d/modules.sh; module purge; module load matlab/R2026b` (module load can fail inside job scripts otherwise — NEC SDK defaults) |
| Cost | n/a | 22 JPY/node-hour (vs 100 for VE queues) |

AOBA-S operational constraints that shape the design (from the LX batch guide):

- **No heavy work on `sfront`** — all compute goes through `qsub` to `lx`
- **Single node only** (`-b 1`, no `--venode`); ≤ 64 cores, ≤ 240 GB RAM total per job
- **`elapstim_req` is a hard kill** — request a tight-but-sufficient wall-time; better backfill priority
- **stdout/stderr capped at 1 GB each** — exceeding it kills the job immediately; log scalar progress only
- **`EXT` stalls** usually mean the storage quota is full — hence `/short` for outputs
- CRLF → `nkf --overwrite -Lu <script>` if a script is edited on Windows (the repo is edited on macOS, so this is a standing precaution only)

## Target architecture

```
qsub job  (1 node: 64 cores / 240 GB, R2026b, queue lx)
└─ MATLAB (matlab -batch "mse_batch(aobaConfig(<chunkID>))")   [local: mse_batch(localConfig())]
   ├─ load env master file → slice this chunk (C samples × 144 λ ≈ 1 MB)
   ├─ preload all 69 StrMods into a cell array (broadcast once to workers)
   ├─ parpool('local', 64)
   └─ parfor k = 1:(C × 69)
      ├─ (sampleRow, strain) ← k ; envDat from the chunk slice
      ├─ Solution = runMSE(...)                      % unchanged
      ├─ save Solution_<globalIdx>.mat               % per-iteration checkpoint
      └─ try/catch → failures.log                    % (idx + message)
```

Design notes:

1. **Job = sample-chunk × all 69 strains.** Rationale: the number of *jobs* stays small (≈ `N_samples / chunk`, i.e. a few hundred for 500k samples), each job's runtime is bounded, and a strain-varying inner loop keeps all 69 models resident in each worker (one broadcast of ~300 MB — measured 4.36 MB in memory per StrMod — vs. a disk read per iteration). The alternative decomposition (strain × chunk) would create ~50k jobs for the same wall-time targets — excessive queue-management overhead for NQSV.
2. **Global index & naming.** `globalIdx = ind2sub([69, N_samples], k)` (strain-major). Files are named `Solution_<globalIdx>.mat` — the same convention the MIT pipeline used, so the result files are directly compatible with the existing analysis expectations. Each `Solution` struct also stores `strName`, `sampleID`, and the row index, so downstream compilation never needs to re-derive coordinates from the index.
3. **Checkpointing = one file per grid point**, sharded by chunk: `/short/<Proj>/mse/<version>/Solution/<chunkID>/Solution_<globalIdx>.mat`. Workers only ever write distinct files, so 64-way concurrent writes are safe without locking. Idempotency: the worker body checks `exist(file,'file')` and skips. Consequences:
   - a time-limit kill or node failure loses nothing flushed (≥ the last completed iteration);
   - NQSV's default maintenance rerun (`-r y`) simply recomputes the missing tail;
   - resubmission after any failure is a single `qsub` of the same chunk.
   - **File-count risk:** 34.5 M small files (~30 KB each → ~1 TB total). This is the main open scalability concern; Phase 0 checks `/short` filesystem type, quota, and inode limits. **Plan B** (only if the file count proves problematic): per-worker v7.3 `matfile` append (`<chunkID>_w<workerID>.mat`, 64 files per job ≈ 47k files total), with skip-logic driven by reading back variable names. Do not adopt Plan B preemptively.
4. **Memory budget (to be confirmed in the Phase 2 benchmark):** per worker ≈ one copy of the 69-model cell (~300 MB — measured: 4.36 MB in memory per StrMod, 1484 rxns / 1282 mets) + transient `StrMod2/3/4` (tens of MB) + env slice row → ~0.5–1 GB peak; × 64 workers ≈ 32–64 GB « 240 GB. Client (job) process holds the chunk slice (≈ 1 MB) + failure log. If a worker's measured RSS exceeds ~3.5 GB, drop to 32 workers (chunk size is rescaled accordingly).
5. **Failure handling.** `try/catch` in the worker body appends `<globalIdx>\t<message>` to `failures.log` in the chunk directory and the iteration is skipped (the grid point simply has no file). After the full run, `compile_aoba_solutions.m` reports the missing set; those indices are resubmitted as a small job (or re-run locally if there are few).
6. **Progress & logging.** The client prints one line per completed iteration batch (scalar counters only — the 1 GB log cap). No MATLAB workspace dumps, no array printing anywhere in the wrappers (all statements semicolon-terminated).
7. **Local (MacBook Pro M4) ↔ AOBA-S parity: one entry point, two configs.** `mse_batch(cfg)` is the single code path; `cfg` is a struct: `{nWorkers, chunkID, nSamplesPerChunk, outRoot, envFile, modelDir}`. Two thin config builders supply it:
   - `localConfig()` → `nWorkers = 10`, small `nSamplesPerChunk` (e.g. 20), `outRoot = 'data/output/local_test/'`. Called by `run_local.m`.
   - `aobaConfig(chunkID)` → `nWorkers = 64`, production `nSamplesPerChunk` (Phase 2), `outRoot = '/short/<Proj>/mse/<version>/'`. Called from the job script via `matlab -batch "mse_batch(aobaConfig(3))"`.
   
   **No separate Parallel Computing Toolbox configuration is needed on either machine.** Both use the plain local pool — `parpool('local', cfg.nWorkers)` — a single-node shared-memory pool, which is exactly the AOBA-S model (one MATLAB per node; `-b 1`, no MPI/cluster profile, no `--venode`). PCT's local profile is per-machine and per-user (stored in each machine's own MATLAB preferences, never shared), so there is nothing to configure on AOBA-S and nothing to keep in sync: each machine's `parpool('local', ...)` just spawns worker processes on that machine. The only machine-dependent values are `nWorkers`, `outRoot`, and the chunk/index range — all carried in `cfg`. Phase 0 verifies the pool actually comes up on both machines (10 workers locally, 64 in the canary job) rather than assuming it.

## Input data spec (for the 500k-sample array)

**Long CSV, one row per sample:**

```csv
SampleID,PAR,T,NH4,NO2,NO3,PO4
S000001,382.5,24.1,1.2,0.35,12.4,2.8
S000002,148.2,23.9,2.1,0.41,15.9,3.1
```

- `SampleID` — optional but desirable: unique string per sample (lets results trace back to the hull point; stored inside every `Solution`).
- `PAR` — µmol photons m⁻² s⁻¹
- `T` — °C
- `NH4`, `NO2`, `NO3`, `PO4` — µmol/L (= nM)
- Optional, if the hull generator tracks provenance: an `origin` column (e.g. `observed` vs `synthetic`, or the anchor sample ID) — useful for interpreting the growth surface, ignored by the pipeline.

Loader behavior (`loadEnvSamples.m`, new — the legacy `getCruiseData` is *not* reused because it bakes in `×1000` unit conversions and an `Ammonium→Ammonia` rename):

- Explicit unit declaration; PAR is converted to the spectrum convention below (×3.6)
- Range sanity checks with **warnings, not silent zeroing** (the legacy loader zeros profiles with < 3 valid points — the new loader flags rows with `T` outside 0–35 °C, negative nutrients, or `PAR ≤ 0`, and the user decides whether to exclude them before submission)
- NaN rows are reported by `SampleID` and excluded with an explicit log

## Spectrum synthesis (`parEdFromPAR.m`, new)

The photoacclimation step consumes the full downwelling spectrum `Ed` (400–686 nm, 2 nm bands), not PAR (PAR is used only in the legacy plotting scripts). With PAR-only input:

1. Pick one **reference spectral shape** `shape(λ)` on the 400:2:686 nm grid, normalized to `sum(shape) = 1`. Source: a mid-depth (~50 m) open-ocean profile from the existing AMT13 HyperPro archive (`data/envData/IrrDat.mat`, after `standardizeIrr`), documented in the function header. (The AMT13 data are open-ocean Atlantic — an appropriate canonical shape for a *Prochlorococcus* study.)
2. Per sample: `Ed(row, λ) = PAR[row] × 3.6 × shape(λ)` — the ×3.6 converts µmol photons m⁻² s⁻¹ → mmol photons m⁻² h⁻¹, the per-band units `runMSE` expects (same convention as `standardizeIrr` output). By construction `sum(Ed, 2) = PAR × 3.6`.
3. `Ed` is built **once at setup time** and stored in the env master file as a `500000 × 144` double (~576 MB, v7 `.mat`), so jobs and local runs never re-synthesize it.

Deliberate modeling choice: spectral *quality* is held constant across the hull; the hull explores PAR *intensity* × T × nutrients. If spectral shape should later become an axis (e.g. open-ocean vs coastal shapes), `parEdFromPAR` is the single swap point.

## Files

| Action | File | Purpose |
|---|---|---|
| new | `toolbox/core/loadEnvSamples.m` | CSV → env struct: units, sanity checks, `SampleID` handling, NaN exclusion log |
| new | `toolbox/core/parEdFromPAR.m` | PAR → `Ed` on the 400:2:686 nm grid via the reference shape; builds the `500000 × 144` Ed matrix at setup |
| new | `toolbox/wrappers/mse_batch.m` | **Single shared entry point (local + AOBA-S):** `mse_batch(cfg)` where `cfg = {nWorkers, chunkID, nSamplesPerChunk, outRoot, envFile, modelDir}`. Loads the chunk's env slice + all 69 models, `parpool('local', cfg.nWorkers)`, `parfor` with per-iteration save / try/catch / skip-existing, failure log, scalar progress lines |
| new | `toolbox/wrappers/localConfig.m` | Returns the local `cfg`: `nWorkers = 10`, small `nSamplesPerChunk`, `outRoot = 'data/output/local_test/'` |
| new | `toolbox/wrappers/aobaConfig.m` | Returns the server `cfg` for a `chunkID`: `nWorkers = 64`, production `nSamplesPerChunk`, `outRoot = '/short/<Proj>/mse/<version>/'` (project/version read from a small header block or args) |
| new | `submit_aoba.sh` | Reads a small config block (chunk table, version, `/short` root, email), emits one `qsub` per chunk with the full `#PBS` header: `-q lx`, `-b 1`, tight `elapstim_req`, `-N mse_<chunkID>`, `-j o`, `-m be -M casey.john.rossiter.e1@tohoku.ac.jp`, `-v OMP_NUM_THREADS=1`, `source /etc/profile.d/modules.sh; module purge; module load matlab/R2026b`, `cd "$PBS_O_WORKDIR" \|\| exit 1`, `matlab -batch "mse_batch(aobaConfig(<chunkID>))"` |
| new | `run_local.m` | Local test harness: `mse_batch(localConfig())` — `nWorkers = 10`, small subset, output to `data/output/local_test/`; identical code path to the server |
| new | `toolbox/analysis/compile_aoba_solutions.m` | Metadata-driven compiler: reads each `Solution_<globalIdx>.mat` (coordinates from the stored `strName`/`sampleID` fields, **no** legacy `ind2sub` arithmetic, no CWD-dependent `load Solution_1`); builds `FullSolution` per strain; reports the missing set (from `failures.log` + file count) as `missingIdx.mat` for resubmission |
| edit | `usefulCommands.md` | New "AOBA-S" section: ssh to `sfront`, `qsub`/`reqstat`/`qdel`/`project`/`uquota`, `/short` layout, `nkf`, cost math, log inspection |
| edit | `readme.md` | AOBA-S deployment note (queue, wrapper entry points, pointer to this plan) |
| edit | `.gitignore` | Ignore `data/output/local_test/`, `data/envData/env_master_v*.mat`, and any local result artifacts (the 500k-sample CSV and its env master file are user data — keep them out of git unless the user wants otherwise) |

`runMSE.m`, `getEnvVars.m` (interface only — the batch wrapper builds `envDat` directly from the sample row), all of `toolbox/core/` except the two new loaders, the GEMs, and the RAVEN bundle are **untouched**.

## Sizing & cost model

Total work `W = 34,500,000 × t_run` (seconds), where `t_run` is the median single-point runtime measured in Phase 2.

| Quantity | Formula |
|---|---|
| Total core-hours | `W / 3600` |
| Node-hours (64 cores/node) | `W / (64 × 3600)` |
| Wall-time, full cluster (136 nodes) | `W / (64 × 136 × 3600)` |
| Cost | node-hours × 22 JPY |
| Samples per chunk (target job wall-time `T_j`) | `T_j × 3600 × 64 / (69 × t_run)` |
| Job count | `⌈500,000 / chunk⌉` |

Scenarios (full cluster, 64 workers; `elapstim_req` = 1.25× target, capped below 24 h):

| `t_run` | Wall-time, 136 nodes | Node-hours | Cost | Jobs @ 8 h target | Jobs @ 12 h target |
|---|---|---|---|---|---|
| 15 s | ~16.5 h | ~2,250 | ~49k JPY | ~369 | ~246 |
| 30 s | ~33 h | ~4,490 | ~99k JPY | ~738 | ~492 |
| 60 s | ~66 h | ~8,980 | ~198k JPY | ~1,475 | ~984 |
| 120 s | ~132 h | ~17,970 | ~395k JPY | ~2,950 | ~1,968 |

Target job wall-time `T_j` ∈ {8 h, 12 h} is chosen in Phase 2 from the benchmark (tighter `elapstim_req` → better backfill, but more jobs to manage; NQSV job-count limits, if any, are checked in Phase 0).

Result storage: 34.5 M × ~30 KB ≈ **1 TB** of `Solution_*.mat` under `/short/<Proj>/mse/<version>/Solution/`. Compiled per-strain `FullSolution_<strain>.mat` ≈ 11 GB each (500k × ~23 KB; flux + shadow vectors dominate — a growth-only variant is ~6 MB each; all 69 strains ≈ 0.7–1 TB). Results **stay on AOBA-S**; locally we transfer the compiled per-strain files or growth-only matrices, not the raw ~1 TB.

## Procedure

### Phase 0 — Access & environment check (AOBA-S)

1. `ssh casey.john.rossiter.e1@sfront.cc.tohoku.ac.jp`; confirm login, shell, home quota (`uquota`)
2. `project` — record the billing project code (placeholder `-A` value for `submit_aoba.sh` until known; if the user's primary project is correct, `#PBS -A` can be omitted)
3. `git clone git@github.com:jrcasey/mse.git` on `sfront` (verify outbound GitHub/SSH works from the cluster; fallback: `scp -r` from local)
4. Inspect `/short/<ProjectCode>`: filesystem type, free space, quota, inode limits (informs the ~1 TB / 34.5 M-file decision and Plan B above)
5. Submit a **canary job** (trivial script, `#PBS -q lx -b 1 -l elapstim_req=00:10:00`):
   - `source /etc/profile.d/modules.sh; module purge; module load matlab/R2026b` must succeed *inside* the job
   - `matlab -batch "license('test','Parallel_Computing_Toolbox'); license('test','Optimization_Toolbox')"` must pass
   - `parpool('local', 64)` must create 64 workers; `printenv OMP_NUM_THREADS` in the job must show `1`
   - watch the full `reqstat` lifecycle: `QUE → RUN → EXT → (gone)`; confirm log naming `<JobName>.o<RequestID>` and that the 1 GB log cap is never approached
6. Local machine: confirm `parpool('local', 10)` works on the 14-core machine (PCT present; 14-core → 10 workers per user)
7. Confirm the 500k-sample CSV is available (or a representative subset) for Phases 1–2; if not, proceed with the AMT13 data for development and swap in the real array before Phase 4

### Phase 1 — Local development + regression

1. Implement `loadEnvSamples.m`, `parEdFromPAR.m`, `mse_batch.m`, `run_local.m`
2. **Regression (critical):** run the new `mse_batch` path **serially** (`nWorkers = 1`) on a handful of AMT13 grid points, using the legacy spectrum (`IrrDat.mat`) rather than the synthesized one, and compare the resulting `Solution` structs field-by-field against a direct `runMSE` call on the same inputs. Expect exact agreement (identical code path, identical data); any discrepancy indicates a wrapper bug, not numerical noise
3. **Spectrum unit test:** `sum(shape) == 1`; `sum(Ed,2) == PAR × 3.6` (to machine precision); `Ed` finite, non-negative; spot-check the shape against the raw HyperPro profile
4. 10-worker smoke test locally on the real (or placeholder) sample array: e.g. 50 samples × 3 strains = 150 points → verify file count, skip-existing behavior (re-run the same subset, expect zero recomputation), and `failures.log` handling (inject one bad row to confirm the catch path)
5. Commit

### Phase 2 — Benchmark & decomposition (local)

1. Time `runMSE` on ≥ 300 real sample points (10 workers): record median/p95 `t_run` and per-worker peak RSS (from the OS, e.g. `ps`/Activity Monitor, or `computer` memory query in the worker)
2. Fix: worker count (64 if RSS < ~3.5 GB, else 32), samples-per-chunk, `elapstim_req`, job count — from the sizing table
3. Estimate total cost; confirm with the user before Phase 3

### Phase 3 — AOBA-S dry run

1. Upload the env master file (`env_master_v<date>.mat`, ~576 MB + metadata) to `sfront` (scp; or generate on `sfront` from the CSV — generating on `sfront` also proves the setup script works there)
2. Submit 2 small jobs: chunk 1 with a 20-sample × 69-strain cap (override `nSamplesPerChunk` in the config), 64 workers
3. Verify: module load, pool size 64, `/short` writes, per-iteration checkpointing visible mid-run, merged log sane (< few MB), `reqstat` lifecycle, `EXT` completes promptly (i.e. no quota stall)
4. Kill-test (optional but recommended): `qdel` a running job mid-chunk, resubmit, confirm the skip-existing path recomputes only the missing tail
5. Dry-run compile: `compile_aoba_solutions.m` on the dry-run outputs; confirm zero missing and correct coordinates

### Phase 4 — Full run

1. Finalize `submit_aoba.sh` config (chunk table over all 500k samples, version tag, `/short` root, email); `qsub` all chunks from `sfront` (a submission loop with a small sleep between submissions, as in the old `Job_loop.sh`)
2. Monitor with `reqstat` (QUE/RUN counts, estimated start times); track per-chunk completion by file count (`Solution/<chunkID>/` should reach `69 × chunk_size` files)
3. On completion: run `compile_aoba_solutions.m` as a batch job on `lx` (compiling 34.5 M files is itself a multi-hour task — parfor over the file list); inspect `missingIdx.mat`
4. Resubmit missing indices (typically a handful of chunks) as small jobs; re-compile
5. Acceptance checks (§Verification), then transfer selected compiled results locally

### Phase 5 — Docs & closeout

1. `usefulCommands.md`: AOBA-S section
2. `readme.md`: deployment note
3. `.gitignore` updates
4. Fill in the execution record below; archive the plan to `completedPlans/`

## Verification

- **Regression (Phase 1):** serial `mse_batch` vs direct `runMSE` on identical AMT13 inputs — all `Solution` fields equal (growth, fluxes, BOF, TpOpt, `r_opt`, `pigAbs`, `S_star`)
- **Spectrum (Phase 1):** `parEdFromPAR` unit tests as listed
- **Idempotency (Phases 1 & 3):** re-running a completed subset produces zero new files and zero compute
- **Lifecycle (Phase 3):** canary + dry-run jobs pass the full `QUE → RUN → EXT → gone` cycle; `OMP_NUM_THREADS=1` observed in-job; logs < 1 GB by a wide margin
- **Full-run acceptance (Phase 4):**
  - file count == 34,500,000 (minus a documented, empty-or-tiny `missingIdx` set)
  - `compile_aoba_solutions.m` completes; spot-check the growth surface for plausibility (e.g. growth rises with nutrient enrichment at fixed light/T; unimodal in T; saturates in PAR)
  - total cost within the Phase 2 estimate
- **Reproducibility note:** record the git commit + `version` tag + env master file checksum used for the production run in the execution record

## Open items (do not block Phases 0–2)

- Billing project code (`project` on `sfront`) — needed for `#PBS -A` and the `/short` path
- Confirmation that NQSV has no practical cap on concurrent/outstanding jobs at the ~500–3000 job scale (observed in Phase 0/3)
- The real 500k-sample CSV (or its generating script) — development proceeds on AMT13/placeholder until it lands
- Whether per-strain `FullSolution_<strain>.mat` (~11 GB each) or growth-only (~6 MB each) is the preferred local transfer — decide at Phase 4 compile time

## Execution record

*(to be filled in during/after execution)*
