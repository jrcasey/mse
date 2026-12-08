# Plan: Upgrade bundled RAVEN from 2.0.0-alpha to v2.11.4

> **Status (2026-12-08): executed with a user-approved deviation.** The swap
> was carried out against **RAVEN 3.0.0b3** instead of v2.11.4, on explicit
> user request. The plan body below is the original record; all deviations,
> verification results, and the outstanding cluster work are in the
> **execution record** at the end of this file.

**Locked decisions (original, pre-execution):**

- Target: **RAVEN v2.11.4** (latest stable 2.x, released 07 Oct 2025)
- Stay on the 2.x line: **do not move to RAVEN 3** (pre-release 3.0.0b3, separate org `CompMetEng`, API still changing; no benefit for a MATLAB R2019a pipeline; 2.x is still actively maintained with monthly bugfix releases)
- **Prerequisite: `replaceMosek_plan.md` completed and verified** (Mosek removed, `linprog` adapter in `toolbox/core/`). Do not start this plan before that.
- No forking of RAVEN files: the bundled folder stays vanilla upstream + `old_JRC/`; all MSE-specific code lives in `toolbox/core/`
- Keep the `old_JRC/` legacy folder (re-added inside the new RAVEN directory)

## Background / current state

Bundled RAVEN lives at `toolbox/external/RAVEN-2.0.0-alpha/` (tracked in git, 1293 files) and gets onto the MATLAB path via `addpath(genpath(rootPath))` in the wrappers (`mse.m`, `BatchSetup.m`, `AMT_Wrapper.m`). RAVEN 2.0 is the 2018 paper version (Wang et al., *PLoS Comput Biol* 14(10):e1006541).

Version landscape (from GitHub releases, SysBioChalmers/RAVEN, checked Dec 2026):

