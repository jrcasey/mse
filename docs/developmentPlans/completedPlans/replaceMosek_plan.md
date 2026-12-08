# Plan: Replace MOSEK with MATLAB `linprog` (Option A)

**Locked decisions:**

- LP only (no MILP port — `minFlux=3`, `getMinNrFluxes`, `runINIT` are out of scope)
- Remove MOSEK entirely from active code (legacy `old_JRC/*` and ` 2/3/4` backup copies untouched)
- Target: MATLAB R2019a + Optimization Toolbox (per `job2.sh`)
- Verification: unit tests only (no full-pipeline baseline diff)
- No shadow prices: `hsSolOut.y` is synthesized as zeros; `Solution.Shadow` becomes all zeros
- Approach: direct `linprog` adapter, no new dependencies
- Placement: all new/changed code lives in `toolbox/core/` — **no forking of RAVEN files** (path order: `toolbox/core/` precedes every RAVEN subdirectory, including `old_JRC/`; see `upgradeRAVEN_plan.md`)

## Execution record

**Status: complete** — implemented and merged to `main` on **2026-12-08**.

- **Branch:** `replceMosek` (fast-forward merged to `main`, branch deleted)
- **Commits:**
  - `b5f7a35` — main migration (adapter, `solveLP`, wrapper, tests, readme, gitignore)
  - `09aafc5` — `minFlux=1` numerical robustness fix (found during a `runMSE` test run)
- **Verification:**
  - `test/linprobdiag.m`: 8/8 pass locally on MATLAB R2025b (Mac); path-resolution checks pass (`which solveLP` → `toolbox/core/`, `which checkSolution` → the RAVEN 2.0 folder)
  - `runMSE` test run (AS9601, A13_03, 10 m): no sum-flux warning; all `minFlux=1` calls return `stat=1`
  - **Outstanding:** one run on the R2019a cluster (`module load mit/matlab/2019a`) to empirically confirm the R2019a exit-flag values in the `optimizeWithLinprob.m` mapping table (tests 5 and 7)

### Implementation deviations from this plan (final code)

