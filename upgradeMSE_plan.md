# Plan: MSE Upgrade — Summary (Mosek → `linprog` + RAVEN 2.0 → 2.11.4)

This is the **summary / roadmap** document. The two workstreams are specified in detail in:

- `replaceMosek_plan.md` — replace Mosek with MATLAB's native `linprog` (Option A)
- `upgradeRAVEN_plan.md` — upgrade the bundled RAVEN from 2.0.0-alpha to v2.11.4

This file covers ordering, the path/wrapper consistency problem, consolidated risks, and the definition of done.

## Target end state

- No Mosek anywhere in active code, paths, license files, or docs
- All LP solving goes through `toolbox/core/optimizeWithLinprob.m` (native `linprog`; MATLAB R2019a + Optimization Toolbox on both the Mac and the cluster)
- Bundled RAVEN is vanilla **v2.11.4** + the legacy `old_JRC/` folder; **no RAVEN files are forked** — all MSE-specific code lives in `toolbox/core/`
- Pipeline outputs equivalent to today within solver tolerance; MILP paths (`minFlux=3`, `runINIT`, `fillGaps`) degrade gracefully (warning + `stat=-2`)
- `Solution.Shadow` remains all zeros (accepted consequence)

## Version control
- We will develop these updates on a new branch `upgradeMSE`

## Status (updated 2026-12-08)

- **Workstream 1 (replaceMosek): done** — merged to `main` from branch `replceMosek` (commits `b5f7a35`, `09aafc5`). `test/linprobdiag.m` passes 8/8 locally (MATLAB R2025b); a full `runMSE` test run is clean (no sum-flux warnings). **Outstanding:** the R2019a cluster run of `test/linprobdiag.m` (empirical check of the exit-flag mapping). The plan document is archived in `docs/developmentPlans/completedPlans/replaceMosek_plan.md`, including its execution record and the implementation deviations (notably: minFlux=1 objective-fix slack widened 1e-6 → 1e-4 + loop-removal skipped when |f| < 1e-3).
- **Workstreams 2–4: pending.** Note that the `readme.md` Mosek→Optimization-Toolbox and RAVEN-version line, the `.gitignore` `mosek.lic` drop, and the `AMT_Wrapper.m` mosek `addpath` removal already landed with workstream 1.

## Workstreams and ordering (strict)

```
1. replaceMosek_plan.md          ← DONE (2026-12-08; R2019a cluster verification of
                                    test/linprobdiag.m still outstanding)
2. path/wrapper consistency      ← this plan, section below; do before verifying 1 or 3
3. upgradeRAVEN_plan.md          ← folder swap + checkInstallation + resolution checks
4. docs & cleanup                ← readme, .gitignore, optional cosmetic plot title
```

Rationale: upgrading RAVEN first breaks the pipeline immediately (upstream deleted `getMILPParams` and changed the `checkSolution` contract). The linprog migration's synthesized `res` is deliberately dual-contract (MOSEK-style fields *and* `res.stat`), so it works on either RAVEN version — which is what makes the 1 → 3 ordering safe.

## Path & wrapper consistency (hardcoded paths)

**Problem:** the wrapper scripts hardcode machine-specific paths, and the server checkout location is not consistent across files. Because the bundled RAVEN gets onto the MATLAB path only via `addpath(genpath(rootPath))`, a wrong or stale `rootPath` silently changes which RAVEN (or no RAVEN) is loaded.

Current state (verified):

| File | Hardcoded path | Issue |
|---|---|---|
| `toolbox/wrappers/mse.m:14` | `rootPath = '/Users/jrcasey/Documents/MATLAB/GitHub/MSE_Standalone'` | Mac path, but `job2.sh` runs this file **on the cluster** |
| `toolbox/wrappers/BatchSetup.m:28` | same Mac path | local-only use, but same convention |
| `job2.sh:7` | `cd /home/jrcasey/mse/` | third, different server location |
| `toolbox/wrappers/AMT_Wrapper.m:6,8` | `addpath(genpath('~/mse_AMT/')); cd ~/mse_AMT/` | second server location convention |
| `toolbox/analysis/compile_AMT_subjobs_onServer.m:2-3` | `cd ~/mse_AMT/; addpath(genpath('~/mse_AMT'))` | same as AMT_Wrapper |
| `toolbox/wrappers/AMT_Wrapper.m:7` | `addpath(genpath('~/mosek/'))` | removed by `replaceMosek_plan.md` |
| `toolbox/analysis/AMT_Analysis.m`, `Plots_Growth.m`, `Plots_Tp.m`, `Plots_GrowthPotential.m` | various `/Users/jrcasey/...` data & figure paths | local-only analysis scripts; out of scope for the upgrade, flag for later cleanup |

