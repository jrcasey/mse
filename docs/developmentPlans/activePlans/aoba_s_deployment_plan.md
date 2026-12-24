# Plan: Deploy MSE on AOBA-S LX (NQSV x86 Vector Host queue)

> **Status (2026-12-18):** Phase 1 implemented (uncommitted on `aoba-s-batch`
> until the test suite passes); the real 500k-sample dataset has landed
> (see §Input data spec) and is wired into the loader; suite sections 1–6
> pass, and the §6→§7 OOM kill is diagnosed as machine memory overcommit
> (stuck `MathWorksServiceHost` + compressor thrash), not a code leak —
> see Execution record.

**Locked decisions:**

- **Workload:** `N_samples = 500,000` synthetic environmental samples × **69 strains** (current `data/db/strainList.mat`) = **34.5 M sampled points**
- **Target:** AOBA-S LX environment (from 2026-12-01): front-end `sfront.cc.tohoku.ac.jp`, queue `lx`, 136 nodes × 64 AMD EPYC cores / 240 GB RAM per node, 22 JPY/node-hour
- **One MATLAB instance per node**; inner parallelism via `parfor` + `parpool('local', 64)` (Parallel Computing Toolbox). Local test build uses **10 workers** (14-core machine)
- **MATLAB version on AOBA-S: R2026b** (`module load matlab/R2026b`)
- **Light:** the dataset provides **PAR only** → synthesize the 400–686 nm (2 nm bands) downwelling spectrum per sample from a fixed canonical spectral shape (`parEdFromPAR.m`). Spectral quality is held constant across the hull — a deliberate modeling choice, to be documented in the paper
- **Data:** the real 500k-sample array arrived 2026-12-17: hit-and-run MCMC samples over the ECCO-Darwin convex hull (surrogateDarwin project); **no spatial or temporal component**; each row = one sample of (NO3, NO2, NH4, PO4, T, PAR), nutrients ln-transformed in µM. See §Input data spec
- **Decomposition:** one `qsub` job = **sample-chunk × all 69 strains**; chunk size set in Phase 2 so each job lands at ~6–12 h wall-time (tight `elapstim_req` improves NQSV backfill priority)
- **Checkpointing:** per-grid-point `Solution_<idx>.mat` written by each worker on every completed iteration (idempotent: existing files are skipped) → NQSV's default automatic rerun (`-r y`) is safe; a time-limit kill loses nothing already flushed
- **Threads:** `#PBS -v OMP_NUM_THREADS=1` → 64 workers × 1 OMP thread = exactly 64 cores, no oversubscription (the LPs and `fmincon` are single-threaded)
- **Output:** `/uhome/a02127/mse_prod<version>/` (user decision 20261224: the 5 TB `/uhome` — same Lustre fs as `/short`, which was never provisioned for `un0969`; the ~2 TB run fits with ~3 TB headroom, and the full result set stays on LX). `version = _v<yyyymmdd>`, matching the existing `BatchSetup` convention
- **Email notifications:** `casey.john.rossiter.e1@tohoku.ac.jp`
- **No changes** to `runMSE`, the GEMs, or the RAVEN bundle — only new wrappers/loaders/compilers around the existing pipeline
- **Local/server parity:** one shared MATLAB entry point (`mse_batch`) for the 10-worker local runs and the 64-worker server jobs *(local runs are serial for now — this machine's R2025b PCT is broken; see Execution record)*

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
| Storage | `/nobackup1` | `/uhome` (5 TB quota; the run lives here — `/short` was never provisioned for `un0969`, decision 20261224) |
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

## Input data spec (the 500k-sample array)

**The real dataset arrived 2026-12-17:** `data/envData/ECCODarwin_HullSampling/hitandrun_samples_6d.csv` (gitignored user data). Generated by hit-and-run MCMC sampling over the ECCO-Darwin convex hull — surrogateDarwin project (`src/sampling/hitandrun.py`; hull artifact `data/convex_hull_6d.pkl`).

**Headerless CSV, 500,000 rows, 6 columns in this exact order:**

| col | var | content |
|---|---|---|
| 1 | NO3 | ln of nitrate concentration (µM) |
| 2 | NO2 | ln of nitrite concentration (µM) |
| 3 | NH4 | ln of ammonium concentration (µM) |
| 4 | PO4 | ln of phosphate concentration (µM) |
| 5 | THETA | potential temperature, °C (linear) |
| 6 | PAR | µmol photons m⁻² s⁻¹ (linear) |

- Column order was **verified against the generator's hull artifact** (`convex_hull_6d.pkl` `variables` = `NO3, NO2, NH4, PO4, THETA, PAR`; hull ranges match the CSV ranges). Note the first two nutrient columns are **NO3 then NO2**.
- Nutrients are **natural-log** transformed (generator `LOG_VARS`, applied with `np.log` to µM values; sub-1e-12 µM values are floored before logging).
- No SampleID column: the loader generates `S000001`…`S500000` in row order.

**Units the MSE pipeline needs (verified 2026-12-17):**

- `envDat.Ammonia/Nitrite/Nitrate/Orthophosphate` must be in **nM** (nmol L⁻¹): `getTpOptParams` does `1e-6 * conc` to obtain mol m⁻³ (1 nM = 1e-6 mol m⁻³), and the legacy `getCruiseData` ×1000's its nutrients ("Change some units to nM"). (The earlier draft's "µmol/L (= nM)" was a unit error — µmol/L is µM.)
- `loadEnvSamples` applies the conversion: `nM = exp(ln_µM) × 1000`; the env master therefore stores nutrients in **nM** (matching `envDat` / `runMSE`).
- `T` in °C and `PAR` in µmol photons m⁻² s⁻¹ pass through unchanged (PAR is ×3.6'd to mmol m⁻² h⁻¹ inside `parEdFromPAR`).

**Declaration in `buildEnvMaster.m`:** `loadOpts.columnMap = {'NO3','NO2','NH4','PO4','T','PAR'}`, `loadOpts.logNutrients = 'ln'`, `loadOpts.nutrientUnits = 'uM'`.

Loader behavior (`loadEnvSamples.m`, extended 2026-12-17 — the legacy `getCruiseData` is *not* reused because it bakes in `×1000` conversions and an `Ammonium→Ammonia` rename):

- Explicit unit declaration via `opts` (`logNutrients`, `nutrientUnits`, `columnMap`); output always in the MSE native contract (nM nutrients, °C, PAR in µmol m⁻² s⁻¹)
- Range sanity checks with **warnings, not silent zeroing** (the legacy loader zeros profiles with < 3 valid points — the new loader flags rows with `T` outside 0–35 °C, negative nutrients, or `PAR ≤ 0`, and the user decides whether to exclude them before submission). The production hull has 3,351 rows (0.67%) with `T < 0` — an ECCO potential-temperature artifact near the freezing point — flagged, kept, decided at submission time.
- NaN rows are reported by `SampleID` and excluded with an explicit log (the production CSV contains none)

## Spectrum synthesis (`parEdFromPAR.m`, new)

The photoacclimation step consumes the full downwelling spectrum `Ed` (400–686 nm, 2 nm bands), not PAR (PAR is used only in the legacy plotting scripts). With PAR-only input:

1. Pick one **reference spectral shape** `shape(λ)` on the 400:2:686 nm grid, normalized to `sum(shape) = 1`. Source: a mid-depth (~50 m) open-ocean profile from the existing AMT13 HyperPro archive (`data/envData/IrrDat.mat`, after `standardizeIrr`), documented in the function header. (The AMT13 data are open-ocean Atlantic — an appropriate canonical shape for a *Prochlorococcus* study.)
2. Per sample: `Ed(row, λ) = PAR[row] × 3.6 × shape(λ)` — the ×3.6 converts µmol photons m⁻² s⁻¹ → mmol photons m⁻² h⁻¹, the per-band units `runMSE` expects (same convention as `standardizeIrr` output). By construction `sum(Ed, 2) = PAR × 3.6`.
3. `Ed` is built **once at setup time** and stored in the env master file as a `500000 × 144` double (~576 MB, v7 `.mat`), so jobs and local runs never re-synthesize it.

Deliberate modeling choice: spectral *quality* is held constant across the hull; the hull explores PAR *intensity* × T × nutrients. If spectral shape should later become an axis (e.g. open-ocean vs coastal shapes), `parEdFromPAR` is the single swap point.

## Files

| Action | File | Purpose |
|---|---|---|
| new | `toolbox/core/loadEnvSamples.m` | CSV → env struct: explicit unit declaration (`logNutrients`, `nutrientUnits`, `columnMap`), ln/uM → nM conversion, `SampleID` handling, NaN exclusion log |
| new | `toolbox/core/parEdFromPAR.m` | PAR → `Ed` on the 400:2:686 nm grid via the reference shape; builds the `500000 × 144` Ed matrix at setup |
| new | `toolbox/wrappers/mse_batch.m` | **Single shared entry point (local + AOBA-S):** `mse_batch(cfg)` where `cfg = {nWorkers, chunkID, nSamplesPerChunk, outRoot, envFile, modelDir}`. Loads the chunk's env slice + all 69 models, `parpool('local', cfg.nWorkers)`, `parfor` with per-iteration save / try/catch / skip-existing, failure log, scalar progress lines |
| new | `toolbox/wrappers/localConfig.m` | Returns the local `cfg`: `nWorkers = 10`, small `nSamplesPerChunk`, `outRoot = 'data/output/local_test/'` |
| new | `toolbox/wrappers/aobaConfig.m` | Returns the server `cfg` for a `chunkID`: `nWorkers = 64`, production `nSamplesPerChunk`, `outRoot = '/short/<Proj>/mse/<version>/'` (project/version read from a small header block or args) |
| new | `submit_aoba.sh` | Reads a small config block (chunk table, version, `/short` root, email), emits one `qsub` per chunk with the full `#PBS` header: `-q lx`, `-b 1`, tight `elapstim_req`, `-N mse_<chunkID>`, `-j o`, `-m be -M casey.john.rossiter.e1@tohoku.ac.jp`, `-v OMP_NUM_THREADS=1`, `source /etc/profile.d/modules.sh; module purge; module load matlab/R2026b`, `cd "$PBS_O_WORKDIR" \|\| exit 1`, `matlab -batch "mse_batch(aobaConfig(<chunkID>))"` |
| new | `run_local.m` | Local test harness: `mse_batch(localConfig())` — `nWorkers = 1` (serial; local R2025b PCT broken — see Execution record), small subset, output to `data/output/local_test/`; identical code path to the server |
| new | `toolbox/analysis/compile_aoba_solutions.m` | Metadata-driven compiler: reads each `Solution_<globalIdx>.mat` (coordinates from the stored `strName`/`sampleID` fields, **no** legacy `ind2sub` arithmetic, no CWD-dependent `load Solution_1`); builds `FullSolution` per strain; reports the missing set (from `failures.log` + file count) as `missingIdx.mat` for resubmission |
| new | `test/aoba_canary_0{a,a2,a3,b,c,c2}*.sh` | Phase 0 LX canary drivers (env, CPU/affinity, pool, PCT quirks, fgetl repro + bisection) |
| new | `test/aoba_dry_1_masterbuild.sh`, `aoba_dry_2_batch.sh`, `aoba_dry_3_compile.sh` | Phase 3 LX dry-run jobs: master build (500k), 20×69 batch @63 workers, dry compile |
| new | `test/bench_phase2.m`, `test/aoba_bench_p2.sh` | Phase 2 LX benchmark: 300-point (30 samples × 10 strains) `t_run` distribution via `mse_batch` + 3 s ps per-worker RSS sampler |
| new | `test/parfor_sched_probe.m`, `test/aoba_sched_probe.sh` | Phase 2 side probe: parfor wave-quantization A/B (small waves vs single parfor) on 63 workers |
| edit | `usefulCommands.md` | New "AOBA-S" section: ssh to `sfront`, `qsub`/`reqstat`/`qdel`/`project`/`uquota`, `/short` layout, `nkf`, cost math, log inspection |
| edit | `readme.md` | AOBA-S deployment note (queue, wrapper entry points, pointer to this plan) |
| edit | `.gitignore` | Ignore `data/output/local_test/`, `data/envData/env_master_v*.mat`, and any local result artifacts (the 500k-sample CSV and its env master file are user data — keep them out of git unless the user wants otherwise) |

`runMSE.m`, `getEnvVars.m` (interface only — the batch wrapper builds `envDat` directly from the sample row), all of `toolbox/core/` except the two new loaders, the GEMs, and the RAVEN bundle are **untouched**.

## Sizing & cost model

Total work `W = 34,500,000 × t_run` (seconds), where `t_run` is the median single-point runtime measured in Phase 2.

| Quantity | Formula |
|---|---|
| Total core-hours | `W / 3600` |
| Node-hours (63 usable cores/node) | `W / (63 × 3600)` |
| Wall-time, full cluster (136 nodes) | `W / (63 × 136 × 3600)` |
| Cost | node-hours × 22 JPY |
| Samples per chunk (target job wall-time `T_j`) | `T_j × 3600 × 63 / (69 × t_run)` |
| Job count | `⌈500,000 / chunk⌉` |

Scenarios (full cluster, 63 workers; `elapstim_req` = 1.25× target, capped below 24 h; scenario rows computed with the 64-core pre-canary assumption — LX has 63 usable cores, canary 0a2/0a3):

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

1. Finalize `submit_aoba.sh` config (chunk table over all 500k samples, version tag, `outRoot`, email); build the production env master on LX (~2 min, one node); `qsub` all chunks from `sfront` (a submission loop with a small sleep between submissions, as in the old `Job_loop.sh`)
2. Monitor with `reqstat` (QUE/RUN counts, estimated start times); track per-chunk completion by file count (`Solution/<chunkID>/` should reach `69 × chunk_size` files)
3. On completion: run `compile_aoba_solutions.m` as a batch job on `lx` (compiling 34.5 M files is itself a multi-hour task — parfor over the file list); inspect `missingIdx.mat`
4. Resubmit missing indices (typically a handful of chunks) as small jobs; re-compile
5. Acceptance checks (§Verification), then transfer: per-chunk raw tarballs to the local NAS via `transfer_chunks.sh` (decided 20261224; measured ~1 Gbps link → the 1 TB raw set ≈ 16 min), plus the 69 compiled `FullSolution_<strain>.mat` (rsync, resumable per file)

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

## Open items (do not block Phases 0–3)

- ~~Billing project code (`project` on `sfront`)~~ — **resolved 2026-12-23 (canary):** `un0969` is the default project → `#PBS -A` omitted. (The `/short/un0969` admin request this paired with is **moot** — user decision 20261224: the run lives on the 5 TB `/uhome/a02127`; no `/short` needed.)
- Confirmation that NQSV has no practical cap on concurrent/outstanding jobs at the ~300-job scale (Phase 4 submits 295 chunks; only single-digit job counts observed so far — submit in waves and watch `reqstat` QUE depth).
- ~~The real 500k-sample CSV (or its generating script)~~ — **resolved 2026-12-17**: `data/envData/ECCODarwin_HullSampling/hitandrun_samples_6d.csv` (generator: surrogateDarwin `src/sampling/hitandrun.py`)
- ~~Local transfer format~~ — **decided 20261224:** per-chunk tarballs of the raw `Solution/<chunkID>/` dirs to the local NAS via `transfer_chunks.sh` (measured sfront↔Mac link ~1 Gbps → the 1 TB raw set ≈ 16 min); the full raw set stays on LX. The 69 compiled `FullSolution_<strain>.mat` (data-dense; ~0.7–1 TB total — the dry run's v7.3/HDF5 ~75 MB/strain figure applied only to the 99.996%-NaN 20-sample subset) transfer after the final compile, via rsync (resumable per file).
- Decide at submission time whether the 3,351 sub-zero-°C rows (flagged by the loader) are kept or excluded

## Execution record

**2026-12-16 — Phase 1 implementation (branch `aoba-s-batch`, uncommitted):**
`mse_batch.m`, `localConfig.m`, `aobaConfig.m`, `buildEnvMaster.m`, `run_local.m`, `loadEnvSamples.m`, `parEdFromPAR.m`, `compile_aoba_solutions.m`, `submit_aoba.sh`, `test/test_mse_batch.m`; `.gitignore`/`readme.md`/`usefulCommands.md` updates. (Unrelated work in the same checkout — GECKO/surrogate: `runMSE.m`/`updateModel_TpOpt.m` Ks/Vmax changes, `Copy_of_*`, `Surrogate_BatchSetup.m`, `getPhysiologicalParams.m` — deliberately left uncommitted.)

**2026-12-17 — Dataset landed; units verified; loader extended:**
- Real 500k CSV in `data/envData/ECCODarwin_HullSampling/` (see §Input data spec).
- **Unit verification:** `runMSE` consumes nutrients in **nM** (`getTpOptParams`: `1e-6 * conc` = mol m⁻³; legacy `getCruiseData` ×1000). Production CSV is ln(µM) → loader converts `exp() × 1000`. The plan's earlier "µmol/L (= nM)" line was a unit error; corrected.
- Column order verified from the generator's `convex_hull_6d.pkl`: **NO3, NO2**, NH4, PO4, THETA, PAR (the initial note had the first two swapped).
- `loadEnvSamples.m` extended: `opts.logNutrients` ('ln'/'log10'), `opts.nutrientUnits` ('uM'/'nM'), `opts.columnMap` (headerless layout); output contract now explicitly nM. `buildEnvMaster.m` points at the production CSV with the load options above; `envMeta` records the conversion. Test suite extended (production-format unit tests + a 50-row real-data section that re-derives the nM values from the raw CSV).
- 3,351 rows (0.67%) have T < 0 → flagged, kept (see open items).

**2026-12-17 — MATLAB R2025b (local) bug found & worked around:**
`for x = <empty double array>` (e.g. `for i = find(cond)` with no match, or `for i = zeros(0,1)`) mis-executes **once** with an empty loop variable on this machine's MATLAB R2025b Update 1 (reproduced in a minimal script; `while` loops and `for k = 1:numel(x)` are immune). Caused phantom warning entries in the loader. All new code now loops with the `1:numel` form, with a comment at each spot. **Check AOBA-S R2026b in the Phase 0 canary** (a 1-line probe: count iterations of `for i = find([false false])`) — if present there, the shipped code already avoids it.

**2026-12-17 — First full test-suite runs; fixes:**
- Run 1 failed at loader unit test t1: `SampleID` came back as a row cell in one code path, column in the other. Loader now normalizes to the documented N×1 cellstr contract on both paths; test literal fixed.
- Serial-refactor bug: `processGridPoint` left the failure-message output unassigned on the success path — added the default.
- Regression field comparison: `isequal(NaN, NaN)` is false, and `runMSE` NaNs the outputs of zero-growth grid points (the dark deep AMT13 point, PAR ≈ 0.96 µmol m⁻² s⁻¹, is such a point — verified: batch and direct `runMSE` agree exactly, including the NaN pattern). Comparison now uses a NaN-aware `nanEq` helper, which still catches any field that diverges.
- `mse_batch` called `sec2str()` which was never defined — added as a local function (duration → `Hh MMm SSs`).
- **Second local-PCT instability (R2025b Update 1):** every `parfor` whose body calls `save` died with a spurious *Transparency violation* (all grid points; reproduced with a stub body — no `runMSE` involved), while trivial parfor bodies (`x = C + j`) work in script and function context. Output paths were checked and are correct. The local PCT install is unreliable beyond the for-loop quirk above, so `mse_batch` now honors its documented `nWorkers = 1` contract: **a plain `for` loop, no pool** (per-grid-point body factored into local function `processGridPoint`, shared by the serial and parallel paths). The local test suite (regression + both smoke sections) now runs fully serial; the `parfor` path is validated by the Phase 0 canary on AOBA-S (R2026b). **Trigger isolated (2026-12-17, after MATLAB startup recovered):** a `save` call anywhere in the parfor body (fixed or computed filename; char-variable capture is *not* the trigger) is the spurious violation. A PCT bug on this install, same family as the for-loop quirk. Side note: the startup failures ("MathWorks services" errors 5001/5013) were a stuck `MathWorksServiceHost` process — killing it restored MATLAB.

**Third local-R2025b-U1 bug (2026-12-17):** paren-indexed char→cell assignment `C(i) = 'text'` fails with "Conversion to cell from char is not possible" (reproduced in a 5-line script), while the equivalent brace form `C{i} = 'text'` works, and paren-indexed assignment to doubles and 1×1 cells is fine. It fired (non-deterministically — on the 26th of 69 failing grid points in one probe run) in `mse_batch`'s per-point failure logging, which is why the failure-path test aborted the whole chunk. All new code now uses brace assignment; `mse_batch`'s abort handler now also dumps its stack to stdout. So far **three** install-specific bugs, each worked around in the shipped code — the Phase 0 canary should probe all three on AOBA-S R2026b (empty-`for`, parfor-body `save`, paren char→cell assign).

**2026-12-18 — OOM kill at the §6→§7 transition diagnosed (machine, not code):**
Two quick-mode runs died with `EXIT 137` (SIGKILL) right after §6's `failures.log` line, before §7's header printed. Instrumented with a 10 s RSS sampler (summing all `MATLAB_R2025b.app` processes) plus the current log tail per sample. Findings:
- **The serial computation is clean.** Isolated probes in fresh processes stayed flat at ~1.2 GB: 15 routine `runMSE` calls (plateau probe) and `mse_batch` on the §4+§6-equivalent masters — including the dark zero-PAR points and the NaN-T rows that burn `fmincon`'s full `MaxFunctionEvaluations=3000` budget (spike probe, 2 eval-limit warnings, flat). Workspace variables are tiny (model 4.4 MB, each Solution ~25 KB); the footprint is MATLAB's internal heap/JIT, not our data.
- **The suite's RSS did not leak — it ballooned under machine-wide pressure.** Trajectory: flat ~1.2 GB through §1–§6, then a ramp to a ~15–22 GB peak with a ~6× slowdown (a ~10-min §7 ran ~62 min) and an oscillating 6–22 GB envelope. A code leak does not decay; this one did, as pages were compressed/evicted and brought back. The tell: the *memory sampler itself* stalled for 10–26 min windows — a shell loop only stalls when the OS is swapping.
- **Root cause: the 48 GB box was overcommitted.** `vm_stat` showed ~123 GB of pages in the memory compressor (25 GB resident) with only ~1.5 GB free; ~35 M swapouts over uptime. The **MATLAB + stuck-`MathWorksServiceHost` group was holding ~119 GB of evicted/compressed pages**; the user's apps were only ~4 GB. After `pkill`-ing MATLAB *and* the stuck `MathWorksServiceHost` processes, free RAM jumped to ~33 GB and the compressor dropped to ~3.8 GB.
- **Contract fix found along the way:** `compile_aoba_solutions`'s file loop was an *unconditional* `parfor`. With `nWorkers=1` (no pool) a bare `parfor` implicitly spawns one — violating the documented `nWorkers=1 ⇒ serial, no pool` contract that `mse_batch` honors — and on this R2025b build PCT also fails to classify the loop's struct variable (`A`, dynamic field names) ("Unable to classify the variable 'A'"). It now runs a plain `for` when `nWorkers=1` and a `parfor` only when `nWorkers>1`, matching `mse_batch`.
- **Operational rule:** before any local MATLAB run, `pkill -f -i MathWorksServiceHost` as well as `pkill -f -i matlab`. The stuck helper not only causes the "MathWorks services" 5001/5013 startup errors — it accumulates a large evicted-page footprint that thrashes the box. Check `vm_stat` (compressor size, free pages) before blaming the code for an OOM.
- **Canary note:** the server-side `compile_aoba_solutions` `parfor` path (`nWorkers>1`) slices a struct with dynamic field names. The local build's classifier rejects that; the Phase 0 canary should exercise the compile `parfor` on AOBA-S R2026b, and if it rejects the classification, restructure to parallelize only the `load` (cell slice by the loop index) and extract fields serially afterward.

**2026-12-18 (later) — compile `parfor` restructured (option B); OOM recurred on a clean machine — re-diagnosis in flight:**
- **PCT classifies `parfor` at function compile time** — including `if` branches that never execute on the `nWorkers=1` path. Gating the loop with `if opts.nWorkers > 1` alone was therefore insufficient: the *function* fails to compile because of the unclassifiable dynamic-field struct slice `A.(nm)(p)`. `compile_aoba_solutions` restructured per the canary note above: only the load-into-cell (`Ss{p} = load(...)`, a classifiable cell slice by loop index) is parallelized; field extraction into `A` stays serial; `clear Ss` per strain. Classification error confirmed gone.
- **OOM recurred on a verified-clean machine.** With MATLAB + `MathWorksServiceHost` killed beforehand (21.5 GB free, compressor 1.5 GB), the quick suite ran flat ~1.2 GB through §6, then ramped to **27 GB** at the §6→§7 boundary (03:25 and again 04:21 runs), decayed, oscillated 4–11 GB for ~25 min, and died `EXIT 137`. The machine-pressure explanation above is necessary but not sufficient: the spike now reproduces on a clean box.
- **Blind spot identified:** no probe has yet run `compile_aoba_solutions` **to completion** — probe7's compile died early (pre-restructure classification error) and `compilecheck2` died at the index step (below). The per-strain allocation loop is the one unexercised path, and it sits exactly at §7.
- **Phantom-16th-file anomaly — root cause found (2026-12-18): a phantom leading 0 in `fileNo`.** The enumeration grew `fileNo = zeros(1,0)` with `fileNo(end+1,1) = …`. Over `zeros(1,0)` (one empty *row*), `end` for the row dimension is 1, so the first assignment lands on row 2 and **row 1 — a 0 from the `zeros` init — survives as a phantom element**: `fileNo = [0 6 7 … 50]`, `nFound = nFiles + 1`. The 0 is not in the expected grid (so "0 missing") but crashes `posOf(sortedNo)` ("Array indices must be positive integers"). The same idiom over `cell(1,0)`/`zeros(1,0)` was also silently offsetting `filePaths` (first cell empty) and `failIdx`/`failMsgs` (phantom 0 masked by the `failIdx > 0` range filter; `failMsgs` misaligned by one). Fixed to row growth `fileNo(1,end+1)` / `filePaths{1,end+1}` / `failIdx(1,end+1)` / `failMsgs{1,end+1}`; added defense-in-depth: out-of-range/non-integer indices are excluded with a `stale` warning (a stray file from a killed run can no longer abort a production compile) and duplicate indices are collapsed to first occurrence with a `duplicate` warning.
- **Two more latent compile bugs, found by running the compile to completion for the first time** (15/15 found, 3 strains, 0.2 s, **flat 758 MB** — the per-strain allocation loop is clean): (1) `assignin('local', …)` is rejected on local R2025b ("Unknown command option") — replaced with `save(file, '-v7.3', '-struct', 'A')`, which saves each struct field as its own top-level variable (the intended contract, no locals needed); (2) the format flag was written `'v7.3'` (no dash) — `save` reads it as a variable name and fails; now `'-v7.3'` (required anyway: production per-strain arrays exceed the 2 GB v7 file limit).
- **Markers added; the process still died before the first one.** The suite now writes millisecond-timestamped `mmark` checkpoints (S6_END → S7_MASTER_BUILT → S7_SAVED → S7_CLEARED → S7_BATCH_DONE → S7_COMPILE_DONE → S8_START → S8_UNITS_OK → S8_BATCH_DONE → S8_COMPILE_DONE) to stdout + `/tmp` + a repo-local file. In the second clean run the kill landed between §6's `mse_batch` summary and S6_END — ~35 lines of trivial post-processing — with no marker fired, while the process stayed alive ~34 min total. Either the allocation is in that gap, or the ballooning process is not the main MATLAB (the RSS sampler summed every process matching the app-bundle pattern).
- **Arbiter run (per-PID RSS + vmmap + top-10 all-process + `vm_stat` ticks) results:**
  - **The allocator is the main `MATLAB_maca64` process, not a helper.** Per-PID trace: flat ~1.13 GB through §1–§6, then +2.4 GB in a 12 s window, ramping to 24.9 GB over the next ~90 s; machine free RAM tracked it 1:1 (20.5 GB → 0.1 GB) and nothing else on the box grew (next-largest process: 0.7 GB). The 48 GB box has only ~20 GB of effective headroom in steady state (user apps + system + inactive hold the rest), so the ~25 GB ramp is fatal.
  - **`vmmap` fingerprint:** the growth is **uniform ~2.8 MB "Untagged" anonymous regions** (2,486 regions at the 10.3 GB snapshot → 4,872 at 20 GB — count doubles with the bytes; ~2.9 MB average each), plus a correlated `Malloc Small` growth (67 M → 131 M allocations). Not file-backed, not code — repeated fixed-size allocations from inside the runtime.
  - **Kill-moment file-mtime clock (no stdout involved):** §6's `failures.log` (written by `mse_batch` at chunk end) is 06:19:01; §7's `env_master_smoke.mat` was **not** rewritten (§7 never started); the RSS jump window is 06:18:58→06:19:10. The allocation therefore begins at/before `mse_batch`'s return from §6 — yet the S6_END marker (35 trivial lines after that return) still never fires, and MATLAB stays alive ~28 min in a fault storm (RSS oscillating 10–12 GB, machine pinned at 0.1 GB free + ~22 GB compressor) until the kernel finally OOM-kills it.
  - **Open question the next run must answer:** which exact statement triggers the allocation (mse_batch's return path vs. the §6 post-processing vs. the first §7 step) and what the 2.8 MB regions are (workspace? JIT? solver state?).
- **Next run instrumented accordingly:** line-level micro-markers across the `mse_batch` return → §6 post-processing → §7 first steps (incl. an inline marker at `mse_batch`'s own return), a top-20 base-workspace `whos('base')` snapshot inside every marker, and a **full** `vmmap` dump at the 10 GB threshold (exact region-size distribution) alongside the summaries.
- **Micro-marker run (run 6) results — workspace exonerated, onset pinned to the `mse_batch` return:**
  - 47 markers fired (the previous two runs died before the first one). Last fired: `T_MB_RETURNED` 07:30:05.181 → `T_DIR_DONE` 07:30:05.199 (18 ms of `dir()` + a 2-iteration loop), then the kill (`EXIT 137`). Every marker after that (log read, asserts, §7 header) never fired.
  - **Workspace at the spike is trivial: 78→84 base vars, ~11 MB total** (largest: `modJ` 4.4 MB model struct, `S`/`IrrDat` 2.3 MB each). The ~27 GB is runtime-internal, not our data. (Local R2025b quirk catalogued while building the snapshot: `whos('base')`/`whos('-memSize')` return 0×1; `evalin('base','whos')` is the working form, and it returns a struct array with **lowercase** `name/size/bytes` fields — `size` is numeric, not a string.)
  - **Onset, to the second:** RSS flat ~1.09 GB through 07:30:02; first rise 1.31 GB at 07:30:06 (≤5 s after `T_DIR_DONE`); then a steady **+770 MB per 3 s tick (~250 MB/s)** with no plateau: 10.6 GB at 07:30:43, 20.7 GB at 07:31:25, peak 28.5 GB at 07:31:58; machine free RAM fell 1:1 (20.8 → 0.1 GB, pinned at 07:31:37); ServiceHosts stayed ≤225 MB. MATLAB then oscillated 27–28.5 GB until the kernel kill.
  - **vmmap delta (10.5 GB → 20.2 GB snapshot, 42 s apart):** `Untagged` 7.1 GB/2,539 regions → 14.0 GB/4,937 — a **uniform ~2.92 MB per region**; `Malloc Small` 2.4 GB/635k → 4.3 GB/1,124k objects (+489k ≈ +218 small objects of ~3.9 KB per new 2.92 MB region); `Malloc Large` +528 MB. Each big region ships with a correlated burst of small allocations — the shape of a large array plus per-row/per-column metadata (e.g. table/cell machinery), not a raw buffer.
  - Net: the trigger fires within ~5 s of §6's `mse_batch` returning, is not the 20 ms of test code in that window, and is state-dependent (fresh-MATLAB §7 replica and compile are flat).
- **repro7 harness:** single-script fresh-MATLAB replica, `MODE` = full|s6only|s4only (§3 master → §4 batch+refs → §5 re-run → §6 NaN-T batch + verbatim suite post-processing → §7 smoke+compile), built by appending the test file's local functions verbatim (zero drift). Runner: 1 s RSS/CPU ticks, vmmap at 4/10 GB, full vmmap at 4 GB, auto-kill at 12 GB. **s6only reproduced the spike** (flat §3, ramp 2.5 s after §6's `mse_batch` return, auto-killed at 12.7 GB) — proving the trigger needs only §3+§6(+§7), not §4/§5.
- **probe8 (direct `runMSE` sequence, no `mse_batch`): NO spike — the raw failure sequence is exonerated.** Fresh MATLAB, verbatim §6 grid order (good → fail → good → fail → good, T=NaN on the fails), 15 s pauses, then 4 min idle: flat ~1.06 GB, `EXIT 0`. The two NaN-bounds failures alone do not arm the ramp. Bonus: the full failure stack is now captured — the error fires **inside fmincon's first objective evaluation**, not at a pre-iteration check: `checkbounds ← linprog ← optimizeWithLinprob ← solveLP ← TpOpt ← objfunEvaluator ← fmincon (line 505) ← runMSE (line 54)` — i.e. T=NaN propagates through `getTpOptParams` into the linprog bounds of the TpOpt objective.
- **Hessian-matrix theory dead:** physOpt has only ~15–20 decision variables (15 `clb_` fractions in `BOFConstraints.csv` + pigments); TpOpt n≈4. No fmincon call can produce a 3 MB matrix.
- **Region anatomy, exact (full vmmap at the 6.1 GB point):** the growth is **1,280 regions of exactly 3,072K (3.0 MB)** + 385 of 4,096K — uniform slabs, not a distribution (3 MB = 393,216 doubles), each paired with ~218 small (~4 KB) malloc objects.
- **Revised hypothesis space:** the trigger requires the `mse_batch` context, not the failing `runMSE` calls. probe10 bisection, first result (`both` mode): the staged §6 replica plus **both** mse_batch tail elements — the two `save()`s AND the `failures.log` append — ran **flat** (peak ~1.05 GB, `EXIT 0`), so (a)+(b) are exonerated. Remaining candidates: (c) loading the NaN-T master, (d) `processGridPoint`/`pctx` machinery, (e) the temporary marker block in `mse_batch`'s tail, (f) the suite's §6 post-processing + full `mmark` (the last marker to fire in every ramp run was a full `mmark`; the next one never fired). **probe12 result: RAMP** (auto-killed 12.36 GB) in a mere **27-variable workspace** (vs 84 in s6only — workspace size irrelevant; trigger is code, not state). Last marker fired `P12_DIR`, as in every ramp run — the next `mmark` never fires. The discriminating delta vs probe10-both is precisely {full `mmark`, §6 post-processing}. **probe13 result: the §6 post-processing is the trigger; `mmark` exonerated.** `lightpost` (lightweight marker + post-processing): **RAMP** (killed 12.4 GB; last marker `P13_DIR`). `fullnopost` (full `mmark` ×6, no post-processing): **flat**, `EXIT 0`. The spinning window is the ~20 lines after `P13_DIR`: 3 asserts, `fopen(failLog,'r')` + `fgetl` loop over the **just-appended** `failures.log`, `fclose`, `strsplit(…, char(9))` loop. Unifying fact across every ramp run: an append-write to `failures.log` followed milliseconds later by an in-process `fopen('r')`+`fgetl` read-back of the same file; every flat run lacked that read-back. **Production exposure: none** — `compile_aoba_solutions` uses the same `fgetl` pattern but reads the log in a *separate* MATLAB process (separate qsub jobs); the only in-process write→read-back is the local suite's §6 (and §7/§8 locally if smoke points ever fail). - **probe14 result: CONFIRMED with a 10-line pure-I/O minimal repro (no `runMSE`, no models, no optimization).** In a fresh MATLAB: `fopen(f,'a')` + two `fprintf('N\tmsg')` lines + `fclose`, then `fopen(f,'r')` + `fgetl` → the last marker `A1_WRITTEN` fired 10 ms in; the ramp started within ~2 s and the process was auto-killed at 12.35 GB. The trigger is the **in-process `fopen('r')`/`fgetl` read-back of a file just append-closed** — the fmincon failure was only ever the thing that made the test write `failures.log`. The runaway is a single thread at ~100% CPU allocating uniform 3072K (3 MB) anonymous regions at ~250 MB/s — the shape of an infinite I/O retry loop with per-iteration buffer allocation, inside the runtime's file layer (R2025b U1, macOS 27.2.1, ARM64). - **probe15/16 results — trigger map (R2025b U1, macOS 27.2.1, ARM64):** `preexist` (marker append, then fgetl of a file MATLAB never wrote): **RAMP** — so the trigger is not same-file; the append (any file, even a marker log) poisons the process, and the *next fgetl* fires the runaway. probe16: `t2` append+immediate fgetl **RAMP** (positive control); `t6` append + 5 s pause + fgetl **RAMP** (delay does not clear it); `t7` append + fopen('r')/fclose only **flat** (no read → safe); `t3` `type()` void **flat**; `t4` `textscan` **flat**; `t5` `readtable` **flat** (non-fgetl reads are safe even in the poisoned state — verified safe alternatives exist). `t1` (fgetl of a pre-existing file as the process's *first* file op, no prior I/O) **RAMP** — unexpected; probe16's per-mode memory logs were lost to /tmp cleanup, so t1's onset timing is unverified. Suite §2→§3 (eight `fopen('w')` writes, then `loadEnvSamples` fgetl) has been **flat in every run**, which contradicts a bare "first fgetl ramps" reading — the .mat loads + 'w' writes preceding it may matter.
- **probe17 result — the trigger map is closed.** `t1` (fgetl as first file op): **RAMP** (confirmed). `t1b` (.mat load first, then fgetl of a shell-written file): **RAMP** — so .mat loads do *not* protect. The only flat fgetl cases in the whole investigation are suite §3/§4 (`loadEnvSamples` on CSVs the suite itself just `fopen('w')`-wrote). **Complete rule (R2025b U1, macOS 27.2.1, ARM64): `fgetl` ramps unless the same process fully wrote that exact file in `'w'` mode; every other fgetl — shell-written file, first-op, after a `.mat` load, after any in-process `'a'` append (same or different file) — enters the uniform-3 MB region runaway.** Non-fgetl reads are all verified safe even in the poisoned state: `type` void (t3), `textscan` (t4), `readtable` (t5), `fopen('r')`+`fclose` (t7), `fread(fid,'*char')` bulk (t8, n=85 bytes read), `readlines` (t9). This also explains why a standalone local `buildEnvMaster` on the production CSV would have ramped (production CSV never `'w'`-written by that process) — the bug was latent in more code paths than the suite.
- **Quick suite end-to-end: GREEN (first complete run ever).** `MSE_TEST_QUICK=1`, ~11.5 min, all 8 sections pass, `EXIT 0`. The former OOM boundary (§6 append → §7/§8) now passes with RSS flat at 1.1–1.36 GB (peak 1.36 GB at 11:58:20, during §8's real-data compile). §6 shows the new pre-validation message in action ("2 failure(s) appended … logged with messages"), §7 "15 files compiled, zero missing, spot-check matches" (the `readlines` compile parse works), §8 "15 found, 0 logged failure(s)" (the `readlines` CSV slicing + `loadEnvSamples` on the production-data subset work). Full-size gate (50-sample §7/§8) launched as the authoritative Phase 1 gate.
- **Gate run 1: OOM fully gone, but a real second bug surfaced at §7 compile.** §7's `mse_batch` computed 150/150 in 33 m flat; `compile_aoba_solutions` then died at `A.(nm)(p) = S.(nm)`: "Unable to perform assignment because the left and right sides have a different number of elements." Shape diagnostic over the 150 Solution files: `StrMod4_growth` is **empty (numel 0) in 39 samples** (infeasible-stage points) vs size 1 in the other 111; all other numeric fields uniform. Root cause is in `runMSE.m` (committed, pre-existing, exposed by the compile's strictness): the sol3/sol4 growth blocks guard on `sol1.stat==1` — a copy-paste error (sol1/sol2/sol5 guard on their own `solN.stat`). When sol1 is feasible but sol4 infeasible, `-sol4.f` stores `[]` instead of `NaN`. Quick mode passed because its 5 smoke samples all had feasible sol4. **Fixes:** (1) `runMSE.m` lines 168/174 now check `sol3.stat`/`sol4.stat` — infeasible stages record `NaN` per the established sentinel convention; (2) `compile_aoba_solutions` gained a per-strain shape check: any field whose `numel` varies across samples is compiled as a `cell(nSamples,1)` of per-sample values (with a `MSE:compileAoba:shapeVaries` warning naming the field); uniform fields keep the exact matrix contract — production defense-in-depth against any other shape-varying field in the 500k-sample data. **Commit note:** the `runMSE.m` stat fix sits in the same file as the uncommitted GECKO Ks/Vmax changes, so `runMSE.m` (and `updateModel_TpOpt.m`) stay uncommitted with the GECKO work; the fix is validated by the gate run and ships with the GECKO commit.
- **Gate run 2: GREEN — Phase 1 local acceptance met.** All 8 sections pass, `EXIT 0`, ~65 min serial, peak RSS 1.43 GB, zero MATLAB errors/warnings. §7: "150 files compiled, zero missing, spot-check matches" (no `shapeVaries` warning — the runMSE fix made `StrMod4_growth` uniform, so the cell fallback was not exercised; it stays as production insurance). §8: "150 found, 0 logged failure(s), 14 non-NaN growth of 50" — the production-CSV path (readlines slicing, `loadEnvSamples` ln uM→nM, mse_batch, compile) is validated on real data; the 36 degenerate points produced all-NaN Solutions by design with no failures logged.
- **MathWorks report:** `test/matlab_r2025b_fgetl_repro.m` is the reduced single-file repro (control phase + repro phase, with shell guard one-liner and full symptom/build details in its header). Report body = header of that file + the probe 12–17 bisection summary above. Filed under R2025b U1, macOS 27.2.1 (Sequoia+), Apple Silicon; related-but-different public threads: 2180805, 2181125, 2177503 (none match the uniform-3 MB region signature).
- **Final fix set (all applied):** (5) `loadEnvSamples` header detection: `fgetl` → `readlines` (protects §3/§4/§8 *and* any standalone buildEnvMaster run on the production CSV); (6) suite §8 CSV slicing: `fgetl` loop → `readlines` (production CSV is headerless — first line is data, `allLines(1:nReal)`); (7) `compile_aoba_solutions` failures.log parse: `fgetl` loop → `readlines` (safe in the local gate *and* production; keeps the same `idx\tmsg` parsing contract). No `fgetl` or `fopen('r')` remains anywhere in first-party code (verified by grep; RAVEN external code untouched — it always runs standalone and the MathWorks report covers it).
- **Fixes applied (probe16-independent):** (1) suite §6 now verifies the logged failures from `mse_batch`'s **return value** — no in-process log read-back at all (the `isfile` assert on the write contract is kept); (2) `mse_batch` now returns the `failMsg` lines (`[failures] = mse_batch(cfg)`, backward-compatible) and its temporary marker block is stripped; (3) all `mmark` calls + the function are stripped from the test file; (4) `processGridPoint` pre-validates envDat (`isfinite` on T/NH4/NO2/NO3/PO4/Ed before `runMSE`) with a precise `non-finite environment data` message — the NaN-T row now fails fast with a greppable message instead of a cryptic fmincon bound-check error (a production improvement regardless of the I/O bug).
- **Web sweep (2026-12-18):** no public report matches this signature (explosive uniform ~3 MB anonymous allocations triggered by the second caught fmincon NaN-bounds failure, R2025b U1, macOS 27.2.1 ARM64). Related-but-different R2025b macOS threads exist (2180805 unresponsive after long iterations; 2181125 crash on script create; 2177503 macOS 15.5 parallel crash) — consistent with R2025b macOS fragility, no documented root cause. The fmincon doc confirms finite-difference/NaN behavior only. probe8/10 double as the minimal repro for a MathWorks report. Also noted: a MathWorks **companion agent** (`MATLABConnector/.../companion@prod@production`) is active on this box — an I/O check (lsof/`sample` during the ramp) is queued to test whether the runaway loop is telemetry-related.

**2026-12-21 — Local upgraded to R2026b U3 (side-by-side); PCT + fgetl battery; adoption gate GREEN; R2026b adopted:**
- **Install state:** R2026b Update 3 (`26.2.0.3476561`) installed to `/Applications/MATLAB_R2026b.app` alongside the untouched R2025b (binary unmodified since 2025-09-25 — a free A/B control). OS unchanged: macOS 27.2.1 (2026-11-06), same as during the ramp bisection. `.zshrc` `matlab` now resolves to 2026b.
- **License scare (false alarm):** `license('test','Parallel_Computing_Toolbox')` returned 0 on **both** builds — the wrong feature name for this account: PCT here is `Distrib_Computing_Toolbox` (= 1 on both builds; user-confirmed via `license('checkout',…)` = 1). `license('summary')`/`license('status')` → "Unknown command option" on both builds (unexplained quirk of this environment's license function — the same string `assignin` produces below).
- **fgetl: NOT fixed on R2026b — and not version-specific.** The 10-line repro (`test/matlab_r2025b_fgetl_repro.m`) now fails on **both** builds in a new form: instead of the uniform-3 MB-region allocation ramp, one thread pegs ~100% CPU with RSS flat at ~720–750 MB, zero stdout (block-buffered), and the process never terminates (time-based watchdog kill). Mid-spin forensics (`ps -M`, 5 s `sample`, `vmmap`, `lsof`, both builds): the interpreter thread sits in `MathWorks::FileIO::fileStream::GetNElements` (libmwbuiltinsutil.dylib) in a byte-wise `getc`/`flockfile`/`funlockfile`/`ferror` loop, with an open read fd on the 85-byte repro file — i.e. the phase-2 append-written file (phase-1's is closed+deleted): **same trigger, same code location, different resource signature**. With the 2025b build and OS unchanged since the ramp bisection, the manifestation change is machine-state driven; prime suspect is the MathWorks companion update to v2026.13.0.2 (installed with 2026b) — the spin runs right next to the per-PID `mwEndpointRegistry` IPC layer. Consequences: `readlines` discipline stands (no first-party `fgetl`); memory-based auto-kill guards **cannot catch the spin form** (probe runners now carry a time-based watchdog); the MathWorks report is now reproducible on two builds.
- **PCT battery on R2026b** (new persistent `test/pct_canary.m`, six MODEs — the local twin of the Phase 0 LX canary probe list):

  | Probe | R2025b U1 (documented) | R2026b U3 (measured) |
  |---|---|---|
  | Empty-`for` mis-execution | broken | **fixed** |
  | Paren-indexed char→cell assign | broken (non-deterministic) | **broken (deterministic)** |
  | `assignin('local',…)` | broken | **broken** ("Unknown command option") |
  | Direct `save()` in a parfor block | spurious transparency violation | **still broken** (same violation) |
  | 10-worker `parpool` + trivial parfor | — | **green** (`SCALE_OK workers=10`) |
  | Production A/B (`MODE=ab`: `mse_batch` serial vs 2-worker on 8 real-CSV rows × 2 strains, NaN-aware field diff, then `compile_aoba_solutions` with workers) | never run locally | **green** — 16/16 files both ways, identical fields + failure lines, compile 16/16 found, 0 missing |

  Key interpretation: the transparency violation is a **compile-time check on a literal `save` in the parfor block** — it does not fire for a `save` reached through a callee (`processGridPoint`). The committed code contains no in-block `save`, so the production parfor path is clean on 2026b.
- **Adoption gate (full Phase 1 suite, R2026b, serial per the suite's `nWorkers=1`): GREEN.** All 8 sections, `EXIT 0`, 1 h 25 m, peak RSS 1.51 GB, zero MATLAB errors/warnings. §8: "150 found, 0 logged failure(s), **15** non-NaN growth of 50" — one boundary sample flipped vs gate run 2's 14 (informational count, not asserted).
- **Adopted; `localConfig.nWorkers` restored to 10** (battery-gated, per plan). The test suite deliberately stays serial (build-independent); comments updated in `localConfig.m`, `mse_batch.m` header, `test_mse_batch.m` (×2).
- **Latent bug found + fixed in `buildEnvMaster.m` (would have broken the first real 500k master build on LX):** the script's `save(outFile, 'SampleID', …)` references bare variables the script never assigns — it fails in a clean session ("Variable SampleID not found") and would silently save stale variables in a polluted workspace. It had never been executed end-to-end (no local master file ever existed; the suite builds masters inline). Fixed with the suite's `deal(env.SampleID, …)` destructure pattern.
- **Service-layer observation (new observe-then-reap protocol):** after every kill **and** after the gate's clean exit, `MathWorksServiceHost` (client-v1 + detached service + CrashReporter/Monitor) survives — on both builds, now under the v2026.13.0.2 companion. Pre-run verify + post-run reap remains load-bearing on this box.
- **Phase 0 LX canary:** still the mandatory production arbiter (local green ≠ Linux green); when it runs, execute the same `test/pct_canary.m` probe list (`MODE=ab` is the production-shaped check) plus the fgetl repro (Linux state may differ — the trigger map was established on macOS).

**2026-12-23 — Phase 0 canary executed on AOBA-S LX (NQSV); decision gate GREEN → Phase 3:**
- **Access facts:** user `a02127`, project `un0969` (国際研究拠点形成促進事業費補助金; also the default project → `#PBS -A` omitted), queues `sxs sxsf sxsvh inter lx`; `/uhome/a02127` 2 GB / 5 TB; GitHub SSH egress works (key in `ssh-agent`; the per-use passphrase prompt otherwise stops every git op); sfront load-balances sfront1/sfront2 and **reaps idle ssh sessions** (~1–2 h) — reconnect is a 30 s passphrase.
- **`/short/un0969` is NOT provisioned** (root-owned `/mnt/lustre/short`, 3.2 PB free, 38 other project dirs; no self-service path in the guides) → **admin request needed before Phase 4**; canary + dry run run on `/uhome`.
- **Canary jobs (committed drivers `test/aoba_canary_0a{,_2,_3}*.sh`, `0b`, `0c{,_2}*.sh`):**
  - **0a env (485805): GREEN, one correction.** In-job `module load matlab/R2026b` ✓; **LX build is R2026b U1** (`26.2.0.3433840`) vs local U3; license: `Distrib_Computing_Toolbox=1`, `Optimization_Toolbox=1` (same feature names as local — `Parallel_Computing_Toolbox` also returns 0, same lying name); `OMP_NUM_THREADS=1` ✓. `parpool('local',64)` **rejected: local profile capped at 63**.
  - **0a2/0a3 CPU (485814/485828): RESOLVED → `nWorkers=63`.** Job affinity mask = cores 1–63 (**core 0 reserved by the cluster**; `taskset` `fffffffffffffffe`, cpuset `1-63`), `cfs_quota=-1` (unlimited), `feature('numCores')=63`; `PARFOR63_OK` — 63 × `pause(0.25)` in one parfor, **wall 0.49 s** (real 63-way parallelism; pool up+run+down < 60 s). The job's `nproc`=1 (vs `nproc --all`=64) is a quirk of the system's old nproc, harmless. **`aobaConfig.m`/`submit_aoba.sh` updated: 64 → 63.**
  - **0b PCT quirks (485806): GREEN / as expected.** Quirk profile on LX U1 **identical to local U3**: `emptyfor` fixed (`EMPTYFOR_OK`); `parenassign` broken (char→cell conversion); `assignin` broken (unknown command option); `saveparfor` still spurious transparency violation in the parfor body. Nothing shipped depends on the broken quirks (production `save` is in a callee).
  - **0c fgetl (485807): FAIL — bug present on Linux.** Time guard fired at 424 s; RSS flat ~1.21 GB from t=5 s (no ramp form); zero stdout; no phase-2 temp file → hang before phase 2. **0c2 bisection (485829) localized it: the "safe" `w`-written control also spins** — `fgetl` returns line 1 correctly, then never returns `''` at EOF (3.25 M loop iterations in 135 s). Guard forensics: interpreter thread `MCR 0 interpret` **98.2 % CPU (state R)**, all 119 other threads sleeping, RSS flat 1.18 GB, SIGTERM ignored → KILL (rc 137). **Same spin signature as local U3, but broader trigger: local macOS U3 spun only on the append-written trigger; Linux U1 spins even on the `w`-written control.** (The first bisection attempt used `fflush('stdout')` — not a MATLAB idiom — and the pool probe's `wait(pool)`/`cl.save` were script bugs, not cluster issues; both fixed and rerun.)
  - **fgetl safety audit: production path is clean.** Zero first-party `fgetl` calls (only the documented `readlines` discipline + the intentional guarded repro); the only `fgetl` users are the external RAVEN-3.0.0b3 library, which is not in the AOBA-S path. The bug is **non-blocking for the 500k run**; the MathWorks report is now two builds × two platforms.
- **Decision gate: GREEN.** Proceed to Phase 3 dry run at **63 workers**: scp the 500k CSV to `/uhome`, on-sfront `buildEnvMaster` end-to-end (first real run of the fixed script), 20-sample × 69-strain job, `qdel` kill-test (idempotent-skip resume), dry `compile_aoba_solutions`.

**2026-12-24 — Phase 3 dry run on AOBA-S LX: all three stages GREEN (after three contract bugs):**

- **Dry 1 — master build (485884 → 485898): PASS.** First attempt failed in 30 s: R2026b rejects scripts-as-functions with args ("スクリプト buildEnvMaster を関数として実行することはサポートされていません") → `buildEnvMaster` converted script→function (commit `37c03ef`), 20-row-slice local smoke green. Resubmit: 500000 rows kept / 0 excluded / 3351 flagged; Ed 500000×144 built in 1.8 s; `env_master.mat` = 570,025,443 B at `/uhome/a02127/mse_dry/`; rc=0, ~2 min.
- **Dry 2 — 20×69 batch (485900): PASS after an outRoot bug.** First run computed **1380/1380 in 44 min** (≈ **2 min/point** at 63 workers, 88 GB — the Phase 4 cost input) but wrote to `<repo>/uhome/a02127/mse_dry/`: `fullfile(rootPath, '/abs/path')` concatenates on Unix, so an absolute `outRoot` (my dry override **and aobaConfig's production `/short` root**) nested inside the checkout. Fixed `mse_batch` (absolute `outRoot` used as-is; relative still resolves against the checkout root; commit `839fcd3`), local absolute-outRoot smoke green.
- **Kill-test (486530 → 486534): PASS — the plan's core resume guarantee, verified on production hardware.** `qdel` at 570/1380 files; count stable post-kill (570 → 570 over 60 s); resubmitted run **skipped exactly 570, computed 810** (27 min), `DRY2_DONE loggedFailures=0`, rc=0. NQSV's auto-rerun-on-maintenance is therefore safe (skip-existing covers it).
- **Dry 3 — compile (486655 → 486665): PASS after two contract bugs.**
  - 486655 died at strain 48/69 on "left and right sides have a different number of elements": `StrMod5_growth` is scalar for strains 1–47 but a **2-vector for MIT1303 (strain 48) and MIT1320 (strain 49)** — `OGTDat.csv` carries **two OGT rows each** for those strains (lines 51/66: 17.31 vs 17.01 °C; lines 55/68: 17.19 vs 17.09 °C), so `TemperatureCorr`'s `find(strcmp(…))` returns two rows → `TCorr` 2-vector → `StrMod5_growth = -sol5.f.*TCorr` 2-wide. The within-strain `varies` check passed (uniform inside each strain), so the **global-reference** scalar prealloc (first file = strain 1) hit the 2-vector value. Fix: per-strain shape classification from that strain's first present sample; the global reference now only seeds `fieldList`, type checking, and the size estimate (commit `00e9654`). Local smoke over the real dry Solution files (scalar strain SS120 + both 2-vector strains + one missing sample): shapes, NaN scatter, missing set, and on-disk contract all green.
  - **The duplicate OGT rows are a data question, not fixed here** — which OGT row is right for MIT1303/MIT1320 is a scientific judgment (flagged to the user). Note the pre-existing inconsistency this exposes: `runMSE` uses `TCorr(1)` for fluxes/growth but full `TCorr` for `StrMod5_growth`, so until the data is settled these two strains' outputs are internally inconsistent.
  - Second bug, found by file-size inspection of the failed run's 47 completed strains: streaming mode saved `A` (nPresent rows, present-order, **no sampleIdx mapping**) instead of `Final` (nSamples rows scattered into sampleIdx order, NaN-padded) — dry-run files were 25 KB instead of the documented ~11 GB nSamples-row contract. Identical on a complete run, silently row-misaligned on any partial run. Now saves `Final` in both modes (same commit `00e9654`).
  - 486665: **69/69 strains in 17 min**, `DRY3_DONE found=1380 expected=34500000 missing=34498620 fails=0 strainFiles=69`, rc=0. (`expected` is the full 69×500k grid — the dry run is a 20-sample subset by design; the missing set is saved to `missingIdx.mat`.)
  - **On-disk verification (two strain files pulled locally):** MIT1303 `StrMod5_growth` = 500000×2 with rows 1–20 matching the raw per-sample Solution values exactly (incl. a genuine negative correction, row 14 = [8.74e-11, −5.97e-09]) and rows 21+ NaN; SS120 (strain 1) = 500000×1. Files are v7.3/HDF5-compressed: ~75 MB each (~11 GB uncompressed for the 99.996 %-NaN 500k-row arrays); 69 strain files + `missingIdx.mat` total **5.5 GB** on `/uhome`.
- **Ops notes:** MATLAB **cannot run directly on the LX login node** (aborts even `disp(version)`, rc 134 — all verification happens in jobs or on pulled files); NQSV `.o` logs flush on job exit (empty mid-run) — monitor by file counts on disk; `qdel` stops the job cleanly (in-flight workers finish their point, count freezes).
- **Phase 3 status: dry run complete** — the full pipeline is validated on LX: master build → 63-worker batch → kill/resume → compile, with the skip-existing idempotency guarantee demonstrated. (Phase 4 blockers as of this entry: `/short/un0969` provisioning, GitHub key registration for fresh-login git, Phase 2 benchmark — the first two were resolved/moot and the third completed the same day; see the later 20261224 entries below.)

**2026-12-24 (later) — OGT resolution + Phase 2 benchmark on LX: production sizing fixed:**

- **OGT duplicate rows — resolved (user decision 20261224):** the first `OGTDat.csv` entry is the authoritative OGT for MIT1303/MIT1320. Implemented as `TCorr(1)` in `runMSE`'s `StrMod5_growth` (same idiom as fluxes/growth; commit `1132d57`) — the data rows are kept; `TCorr(1)` canonically selects the first. Verified on LX: the 40 strain-48/49 Solution files deleted, dry batch re-run (486690, rc=0), re-compiled (486700, 69/69, rc=0); the recomputed `FullSolution_MIT1303.mat` `StrMod5_growth` is now 500000×1 with row 1 = 1.3251e-08 (the first OGT row's value).
- **Phase 2 benchmark (486691, LX, 63 workers)** — per the plan's spec (≥300 real points, per-worker peak RSS from the OS): 30 samples spread across the full 500k CSV × 10 strains spread across the 69 (incl. MIT1303/MIT1320), production call path via `mse_batch` (per-point `Solution.runtime`), RSS from a 3 s in-job ps sampler:
  - **`t_run`: median 22.8 s, mean 22.8 s, p95 46.1 s, p99 64.6 s, min 2.0 s, max 103.3 s; 300/300 OK, 0 failures.**
  - **Per-worker peak RSS: median 1.09 GB, mean 1.23 GB, max 1.48 GB — 0/63 workers above 3.5 GB** (main process peak 1.61 GB). The 63-worker config has >2× memory headroom.
- **Wave-quantization finding (why the dry-run amortized 120 s/point was ~5× the measured median):** `mse_batch`'s `progressEvery` batching runs each parfor as a separate wave; with `progressEvery=25` on 63 workers only 25 cores are busy per wave while the other 38 wait for the wave's slowest point (the bench's 693 s wall vs ~109 s ideal confirms it). A/B probe on LX (486727, `test/parfor_sched_probe.m`): 12 parfor×25 vs one parfor×300 of `pause(10)` → **2.53× vs 1.05× ideal** wall. Fix: `aobaConfig.progressEvery = 630` (10 full 63-worker waves; must be ≥ the worker count).
- **Sizing fixed (t_run = 22.8 s, 63 usable cores/node, 22 JPY/node-hour):** total work = 34.5M × 22.8 s = 786.6 M core-s = **218,500 core-hours = 3,468 node-hours ≈ 76,300 JPY** (the table's 120 s scenario overestimated ~5× — that number carried the wave-quantization artifact); full cluster (136 nodes) wall ≈ **25.6 h**. **Chosen: 12 h target → `nSamplesPerChunk=1700`** (chunk wall ≈ 11.8 h), **`elapstim_req=15:00:00`** (1.25×), **295 jobs** (last chunk 200 samples ≈ 1.4 h). The 8 h alternative (chunk ~1100, wall ≈ 9 h, ~455 jobs, 10 h elapstim) was not chosen: fewer jobs to manage, and 15 h stays under any queue-bucket cap. Config updated: `aobaConfig.m` (1700 / progressEvery 630) + `submit_aoba.sh` (1700 / 15:00:00).
- **Ops notes:** a plain `kill` did **not** stop the RSS-sampler subshell on LX (bench job 486691 hung ~10 min after matlab exited; qdel finalized it — data unharmed: sampler log on disk, `.o` flushed at job end). The committed script now also exits the sampler via a stop file.
- **Phase 2 status: complete.** Production sizing fixed (1700 samples/chunk, 15 h elapstim, 295 jobs, ≈76k JPY). Phase 4 blockers at the time: `/short/un0969` provisioning, a fresh production env master, user cost confirmation — all since cleared (cost confirmed by the user 20261224; `/short` replaced by `/uhome`, decision 20261224; env master is a 2-min build at submission). See the next entry.

**2026-12-24 (later still) — Storage decision: the run lives on `/uhome`; transfer plan fixed; Phase 4 prep complete:**

- **User decision (20261224):** the production run lives on the **5 TB `/uhome/a02127`** (root `/uhome/a02127/mse_prod_<runTag>/`), not `/short/<ProjectCode>/`. Rationale: `/short` and `/uhome` are the same Lustre filesystem (no performance difference); the run needs ~2 TB (raw Solution ~1 TB + compiled FullSolution ~0.7–1 TB) vs the 5 TB quota → ~3 TB headroom; and it makes the `/short/un0969` admin request **unnecessary** — Phase 4 unblocked. The full result set **stays on LX** (no delete-after-transfer); the dry-run tree `/uhome/a02127/mse_dry/` is kept intact as reference.
- **Transfer plan (user intent: batch-scp the Solutions to a local NAS and process on their own time):** the enemy is the file count — 34.5M individual ~30 KB `.mat` files; per-file scp would take days, not the ~1 TB of bytes. So: **per-chunk tarballs** — for each completed chunk, `tar -cf` its `Solution/<chunkID>/` dir on LX (117,300 files → one ~3.4 GB sequential stream), scp the tarball to the Mac, delete the tarball on LX (raw files stay). New helper `transfer_chunks.sh` (Mac-side driver; idempotent — skips chunks already local, reuses existing LX tarballs, resumes after a failed scp, warns when a chunk's file count is short). The 69 compiled per-strain `FullSolution_<strain>.mat` transfer at the end via rsync (resumable per file).
- **Link speed measured (20261224):** 570 MB (the dry env master) sfront → Mac in **5 s ≈ 114 MB/s ≈ ~1 Gbps sustained** (university LAN; AOBA building ~500 m away). The full 1 TB raw set ≈ **16 min**; a 3.4 GB chunk tarball ≈ 50 s. The pulled dry env master landed at `data/envData/env_master_v20261223_dry.mat` (gitignored).
- **Config/doc updates:** `aobaConfig.m` outRoot `/short/<Proj>/mse/<tag>` → `/uhome/a02127/mse_prod<tag>` (also fixed a stale comment: the last chunk is 200 samples, not 700); `submit_aoba.sh`, `mse_batch.m` header comments, `usefulCommands.md` (storage layout, 63-core cost line, transfer section), `readme.md`, this plan's storage lines.
- **Phase 4 status: ready to submit.** Remaining steps at the go: (1) set `runTag` (production date) in `aobaConfig.m`, `submit_aoba.sh`, `transfer_chunks.sh`; (2) build the production env master on LX (~2 min, one node); (3) `qsub` the 295 chunks (in waves; watch `reqstat` QUE depth — the NQSV outstanding-job cap at ~300-job scale is still unverified). Cost estimate (≈76k JPY) confirmed by the user. Soft open item only: GitHub key registration for fresh sfront logins (not needed for submission from an existing session).

**Phase 1 status:** local test suite (`test/test_mse_batch.m`: spectrum unit tests, loader unit tests incl. ln/uM→nM, serial regression vs direct `runMSE`, idempotency, failure path, AMT13 smoke, real-data-50 smoke — all sections serial) — **quick mode fully green end-to-end** (all 8 sections pass, `EXIT 0`, first 11.5 min, RSS flat at 1.1–1.36 GB through the former §6→§7 OOM boundary — the fgetl fix is verified); **full-size gate GREEN** (run 2 on R2025b, ~65 min serial: all 8 sections pass, `EXIT 0`, peak RSS 1.43 GB, zero MATLAB errors/warnings; §8 real-data: "150 found, 0 logged failure(s), 14 non-NaN growth of 50" — degenerate points yield all-NaN Solutions by design). **R2026b U3 adopted as the local build (2026-12-21):** full-size gate GREEN on 2026b (1 h 25 m, peak RSS 1.51 GB, §8 "150 found, 0 logged failure(s), 15 non-NaN growth of 50"); PCT production parfor path validated (`test/pct_canary.m` MODE=ab green); `localConfig.nWorkers = 10` restored. Phase 0 LX canary **GREEN (2026-12-23)**; Phase 3 dry run **complete and GREEN (2026-12-24)** — see entries below. For short debug loops, `MSE_TEST_QUICK=1` shrinks sections 7–8 to 5 samples each (~15 min instead of ~90).
