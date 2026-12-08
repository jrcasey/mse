# Plan: MSE Upgrade — Summary (Mosek → `linprog` + RAVEN 2.0 → 3.0.0b3)

This is the **summary / roadmap** document. The two workstreams are specified in detail in:

- `replaceMosek_plan.md` — replace Mosek with MATLAB's native `linprog` (Option A)
- `upgradeRAVEN_plan.md` — upgrade the bundled RAVEN from 2.0.0-alpha (plan target v2.11.4; **executed against RAVEN 3.0.0b3** per user decision — see its execution record)

This file covers ordering, the path/wrapper consistency problem, consolidated risks, and the definition of done.

## Target end state

- No Mosek anywhere in active code, paths, license files, or docs
- All LP solving goes through `toolbox/core/optimizeWithLinprob.m` (native `linprog`; MATLAB R2019a + Optimization Toolbox on both the Mac and the cluster)
- Bundled RAVEN is vanilla **3.0.0b3** (executed deviation from the planned v2.11.4) + the legacy `old_JRC/` folder; **no RAVEN files are forked** — all MSE-specific code lives in `toolbox/core/`
- Pipeline outputs equivalent to today within solver tolerance (verified: bit-identical A/B); MILP paths (`minFlux=3`, `runINIT`, `fillGaps`) degrade gracefully (warning + `stat=-2`) — with RAVEN 3, `minFlux=3` can additionally succeed via glpk-MILP (both outcomes accepted)
- `Solution.Shadow` remains all zeros (accepted consequence)

## Version control
- We will develop these updates on a new branch `upgradeMSE`

## Status (updated 2026-12-08)

- **Workstream 1 (replaceMosek): done** — merged to `main` from branch `replceMosek` (commits `b5f7a35`, `09aafc5`). `test/linprobdiag.m` passes 8/8 locally (MATLAB R2025b); a full `runMSE` test run is clean (no sum-flux warnings). **Outstanding:** the R2019a cluster run of `test/linprobdiag.m` (empirical check of the exit-flag mapping). The plan document is archived in `docs/developmentPlans/completedPlans/replaceMosek_plan.md`, including its execution record and the implementation deviations (notably: minFlux=1 objective-fix slack widened 1e-6 → 1e-4 + loop-removal skipped when |f| < 1e-3).
- **Workstream 2 (path/wrapper consistency): done on `upgradeMSE`** (2026-12-08) — self-locating `rootPath` in `toolbox/wrappers/mse.m`, `BatchSetup.m`, `AMT_Wrapper.m`, `toolbox/analysis/compile_AMT_subjobs_onServer.m` (3× `fileparts(mfilename('fullpath'))` with `pwd` fallback + `toolbox/` existence guard; the plan's suggested 2× `fileparts` was one level short for `toolbox/wrappers/`); `job2.sh` now cd's into its own checkout; loud `MSE:pathShadowing` startup guard in `mse.m` + `AMT_Wrapper.m`. This supersedes open decision 1 (canonical server location no longer matters) and decides open decision 2 (adopt the runtime fix).
- **Workstream 3 (upgradeRAVEN): executed with deviation** (2026-12-08) — target **RAVEN 3.0.0b3** instead of v2.11.4 (explicit user decision; see `upgradeRAVEN_plan.md` execution record). Mac (R2025b) verified: `checkRaven(false,false)` clean, all `which` resolution checks pass, `test/linprobdiag.m` 8/8, `runMSE` A/B pre-swap vs post-swap worktrees **bit-identical** at (GP2, A13_13, z=10). **Outstanding:** the full R2019a cluster checklist (sync, `checkRaven`, `which` checks, `linprobdiag`, SLURM smoke test).
- **Workstream 4 (docs): done** (2026-12-08) — `readme.md` RAVEN line → 3.0.0b3; both plan docs updated. The `readme.md` Mosek→Optimization-Toolbox line, the `.gitignore` `mosek.lic` drop, and the `AMT_Wrapper.m` mosek `addpath` removal had already landed with workstream 1.

## Workstreams and ordering (strict)

```
1. replaceMosek_plan.md          ← DONE (2026-12-08; R2019a cluster verification of
                                    test/linprobdiag.m still outstanding)
2. path/wrapper consistency      ← DONE on upgradeMSE (2026-12-08)
3. upgradeRAVEN_plan.md          ← DONE on Mac with deviation (2026-12-08): target
                                     3.0.0b3 instead of 2.11.4; cluster R2019a
                                     verification outstanding
4. docs & cleanup                ← DONE (2026-12-08)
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
| `arguments` blocks needing R2019b+ (three files in RAVEN 2.11.4) | upgradeRAVEN | moot for the executed target: RAVEN 3.0.0b3 contains **zero** `arguments` blocks — better 2019a compatibility than planned (still to be verified on the cluster) |
| Duplicate RAVEN versions on path → fatal during `checkInstallation` | upgradeRAVEN | purge standalone copies before running it |

## Definition of done

- `test/linprobdiag.m`: all 8 tests pass on the Mac **and** the R2019a cluster — *Mac half done 2026-12-08 (R2025b, 8/8); cluster run outstanding*
- `checkRaven(false,false)` (RAVEN 3's renamed `checkInstallation`) clean on both machines (glpk Pass; solver pref `glpk`; no fatal function-uniqueness error) — *Mac done 2026-12-08 (R2025b); cluster outstanding*
- All `which` resolution checks pass (see upgrade plan step 7, with `src/` paths for RAVEN 3) — *Mac done 2026-12-08; cluster outstanding*
- One local `runMSE` matches a pre-upgrade baseline for the same (strain, station, depth) within solver tolerance, with positive growth rates — *done 2026-12-08 with a stronger result: pre-swap vs post-swap worktrees (both linprog) produced **bit-identical** output at (GP2, A13_13, z=10). The originally intended baseline point (SS120, A13_03, z=10; `Solution_1.mat`) was invalidated: envDat there has P=0/T=0 in every tracked data version, so positive growth is impossible from the data itself*
- One small SLURM array slice (≈5 jobs) via `job2.sh` completes on the cluster
- `grep -r "mosekopt\|~/mosek\|mosek.lic" toolbox test job*.sh Job_loop.sh` → no hits in active code — *done 2026-12-08 (verified on `main`; only remaining hits are in the intentionally-untouched `old_JRC/` legacy folder; `RAVEN-2.0.0-alpha/` is now deleted)*
- `readme.md` updated (RAVEN 3.0.0b3, Optimization Toolbox instead of Mosek 9); git tagged before and after the folder swap — *Optimization-Toolbox part of the readme done with workstream 1; RAVEN line updated 2026-12-08; pre-swap tag `pre-raven-upgrade` in place, post-swap tag with the commits*

## Open decisions

1. Canonical server checkout location: keep `~/mse_AMT` (used by most files) or move to `/home/jrcasey/mse` (used by `job2.sh`)? — **superseded 2026-12-08**: the self-locating `rootPath`/`cd` fix (workstream 2) makes any checkout location work; no canonical location needed.
2. Adopt the runtime `rootPath` fix before the upgrade (recommended) or accept manual per-machine edits? — **decided 2026-12-08: adopted** (implemented with a `pwd` fallback for stdin launches + `toolbox/` existence guard; note the plan's suggested 2× `fileparts` was one level short — wrappers are two folders below root, so it is 3×).
3. Keep or drop the cosmetic `plot_shadow_RAV.m` title change (`RAVEN(MOSEK)` → `RAVEN(linprog)`)? — **N/A**: `plotting/` (incl. `plot_shadow_RAV.m`) no longer exists in RAVEN 3.