- **Exit-flag mapping:** the draft table above labeled `4/-4` as "numeric error" and `3/-3` as "unbounded"; per the documented R2019a legacy `linprog` semantics, `4/-4` = infeasible (modern HiGHS-based linprog: infeasible/unbounded) and `-101` = numeric error. Implemented per the documented semantics (re-verification on the cluster still outstanding, per the "verify empirically" note in the plan's Verification section).
- **Algorithm option:** the value `'dual-simplex'` is only accepted by the legacy solvers; modern (HiGHS-based) `linprog` rejects it (valid values there include `'dual-simplex-highs'`). The adapter tries `'dual-simplex'`, then `'dual'`, then the solver default, so the same code runs on R2019a and modern MATLAB.
- **`linprog` call form:** 7-argument call (modern `linprog` dropped the `x0`/`nonlcon` slots); valid on both solver generations.
- **Failure-`x` guard:** on infeasibility, linprog may return a scalar NaN/empty `x`; the adapter reports NaN fluxes.
- **Test 1:** the actual `sparse(...)` call in the old `mosekdiag.m` encodes rows `x1+x3`/`x1+x2` (true optimum `f=1`), not the `x1+x2`/`x2+x3` described in this plan; the test uses the plan-described matrix (optimum `f=4`, `x=[4;0;1]`, unchanged).
- **`minFlux=1` objective-fix slack (added in `09aafc5`):** the MOSEK-era relative slack `1e-6` gives an absolute margin `|f|·1e-6` (~3e-8 for a growth rate of 0.03), at or below the linprog/HiGHS feasibility tolerance (~1e-7) — the sum-fluxes LP was intermittently declared infeasible ("Could not solve the problem of minimizing the sum of fluxes", `stat=-2`). Fix: slack widened to `1e-4`, and the loop-removal step is skipped when `|f| < 1e-3` (margin necessarily below the solver tolerance; the pipeline reports growth < 1e-3 as NaN anyway, so original fluxes are kept and `stat` stays 1).

## Background / current state

**Active MOSEK touch points** (code on the MATLAB path at runtime):

| File | Role |
|---|---|
| `toolbox/core/solveLP.m:85,94` | Main LP entry point for the whole MSE pipeline. Builds MOSEK-style `prob` struct (`c, a, blc, buc, blx, bux`), calls `mosekopt(...)`, reads `res.sol.bas.{xx,pobjval}`, returns `hsSolOut=res.sol.bas` |
| `toolbox/external/RAVEN-2.0.0-alpha/solver/solveLP.m` | Identical copy (RAVEN's). Shadowed by `toolbox/core/solveLP.m` via path order; left as dead code after Mosek removal (see "Left untouched") |
| `RAVEN/solver/getMILPParams.m` | Builds MOSEK param struct (`MSK_DPAR_*`, time limit, `relGap`); called from `solveLP` — superseded by inline options in the adapter |
| `RAVEN/solver/checkSolution.m` | RAVEN 2.0 version parses MOSEK `res` (`rcode`, `sol.bas.prosta/solsta`, license codes) — works on the synthesized result; v2.11.4's replacement reads `res.stat` instead, which the dual-contract `res` also satisfies |
| `RAVEN/solver/optimizeProb.m` | Solver dispatch (`mosek`/`gurobi`/`cobra` via RAVEN pref); used by MILP paths |
| `RAVEN/core/getMinNrFluxes.m` | MILP (binary vars via `prob.ints.sub`) through `optimizeProb`; checks `res.rcodestr=='MSK_RES_TRM_MAX_TIME'` |
| `RAVEN/INIT/runINIT.m` | MILP via `optimizeProb`; reads `res.sol.int.{pobjval,xx}` |
| `toolbox/wrappers/AMT_Wrapper.m:7` | `addpath(genpath('~/mosek/'))` |
| `test/mosekdiag.m`, `readme.md`, `.gitignore` | Diagnostics / docs / license |

**Consumer note:** `AMT_Simulation.m:146` and `runMSE.m:96` read `hsSolOut.y` (MOSEK duals) into `Solution.Shadow`, consumed by `toolbox/analysis/AMT_Analysis2.m`. Per decision, shadow prices are dropped: the adapter synthesizes `y` as zeros so these consumers keep running (shadow analyses become uninformative — accepted).

**Web research findings (informing the design):**

- Upstream RAVEN discontinued MOSEK in **v2.4.0** (Jun 2021, PR #258; `setRavenSolver('mosek')` errors). Modern RAVEN bundles GLPK MEX binaries (open source, platform MEX files → load on R2019a), supports Gurobi/SCIP, or delegates to the COBRA Toolbox. Latest stable is **v2.11.4** (Oct 2025).
- Upstream also: **deleted `getMILPParams`** (obsolete 2.7.10, removed by 2.10.4), **rewrote `checkSolution`** to read `res.stat` (1/2/0) instead of MOSEK `rcode`/`solsta`, and flipped the `solveLP` objective sign (announced 2.7.12, applied 2.9.1 — RAVEN's `solveLP` now reports positive `f` for maximization, the *opposite* of the RAVEN-2.0/MSE convention). This migration is the **prerequisite** for the RAVEN upgrade; see `upgradeRAVEN_plan.md`.
- The COBRA Toolbox's `changeCobraSolver('matlab')` is itself just `linprog` under the hood — an extra ~200 MB dependency with no benefit over calling `linprog` directly.
- Modern RAVEN `solveLP` uses a clean formulation: append one auxiliary variable per metabolite so `blc ≤ Sv ≤ buc` becomes box bounds on the aux vars. We adopt this (see below) — it maps to `linprog` with no equality/inequality row-splitting logic.

## Design

### New file: `toolbox/core/optimizeWithLinprob.m`

`res = optimizeWithLinprob(prob, params)` — takes the existing MOSEK-style `prob` struct and returns a synthetic `res` (dual-contract, see below), so `checkSolution.m`, the `solveLP` flow, and `hsSolOut.y` consumers work unchanged. Placed in `toolbox/core/` so it can never be shadowed by RAVEN subdirectories or `old_JRC/`.

**1. Problem translation (RAVEN-main style):**

```matlab
nMets = size(prob.a,1);
f    = [prob.c; zeros(nMets,1)];
Aeq  = [prob.a, -eye(nMets)];
beq  = 0;
lb   = [prob.blx; prob.blc];
ub   = [prob.bux; prob.buc];
[x, fval, exitflag] = linprog(f, [], [], Aeq, beq, lb, ub, [], [], opts);
fluxes = x(1:numel(prob.c));
```

Auxiliary variables absorb the `blc ≤ Sv ≤ buc` intervals (internal metabolites: b=0 → aux var pinned at 0; uptake intervals: bounded accordingly). Sparse matrices pass through. No hot-start (MOSEK basis has no `linprog` equivalent — the `hsSol` input becomes a no-op).

**2. Options (R2019a-compatible; built inline — no `getMILPParams`):**

```matlab
maxTime = 36000;  % seconds (10 h, matches Mosek-era default)
if isfield(params,'maxTime'), maxTime = params.maxTime*60; end
display = 'off';
if isfield(params,'printReport') && params.printReport, display = 'iter'; end
opts = optimoptions('linprog','Display',display,'Algorithm','dual-simplex','MaxTime',maxTime);
```

`dual-simplex` mirrors the old `MSK_OPTIMIZER_FREE_SIMPLEX` choice. `relGap` ignored for LP. No separate `getMILPParams` is created: the Mosek-era copies (`RAVEN/solver/`, `old_JRC/`) are left intact for the Mosek-era `solveLP` copies, and a new `RAVEN/solver/getMILPParams.m` would have been silently shadowed by `old_JRC/getMILPParams.m` (`genpath` sorts subdirectories alphabetically: `old_JRC` < `solver`). Inlining avoids the collision entirely.

**3. Synthesized `res` (dual-contract: MOSEK-style fields *and* `res.stat`):**

- `res.sol.bas.xx` (fluxes), `.pobjval` (fval), `.prosta`, `.solsta`
- `res.sol.bas.y = zeros(nMets,1)` — keeps `hsSolOut.y` consumers from crashing
- `res.rcode`, `res.rcodestr`, `res.rmsg`
- **`res.stat`** (1 = optimal, 2 = feasible but not optimal, 0 = infeasible/other) — RAVEN v2.11.4's rewritten `checkSolution` reads only `res.stat`; RAVEN 2.0's reads the MOSEK fields. Setting both keeps the call to (upstream) `checkSolution` working on either RAVEN version without vendoring a local copy (see `upgradeRAVEN_plan.md`)
- exitflag → status mapping (verify empirically on R2019a in unit tests):
  - `1` → `solsta = 'MSK_SOL_STA_OPTIMAL'`, `prosta` without `INFEASIBLE`, `stat = 1`
  - `2, 5, -2, -5` → `INFEASIBLE` strings in `prosta`/`solsta`, `stat = 0`
  - `3, -3` (unbounded) → treated as infeasible (`INFEASIBLE` in `prosta`), message notes unbounded, `stat = 0`
  - `-1` (time/iter limit) → `solsta` without `OPTIMAL`, `prosta` without `INFEASIBLE`, `stat = 2`
  - `4, -4` (numeric error) → treated as infeasible, message notes numeric error, `stat = 0`

**4. MILP guard:** if `isfield(prob,'ints')` → `error('MILP solving removed with MOSEK; use minFlux=0 or 1')`

### No longer needed: `getMILPParams`

Originally planned as a rewrite of `RAVEN/solver/getMILPParams.m`; superseded by the inline options above — `optimizeWithLinprob` builds the `optimoptions` from `params` directly, so MSE code no longer calls `getMILPParams` at all. The Mosek-era copies (`RAVEN/solver/getMILPParams.m`, `old_JRC/getMILPParams.m`) stay untouched (they remain correct for the Mosek-era `solveLP` copies), and upstream deleted the function entirely by v2.11.4, so nothing forked survives the RAVEN upgrade.

## File-by-file changes

| # | File | Change |
|---|---|---|
| 1 | `toolbox/core/optimizeWithLinprob.m` | **New** — adapter above (inline options, dual-contract `res`) |
| 2 | `toolbox/core/solveLP.m` | Replace `mosekopt` call (line 85) + hot-start param block (lines 75–84) + infeasible-retry block (lines 92–96) with `res = optimizeWithLinprob(prob, params)`. Keep `checkSolution`, `hsSolOut=res.sol.bas`, all `minFlux` logic. Case 3 (`minFlux=3`): wrap `getMinNrFluxes` in `try/catch` → existing warning + `stat=-2` |
| 3 | `toolbox/wrappers/AMT_Wrapper.m:7` | Remove `addpath(genpath('~/mosek/'))` |
| 4 | `test/mosekdiag.m` → `test/linprobdiag.m` | Replace with unit tests below |
| 5 | `readme.md` | Dependencies: MATLAB Optimization Toolbox instead of Mosek 9; delete license paragraph (lines 28, 35); RAVEN dependency → 2.11.4 (see `upgradeRAVEN_plan.md`) |
| 6 | `.gitignore` | Drop `mosek.lic` |
| 7 | `RAVEN/plotting/plot_shadow_RAV.m` | Cosmetic: title text `RAVEN(MOSEK)` → `RAVEN(linprog)` (optional; apply to the post-upgrade RAVEN folder) |

**Left untouched (out of scope, not on path / server-only):** `old_JRC/*`, all ` 2/3/4` backup copies, `RAVEN/doc/`, `RAVEN/INIT/getTINITmodelFromArrayDataInServer2.m` (hardcoded server mosek path + direct `mosekopt` calls; simply won't run), `runINIT.m` (its `optimizeProb` call now errors without Mosek; line 295 `MSK_IPAR_OPTIMIZER` becomes a harmless no-op), and **all RAVEN-internal solver files** (`RAVEN/solver/solveLP.m`, `RAVEN/solver/getMILPParams.m`, `RAVEN/solver/optimizeProb.m`): deliberately *not* updated or forked — after Mosek removal they are dead code that never resolves (`toolbox/core/solveLP.m` wins on the path; MSE no longer calls `getMILPParams` or `optimizeProb`). The RAVEN upgrade (`upgradeRAVEN_plan.md`) replaces them with upstream glpk-based versions, which must not shadow `toolbox/core/solveLP.m` (checked via `which solveLP` in that plan).

## Verification: unit tests in `test/linprobdiag.m`

1. **Known-answer LP** — reuse `mosekdiag.m`'s test problem (`c=[1,2,0]'`, `a` sparse with rows `x1+x2` / `x2+x3`, `blc=[4,1]`, `buc=[6,inf]` → optimum `f=4, x=[4,0,1]'`); assert exact
2. **Model-scale LP** — `solveLP` on a model from `data/GEM/` → `stat==1`, `fval ≈ f'*x`, fluxes satisfy `blc ≤ Sx ≤ buc` and variable bounds
3. **`minFlux=1`** (the pipeline's actual call, `solveLP(model,1)`) → `stat==1`, `hsSolOut.y` present and zeros
4. **`checkSolution` compatibility** — pass the synthesized `res` from `optimizeWithLinprob` to the upstream `checkSolution` → `isFeasible`/`isOptimal` correct for optimal and infeasible cases; must hold for both the RAVEN 2.0 (MOSEK-field) and RAVEN 2.11.4 (`res.stat`) versions, i.e. the dual-contract `res` works either way
5. **Infeasible** model (impossible bound) → `stat==-1`, message correct
6. **Two-column `model.b`** (interval constraints, `blc < buc`) → solves, mass balance within intervals
7. **Time limit** — feasible problem with tiny `MaxTime` on a larger model → no crash, `stat ≤ 0`
8. **MILP guard** — `solveLP(model,3)` degrades gracefully (warning + `stat=-2`); direct `getMinNrFluxes` call → clear solver error (no Mosek → `mosekopt` undefined on RAVEN 2.0; glpk-MILP error on RAVEN 2.11.4)

Also verify path resolution before running tests: `which optimizeWithLinprob` / `which solveLP` → `toolbox/core/`, `which checkSolution` → the RAVEN folder (either version). Run locally first, then once on the R2019a cluster (`module load mit/matlab/2019a`) to confirm exit-flag values and option names match the mapping table in `optimizeWithLinprob`.

## Accepted consequences / risks

- `Solution.Shadow` will be all zeros → shadow-price analyses in `AMT_Analysis2.m` produce no information (explicitly accepted)
- No hot-start / basis reuse — MSE pipeline doesn't pass `hsSol`, so no main-workflow cost; RAVEN helpers that do (`getEssentialRxns`, `getAllowedBounds`) just get slower
- Slight numeric differences vs MOSEK fluxes (different solver/bases) — expected
- Exit-flag semantics differ between R2019a (legacy algorithms) and modern MATLAB (HiGHS) — the mapping table is R2019a-flavored and validated by tests 5/7 on the cluster
- MILP features (`minFlux=3`, `runINIT`, gap-filling via `fillGaps`) unavailable until a MILP-capable path is added later
- **Ordering**: this migration must land *before* the RAVEN upgrade to 2.11.4 (`upgradeRAVEN_plan.md`) — upgrading RAVEN first breaks the pipeline immediately (`getMILPParams` deleted upstream, `checkSolution` contract changed)
