# Construct N matrix in PanGEM Toolbox

Build `N` as a sparse **protein-by-flux** matrix. Give each catalytic flux its own `FluxID`, so forward and reverse directions and alternative isoenzymes can each have a column. Use the same `ProteinID` wherever the same protein appears. Then `N(i,j)` is the number of copies of protein `i` in the complex that carries flux `j`.

### Example input

```matlab
% One row per column of q, in the order used by the LP.
fluxMap = table( ...
    ["R1_fwd_AB"; "R1_fwd_C"; "R1_rev_AB"; "EX_fwd"], ...
    [1; 1; 1; 2], ...
    [1; 1; -1; 1], ...
    [20; 35; 12; NaN], ...
    'VariableNames', {'FluxID', 'RxnIdx', 'Direction', 'Kcat_s'});

% One row per protein in each catalytic flux.
% The AB complex contains two copies of A and one of B.
subunits = table( ...
    ["R1_fwd_AB"; "R1_fwd_AB"; "R1_fwd_C"; "R1_rev_AB"; "R1_rev_AB"], ...
    ["A";         "B";         "C";        "A";         "B"], ...
    [2; 1; 1; 2; 1], ...
    'VariableNames', {'FluxID', 'ProteinID', 'Copies'});
```

### Construct `N`

```matlab
fluxIDs = string(fluxMap.FluxID);
assert(numel(unique(fluxIDs)) == height(fluxMap), ...
    'FluxID must be unique in fluxMap.');

[foundFlux, fluxCol] = ismember(string(subunits.FluxID), fluxIDs);
assert(all(foundFlux), 'A subunit row references an unknown FluxID.');

[proteinIDs, ~, proteinRow] = unique(string(subunits.ProteinID), 'stable');
copies = subunits.Copies;

assert(all(isfinite(copies) & copies > 0 & copies == fix(copies)), ...
    'Subunit counts must be positive integers.');
assert(size(unique([proteinRow, fluxCol], 'rows'), 1) == height(subunits), ...
    'Combine duplicate protein–flux rows into a single copy count.');

N = sparse(proteinRow, fluxCol, copies, ...
    numel(proteinIDs), height(fluxMap));

% Column-aligned inputs for the LP from above.
rxnIdx = fluxMap.RxnIdx;
direction = fluxMap.Direction;
kcat_s = fluxMap.Kcat_s;
```

For this example, `full(N)` is `[2 0 2 0; 1 0 1 0; 0 1 0 0]`. The exchange reaction gets an all-zero column because it appears in `fluxMap` and has no subunit rows.

Use `proteinIDs` to align your molecular weights and any protein caps to the rows of `N`. For example, if your molecular weights are in a table called `proteinData`:

```matlab
[foundProtein, idx] = ismember(proteinIDs, string(proteinData.ProteinID));
assert(all(foundProtein), 'A modeled protein is missing from proteinData.');
MW_g_mol = proteinData.MW_g_mol(idx);
```

The same protein can appear in many columns. Keeping it on one row is what makes `W*q` sum its demand across all the reactions it serves.

# Write GECKO LP in MSE