**Implication:** the cluster must be running a hand-edited copy of `mse.m`/`BatchSetup.m` (the repo versions hardcode the Mac path). Any git sync to the cluster overwrites those edits — so after syncing the new RAVEN folder, the server-side `rootPath` has to be re-verified, not assumed.

**Actions:**

1. Pick **one canonical server checkout location** (currently `/home/jrcasey/mse` vs `~/mse_AMT`) and align `job2.sh`, `AMT_Wrapper.m`, `compile_AMT_subjobs_onServer.m`, and the server-side `rootPath` values to it.
2. **Recommended portability fix** (do before step 1 of `replaceMosek_plan.md` verification, so both machines use the same wrapper bytes): derive `rootPath` at runtime instead of hardcoding it, e.g. in `mse.m` / `BatchSetup.m`:

   ```matlab
   rootPath = fileparts(fileparts(mfilename('fullpath')));  % wrappers live in toolbox/wrappers/
   ```

   This makes any checkout self-locating and removes a whole class of failure modes from the RAVEN swap. (Optional: keep a `if ~exist(rootPath,'dir')` error with a clear message.)
3. After the RAVEN swap (`upgradeRAVEN_plan.md` step 7), run the resolution checks on **both** machines: `which solveLP` → `toolbox/core/solveLP.m`; `which checkSolution`/`getIndexes`/`parseFormulas`/`convertToIrrev`/`getMinNrFluxes` → the `RAVEN-2.11.4` folder.
4. Purge any standalone Mosek-era RAVEN and `~/mosek` from the MATLAB path on both machines (duplicate RAVEN copies trigger a fatal `checkFunctionUniqueness` error since RAVEN 2.3.0).

## Consolidated risks (top items; details in the two plans)

| Risk | Where | Mitigation |
|---|---|---|
| RAVEN's `solveLP` shadows `toolbox/core`'s → `.f` sign flip → silently wrong growth rates | both plans | `which solveLP` checks after every path change + growth-rate sanity comparison |
| `old_JRC/` legacy copies shadowing RAVEN functions | replaceMosek | avoided by placing all new code in `toolbox/core/` (sorts before every RAVEN subdir) |
| `checkSolution` contract change (RAVEN 2.11.4 reads `res.stat`) | both | dual-contract synthesized `res`; unit test 4 in `test/linprobdiag.m` |
| Cluster wrapper drift (hardcoded `rootPath` overwritten by syncs) | this plan | canonical location + runtime `rootPath` fix above |
| R2019b-only `arguments` blocks in three RAVEN 2.11.4 files | upgradeRAVEN | none on the MSE path; avoid the affected functions (`randomSampling`, `getAllowedBounds`, `copyToComps`, `mergeModels`, `ProgressBar2` users) until MATLAB is upgraded |
| Duplicate RAVEN versions on path → fatal during `checkInstallation` | upgradeRAVEN | purge standalone copies before running it |

## Definition of done

- `test/linprobdiag.m`: all 8 tests pass on the Mac **and** the R2019a cluster — *Mac half done 2026-12-08 (R2025b, 8/8); cluster run outstanding*
- `checkInstallation` clean on both machines (glpk Pass; solver pref `glpk`; no fatal function-uniqueness error)
- All `which` resolution checks pass (see upgrade plan step 7)
- One local `runMSE` matches a pre-upgrade baseline for the same (strain, station, depth) within solver tolerance, with positive growth rates
- One small SLURM array slice (≈5 jobs) via `job2.sh` completes on the cluster
- `grep -r "mosekopt\|~/mosek\|mosek.lic" toolbox test job*.sh Job_loop.sh` → no hits in active code — *done 2026-12-08 (verified on `main`; only hits are in the intentionally-untouched `RAVEN-2.0.0-alpha/` and `old_JRC/` copies)*
- `readme.md` updated (RAVEN 2.11.4, Optimization Toolbox instead of Mosek 9); git tagged before and after the folder swap — *Optimization-Toolbox part of the readme done with workstream 1 (2026-12-08); RAVEN line pre-applied per `replaceMosek_plan.md`; tagging pending the folder swap*

## Open decisions

1. Canonical server checkout location: keep `~/mse_AMT` (used by most files) or move to `/home/jrcasey/mse` (used by `job2.sh`)?
2. Adopt the runtime `rootPath` fix before the upgrade (recommended) or accept manual per-machine edits?
3. Keep or drop the cosmetic `plot_shadow_RAV.m` title change (`RAVEN(MOSEK)` → `RAVEN(linprog)`)?