- **v2.11.4** (Oct 2025) — latest 2.x
- v2.11.0–2.11.3 (2025) — KEGG 116.0 + retrained HMMs, RAVEN-root stored as MATLAB pref during `checkInstallation` (HPC-friendly), `runRAVENtests` unit-test runner, RAVEN-3 model-file reading
- v2.10.4 (Sep 2024) — removed last traces of `getMILPParams`
- v2.9.1 (May 2023) — `solveLP` objective-sign fix actually applied (announced 2.7.12)
- v2.8.7 (Feb 2024) — `scip` replaces `soplex` as MILP solver
- v2.7.12 (Feb 2021) — `solveLP` `.f` sign fix announced
- v2.4.0 (Jun 2021) — **MOSEK compatibility removed (PR #258)**; `checkInstallation` auto-adds RAVEN to the MATLAB path
- v2.3.0 (Nov 2020) — `checkFunctionUniqueness`: multiple RAVEN versions on the path → fatal error
- Releases v2.3.1+ are archived in Zenodo → version-specific DOI available for citation

MATLAB compatibility (relevant: R2019a on Mac and on the cluster):

- Installation wiki requires MATLAB **2016b+**; development policy explicitly avoids new MATLAB APIs "to accommodate users with older MATLAB versions"; v2.8.1 specifically fixed `optimizeProb`/`readYAMLmodel` for MATLAB <2020b
- GLPK MEX binaries are platform MEX files (`glpkcc.mexa64` Linux, `.mexmaci64` macOS) — MEX ABI stable since R2017a, so they load on R2019a
- Caveat (off the MSE path): three files use `arguments` blocks, which require **R2019b** — `core/copyToComps.m`, `core/mergeModels.m`, `software/progressbar/ProgressBar2.m` (the last one only used by RAVEN's advanced functions: `randomSampling`, `getAllowedBounds`, `runDynamicFBA`, `runProductionEnvelope`, `runPhenotypePhasePlane`, `runRobustnessAnalysis`). Avoid calling those on R2019a.

## MSE's RAVEN dependencies (verified against v2.11.4 source)

MSE code (`toolbox/core`, `toolbox/analysis`, `toolbox/wrappers`, `test`) calls exactly these RAVEN functions:

| Function | v2.11.4 status | Impact on MSE |
|---|---|---|
| `solveLP` | RAVEN has its own (glpk-based); **shadowed by `toolbox/core/solveLP.m`** | None, as long as path order holds (verified via `which solveLP`). Note: RAVEN's copy reports `.f` with the *opposite* sign from the RAVEN-2.0/MSE convention (2.7.12/2.9.1 fix) — if the wrong copy ever resolves, growth rates silently flip sign |
| `checkSolution` | **Rewritten** — reads `res.stat` (1/2/0); MOSEK `rcode`/`solsta` parsing removed | Satisfied by the dual-contract synthesized `res` from `optimizeWithLinprob` (see `replaceMosek_plan.md`) |
| `getMILPParams` | **Deleted** (obsolete 2.7.10, removed by 2.10.4) | No longer called by MSE code (options inlined in the adapter) |
| `getMinNrFluxes` | Same signature; now dispatches via RAVEN `optimizeProb` | `minFlux=3` → glpk-MILP error → caught by the case-3 `try/catch` in MSE's `solveLP` (warning + `stat=-2`) ✓ |
| `convertToIrrev` | Now returns 4 outputs instead of 1; input-compatible | No impact (MSE takes the first output) |
| `getIndexes` | Rewritten, extra types supported; `'mets'` behavior unchanged | No impact |
| `parseFormulas` | Code body identical except one cosmetic line | No impact |
| Model struct (`S, c, b` incl. 2-column, `lb, ub, rev, rxns, mets`) | All supported; 2.11.4 additionally tolerates non-double `rev` | No impact |

Other breaking changes 2.0 → 2.11.4 (from release notes + source inspection):

- **MOSEK removed (2.4.0)** — already accommodated by the prerequisite migration
- **MILP solver policy**: glpk is LP-only (errors on MILP since 2.9.0); `scip` replaced `soplex` (2.8.7); MILP needs Gurobi/SCIP/COBRA — consistent with MILP being out of scope
- **`checkFunctionUniqueness` (2.3.0+)**: multiple RAVEN versions on the path → fatal error during `checkInstallation` → any leftover standalone Mosek-era RAVEN (e.g. `~/RAVEN`) must be purged from the MATLAB path
- **`checkInstallation` is heavier**: auto-adds RAVEN to the path, runs unit tests, auto-sets the solver pref (preference gurobi > glpk > scip > cobra → will end up `glpk` for us), stores the RAVEN root as a MATLAB pref (2.11.0). Run once per machine; prefs are per-user/per-machine
- KEGG 91 → 116, retrained HMMs, updated BLAST+/DIAMOND/HMMER binaries — irrelevant to the MSE pipeline (models come from PanGEM, no KEGG reconstruction), but the download is larger

## Procedure

1. **Confirm prerequisite**: `replaceMosek_plan.md` complete — **done on `main` (2026-12-08, branch `replceMosek`, commits `b5f7a35` + `09aafc5`; plan archived at `docs/developmentPlans/completedPlans/replaceMosek_plan.md`)**: no `mosekopt` calls in active code; `test/linprobdiag.m` passes 8/8 locally (R2025b). Remaining before/during the swap: the R2019a cluster run of `test/linprobdiag.m` (empirical exit-flag mapping check; see that plan's execution record).
2. **Tag the repo** at the pre-upgrade state: `git tag pre-raven-upgrade` (rollback anchor; the bundled RAVEN is git-tracked).
3. **Fetch v2.11.4**: `git clone --depth 1 -b v2.11.4 https://github.com/SysBioChalmers/RAVEN.git /tmp/RAVEN-2.11.4` (or the release ZIP).
4. **Swap the folder** (both checkouts: local Mac + cluster):
   - Move `old_JRC/` out of `RAVEN-2.0.0-alpha` first (legacy JRC folder, not upstream — keep it).
   - Delete `RAVEN-2.0.0-alpha/`; copy the clone to `toolbox/external/RAVEN-2.11.4/`; re-add `old_JRC/` inside it.
5. **Path hygiene**:
   - Remove any standalone Mosek-era RAVEN from the MATLAB path on both machines; `which solveLP` should show only the two expected copies (`toolbox/core/` + `RAVEN-2.11.4/solver/`).
   - The Mosek `addpath` was already removed by the prerequisite plan.
6. **Run `checkInstallation`** on both R2019a machines (`module load mit/matlab/2019a` on the cluster). Expect: glpk **Pass**; gurobi/scip/cobra Fail (not installed — fine, MSE does not use RAVEN's solver); solver pref → `glpk`; external binary checks (BLAST+/DIAMOND/HMMER) may need `chmod` fixes, which `checkInstallation` handles on Unix. It will also auto-add RAVEN to the path and store the RAVEN-root pref.
7. **Resolution check** (both machines):

   ```matlab
   which solveLP        % must be .../toolbox/core/solveLP.m
   which checkSolution  % .../RAVEN-2.11.4/solver/checkSolution.m
   which getIndexes     % .../RAVEN-2.11.4/core/getIndexes.m
   which parseFormulas  % .../RAVEN-2.11.4/core/parseFormulas.m
   which convertToIrrev % .../RAVEN-2.11.4/core/convertToIrrev.m
   which getMinNrFluxes % .../RAVEN-2.11.4/core/getMinNrFluxes.m
   ```

8. **Verification**:
   - `test/linprobdiag.m` (all 7 tests)
   - One local `runMSE` run; compare fluxes/growth rate for the same (strain, station, depth) against a pre-upgrade solution — should match to solver tolerance (the `solveLP` path is MSE-owned; the RAVEN functions on the path are semantically unchanged). Note: since 2026-12-08 the `minFlux=1` objective-fix slack is 1e-4 (was 1e-6 in the MOSEK era; see `docs/developmentPlans/completedPlans/replaceMosek_plan.md`), so the loop-removal face is slightly looser and loop-free fluxes can differ from a MOSEK-era baseline by more than pure solver tolerance even when growth rates match
   - `solveLP(model,3)` on one model → expected: warning + `stat=-2` (glpk-MILP error caught)
9. **Cluster smoke test**: small SLURM array slice (e.g. 5 jobs) via `job2.sh`.
10. **Docs**: `readme.md` dependency line → "RAVEN 2.11.4" (keep wiki link). Optional cosmetic: `RAVEN-2.11.4/plotting/plot_shadow_RAV.m` title `RAVEN(MOSEK)` → `RAVEN(linprog)`.
11. **Commit** the folder swap.

## Rollback

- `git checkout pre-raven-upgrade -- toolbox/external/` restores the old bundled folder (it is git-tracked).
- Clear v2.11.4 path entries: `pathtool` (or `removeRavenFromPath` from the new version) and `rmpref('RAVEN','solver')` / RAVEN-root pref if needed; re-run `checkInstallation` for the restored 2.0 folder.

## Risks / mitigations

| Risk | Mitigation |
|---|---|
| RAVEN's `solveLP` shadows `toolbox/core`'s → `.f` sign flip (silent wrong growth rates) | `which solveLP` check (step 7) + growth-rate sanity comparison (step 8) |
| `old_JRC/` legacy copies shadowing RAVEN functions | After the prerequisite, none of the colliding names (`solveLP`, `getMILPParams`, `checkTasks`, `getMetsInComp`, `getRxnsFromKEGG`, `scoreModel`) are called by MSE; `solveLP` always resolves to `toolbox/core/` (verified in step 7) |
| R2019b-only `arguments` blocks in three RAVEN files | None are on the MSE path; documented above; avoid the affected RAVEN functions until MATLAB is upgraded |
| `checkInstallation` side effects (auto path add, solver/root prefs) | Run per machine; prefs are per-user; re-run after any MATLAB reinstall |
| Larger folder (KEGG 116, binaries, HMMs) | Git-tracked; no functional impact on the MSE pipeline |

## Notes

- Citation: since v2.3.1 every RAVEN release has a Zenodo archive — cite the v2.11.4 record in new manuscripts (the 2018 Wang et al. citation remains correct for RAVEN-2.0-era results).
- RAVEN 3 (CompMetEng, pre-release 3.0.0b3, MATLAB + Python): revisit only after a stable 3.0.0 and only if the MATLAB version moves past R2019a.
- The 2.x line is actively maintained (bugfix cadence through Oct 2025) — upgrading to 2.11.4 is a safe, supported move, not a dead end.

## Execution record (2026-12-08)

Executed on branch `upgradeMSE` (tag `pre-raven-upgrade` at `b9a68b8` = rollback anchor).

**Deviations from this plan (per user decision):**

1. **Target: RAVEN 3.0.0b3 instead of v2.11.4.** The user had pre-downloaded v3.0.0b3 and explicitly chose to adopt it; RAVEN 2.0.0-alpha was removed. The "stay on the 2.x line" lock was overridden. RAVEN 3 layout: `src/` subfolders (`src/core`, `src/solver`, `src/functions`, ...) instead of flat top-level folders; `version.txt` = 3.0.0b3; ~95 MB; libSBML 5.20.2 bundled.
2. **`checkRaven` instead of `checkInstallation`.** RAVEN 3 renamed the setup script to `checkRaven.m` (a deprecated `checkInstallation` stub remains). On the Mac (R2025b), `checkRaven(false,false)` — skipping the on-demand BLAST+/DIAMOND/HMMER downloads, which MSE does not use (no KEGG reconstruction) — passed clean: glpk **Pass**, solver pref → `glpk`, function-uniqueness **Pass**, SBML/YAML/Excel I/O Pass; gurobi/scip/cobra Fail (not installed, expected).
3. **Resolution paths are under `src/`:**
   - `which checkSolution` → `RAVEN-3.0.0b3/src/solver/checkSolution.m`
   - `which getIndexes` / `parseFormulas` / `convertToIrrev` / `getMinNrFluxes` → `RAVEN-3.0.0b3/src/core/...`
   - `which solveLP` → `toolbox/core/solveLP.m` (MSE's copy wins; verified)
   A loud `MSE:pathShadowing` startup guard was added to `toolbox/wrappers/mse.m` and `toolbox/wrappers/AMT_Wrapper.m`: it errors at startup if `which('solveLP')` is not `toolbox/core/solveLP.m` (the sign-flip failure mode of step 7, made permanent).
4. **minFlux=3 is now solvable, not just guarded.** RAVEN 3's `optimizeProb` dispatches MILPs to the bundled GLPK (RAVEN 2.x glpk was LP-only, so the old "MILP guard" behavior — warning + `stat=-2` — no longer necessarily occurs). `test/linprobdiag.m` Test 8 was updated to accept either graceful degradation (warning + `stat=-2`) or a valid in-bounds solution (`stat==1`). glpk-MILP outcomes on the full GP2 model are time-limit-dependent and can differ between runs, so both outcomes pass.
5. **`old_JRC/solveLP.m` renamed to `old_JRC/solveLP_legacy_mosek.m`.** It was the only exact-name clash with `toolbox/core/solveLP.m`. `checkRaven`'s `addpath(strjoin(...))` reorders path entries and could place the old_JRC copy first, shadowing everything — including breaking `checkRaven`'s own solver test (`mosekopt` undefined). The rename removes the clash without deleting the legacy code. All other old_JRC name clashes with RAVEN (`checkTasks`, `getMetsInComp`, `getMILPParams`, `getRxnsFromKEGG`, `scoreModel`) are gone in RAVEN 3.
6. **Lesson: `checkRaven` savepath contamination (two manifestations).**
   - First (2026-12-08, verification day): the first `checkRaven` run persisted the then-contaminated MATLAB path via `savepath`; the saved default path grew to 1123 entries, including stale MSE copies from an old checkout. Purged 336 stale entries (→ 787).
   - Second (2026-12-08, found via a user report): the RAVEN-3 subfolders `checkRaven` had saved into the default path made **`which solveLP` resolve to the RAVEN-3 copy in any bare MATLAB session** (the saved path contains `RAVEN-3.0.0b3/src/solver` but not `toolbox/core`). Any session where `toolbox/core` does not precede those entries — e.g. calling `runMSE` directly after adding only `toolbox/wrappers` — then ran RAVEN's `solveLP`, which with glpk returns `stat==1` but `hsSolOut` **without the `.y` field** (RAVEN 3 only populates the hot-start output for gurobi's `vbasis`/`cbasis`) → "Dot indexing is not supported for variables of this type" at `runMSE`'s shadow step, and a silent `.f` sign flip otherwise. Fix: the `MSE:pathShadowing` guard was added to `runMSE.m` itself (covers every entry path, incl. direct `runMSE` calls documented in the readme; the `mse.m`/`AMT_Wrapper.m` guards remain for earlier failure) and the 73 RAVEN entries were purged from the Mac's saved path (860 → 787; bare-session `which solveLP` is now empty).
   - Rule: any RAVEN setup script that `savepath`s after `addpath` persists machine-local path state. After running one, verify a **bare** session (no `addpath`): `which solveLP` must be empty; RAVEN folders belong on the path only via the wrappers' `addpath(genpath(rootPath))`.

**Verification (Mac, R2025b, arm64):**

- All six RAVEN functions MSE depends on exist with compatible signatures and resolve to `RAVEN-3.0.0b3/src/...` (recon + `which` checks). RAVEN 3.0.0b3 contains **zero `arguments` blocks** (RAVEN 2.11.4 had three that required R2019b) — better, not worse, for the R2019a cluster.
- `test/linprobdiag.m`: **8/8 pass** (~17 min; glpk-MILP actually solved once: `exitFlag=1`, 10 active rxns).
- `runMSE` A/B at (GP2, A13_13, z=10), identical `linprog` backend, pre-swap worktree (RAVEN 2.0.0-alpha, tag `pre-raven-upgrade`) vs post-swap (RAVEN 3.0.0b3): **bit-identical output** — all 1484 fluxes, `Growth`, `Shadow`, `TpOpt`, `BOF_coefs`, `uptakeBounds`, `r_opt`, `S_star`, `pigAbs`, and `StrMod1_growth`…`StrMod5_growth` (maxAbsDiff = 0). Stronger than the plan's "match to solver tolerance" requirement.
- Baseline caveat: the Nov-17 `Solution_1.mat` baseline (SS120, A13_03, z=10) was found **unreproducible from the tracked data** — envDat at that grid point has P=0 and T=0 in every data version (committed `CruiseData.mat`, and `CruiseData` rebuilt from both `AMT13_Gridded.csv` and `AMT13_Gridded2.csv`), which physically forbids positive growth there. The same-grid-point A/B above is therefore the verification instead of a baseline comparison. The broader probe (GP2 + SS120 across 5 stations × 3 depths) confirmed the pipeline grows normally at every point with nonzero phosphate.

**Outstanding (cluster, R2019a — not reachable from this machine):**

1. Sync the repo to the server (`git pull` / fetch).
2. `module load mit/matlab/2019a`; run `checkRaven(false,false)` — the first real R2019a + RAVEN-3 test. Zero `arguments` blocks is a promising but unverified signal.
3. Run the `which ...` resolution checks from step 7 (with the `src/` paths above).
4. **Bare-session check** (see deviation 6): in a MATLAB session with no `addpath`, `which solveLP` must be empty. If `checkRaven` left RAVEN folders in the saved default path, purge them (`rmpath` + `savepath`, or RAVEN's `removeRavenFromPath`). Worst case with the new guard: a loud `MSE:pathShadowing` error instead of the dot-indexing crash or silent sign flip.
5. `test/linprobdiag.m` on R2019a (includes the linprog exit-flag mapping check).
6. SLURM smoke test: small array slice (≈5 jobs) via `job2.sh`.