Your total protein, molecular weights, \(k_{\mathrm{cat}}\) values, and subunit stoichiometries are enough to build a first enzyme-constrained FBA model **if you can map each catalytic complex to its GEM reaction, direction, and constituent protein IDs**. The protein IDs matter because the same protein may contribute to multiple reactions. Individual protein abundances are optional. The main quantity you still need to choose is how much of the measured total protein is available to the reactions you constrain. [www.nature.com](https://www.nature.com/articles/s41596-023-00931-7?utm_source=chatgpt.com)

Since you already have the kinetic data, I’d start by writing the LP directly in MATLAB. It implements GECKO’s enzyme accounting and makes the mapping, units, and protein budget easy to inspect. You can use the native GECKO model format if you want its reporting and analysis tools. [sysbiochalmers.github.io](https://sysbiochalmers.github.io/GECKO/doc/src/geckomat/change_model/applyKcatConstraints.html?utm_source=chatgpt.com)

## 1. Map the GEM reactions to catalytic fluxes

Keep your original GEM flux vector \(v\), but represent it as \(v=Tq\), where each element of \(q\ge0\) is the flux through **one reaction direction using one catalytic complex**. Each column of \(T\) has one nonzero entry: \(+1\) for the forward direction or \(-1\) for the reverse direction of the corresponding GEM reaction.

- **Reversible reaction.** Give the forward and reverse directions separate columns, each with its own \(k_{\mathrm{cat}}\) if available.
- **Isoenzymes.** Give each alternative catalyst a separate column for the same reaction direction. Apply the original GEM bounds to their **combined net flux**.
- **Multisubunit complex.** Give the complex one flux column. If it contains two copies of A and one of B, set \(N_{A,j}=2\) and \(N_{B,j}=1\) in the protein-by-flux subunit matrix \(N\). If your \(k_{\mathrm{cat}}\) is reported per active site, convert it to turnover per complex before using that stoichiometry.
- **Exchange, biomass, and other bookkeeping reactions.** Include their allowed directions with zero enzyme cost. For an enzyme-catalyzed reaction with missing kinetics, make the treatment explicit. A zero cost lets the optimizer use that route without drawing from the pool. For uptake, charge the actual transporter reaction if the GEM represents it separately from exchange. [pmc.ncbi.nlm.nih.gov](https://pmc.ncbi.nlm.nih.gov/articles/PMC5572397/?utm_source=chatgpt.com)

## 2. Add the protein budget to FBA

With fluxes in mmol gDW\(^{-1}\) h\(^{-1}\), molecular weights \(M_i\) in g mol\(^{-1}\), and turnover numbers in s\(^{-1}\), define

\[
W_{ij}=\frac{N_{ij}M_i}{3600\,k_{\mathrm{cat},j}},
\qquad
p=Wq.
\]

The numerical value of \(M_i\) in g mol\(^{-1}\) also gives mg mmol\(^{-1}\), so \(p_i\) is in **mg protein per g dry weight**. For example, a 50 kDa enzyme turning over at \(10\ \mathrm{s}^{-1}\) requires \(5\ \mathrm{mg\,gDW^{-1}}\) to carry \(3.6\ \mathrm{mmol\,gDW^{-1}\,h^{-1}}\). GECKO’s full model encodes the same coefficients in protein pseudo-metabolite rows. [sysbiochalmers.github.io](https://sysbiochalmers.github.io/GECKO/doc/src/geckomat/change_model/applyKcatConstraints.html?utm_source=chatgpt.com)

The optimization becomes

\[
\begin{aligned}
\max_{q\ge 0}\quad &c^\top Tq\\
\text{subject to}\quad &STq=0,\\
&\ell\le Tq\le u,\\
&\mathbf{1}^\top Wq\le P_{\mathrm{pool}},\\
&(Wq)_i\le p_i^{\max}\qquad\text{for proteins with abundance data}.
\end{aligned}
\]

If your measured total protein is \(P_{\mathrm{tot}}\) in g protein per gDW, the GECKO 3 pool convention is \(P_{\mathrm{pool}}=1000P_{\mathrm{tot}} f\sigma\) in mg gDW\(^{-1}\). Here \(f\) is the fraction of total protein represented by your constrained reactions, and \(\sigma\) is an effective average saturation factor. For your cyanobacterial GEM, \(f\) depends in part on whether photosystem, antenna, and transporter **proteins** are already charged to the model. If you already have a budget for the represented enzymes or use effective turnover numbers that account for saturation, account for those adjustments only once. [sysbiochalmers.github.io](https://sysbiochalmers.github.io/GECKO/doc/src/geckomat/change_model/setProtPoolSize.html?utm_source=chatgpt.com)

## 3. MATLAB implementation

This uses Optimization Toolbox’s `linprog`. It assumes a standard \(Sv=0\) GEM with fields `S`, `lb`, `ub`, and `c`. `rxnIdx`, `direction`, and `kcat_s` have one entry per column of `N`. `MW_g_mol` and `proteinCap_mg_gDW` have one entry per row of `N`. Set unmeasured protein caps to `Inf`. [MATLAB](https://www.mathworks.com/help/optim/ug/linprog.html?utm_source=chatgpt.com)

```matlab
% T maps nonnegative catalytic fluxes q to signed GEM fluxes v.
nRxn = size(model.S, 2);
nFlux = size(N, 2);
nProt = size(N, 1);
T = sparse(rxnIdx(:), (1:nFlux)', direction(:), nRxn, nFlux);

% W maps catalytic fluxes to protein demand in mg/gDW.
% Zero columns of N represent reactions with no protein charge.
catalyzed = full(any(N, 1)).';
kcat = kcat_s(:);
assert(all(isfinite(kcat(catalyzed)) & kcat(catalyzed) > 0), ...
    'Every catalyzed flux column needs a positive finite kcat.');

invKcat_h = zeros(nFlux, 1);
invKcat_h(catalyzed) = 1 ./ (3600 * kcat(catalyzed));
W = spdiags(MW_g_mol(:), 0, nProt, nProt) * sparse(N) ...
    * spdiags(invKcat_h, 0, nFlux, nFlux);
proteinCost = full(sum(W, 1)).';

% Enforce original GEM bounds on the net flux T*q.
upper = model.ub(:);
lower = model.lb(:);
hasUpper = isfinite(upper);
hasLower = isfinite(lower);

cap = proteinCap_mg_gDW(:);
hasCap = isfinite(cap);

A = [T(hasUpper, :); -T(hasLower, :); proteinCost.'; W(hasCap, :)];
b = [upper(hasUpper); -lower(hasLower); Ppool_mg_gDW; cap(hasCap)];
Aeq = sparse(model.S) * T;
beq = zeros(size(Aeq, 1), 1);
qLower = zeros(nFlux, 1);
growthObj = T.' * model.c(:);

% First solve: maximize the GEM objective, usually biomass production.
[qGrowth, ~, flag] = linprog(-growthObj, A, b, Aeq, beq, qLower, []);
assert(flag == 1, 'Growth LP did not converge to an optimum.');
maxGrowth = growthObj.' * qGrowth;

% Second solve: minimize protein demand at essentially the same growth.
growthTol = 1e-9 * max(1, abs(maxGrowth));
[q, ~, flag] = linprog(proteinCost, ...
    [A; -growthObj.'], [b; -(maxGrowth - growthTol)], ...
    Aeq, beq, qLower, []);
assert(flag == 1, 'Minimum-protein LP did not converge to an optimum.');

v = T * q;                       % Signed fluxes in original GEM order
proteinUsage_mg_gDW = W * q;      % One value per protein
usedPool_mg_gDW = sum(proteinUsage_mg_gDW);
growth = model.c(:).' * v;
```

If your existing FBA has additional constraints written in terms of \(v\), carry them over by multiplying their coefficient matrices by \(T\). The second solve is an explicit modeling choice: it selects the **minimum-protein allocation** among near-growth-optimal solutions. Both solves can still admit multiple optima. To see whether a particular allocation is determined, minimize and maximize the corresponding row of \(Wq\) at fixed growth, with the minimum total protein cost also fixed if that is part of your prediction.

For **native GECKO 3**, the corresponding workflow is `makeEcModel` on the RAVEN-format GEM, align your data to the expanded `ec.rxns` and `ec.enzymes` indices, populate `ec.kcat`, `ec.mw`, and `ec.rxnEnzMat`, then run `applyKcatConstraints` and `setProtPoolSize`. The native `ec.rxnEnzMat` is **reaction-by-protein**, the transpose of `N` above. The full model’s `enzymeUsage` function reads protein usage from the solved flux vector. [sysbiochalmers.github.io](https://sysbiochalmers.github.io/GECKO/doc/src/geckomat/change_model/makeEcModel.html?utm_source=chatgpt.com)

I verified the LP on a toy network with reverse-signed uptake, two isoenzymes, an individual protein cap, and a shared pool using SciPy. MATLAB execution of the snippet remains unverified.
