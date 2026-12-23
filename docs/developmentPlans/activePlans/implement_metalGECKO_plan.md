Yes. The simplest extension is **one intracellular quota constraint per metal**. Your existing GECKO LP already computes the protein required to sustain a flux distribution. Convert that protein demand to moles of subunits, multiply by their metal stoichiometries, and cap the result. The optimization stays linear, and iron-intensive enzymes compete for the same Fe pool.

## Add a metal budget to the existing LP

In your MATLAB formulation, \(p=Wq\) gives the required protein mass in mg gDW\(^{-1}\). Let \(Z_{mi}\) be the number of atoms of metal \(m\) per copy of protein subunit \(i\), with the columns of \(Z\) ordered by `proteinIDs`. The modeled enzyme-bound metal quota is

\[
Q^{\mathrm{enz}} = Hq,\qquad
H = Z\,\operatorname{diag}\!\left(\frac{1000}{M_i}\right) W,
\qquad
Hq \le Q^{\mathrm{avail}},
\]

where \(M_i\) is in g mol\(^{-1}\) and the quotas are in **µmol metal gDW\(^{-1}\)**. `W` already accounts for the number of copies of each subunit in each complex through `N`. In `Z`, enter **4 Fe atoms** for one \([4\mathrm{Fe}\!-\!4\mathrm{S}]\) cluster per subunit. If a cofactor is shared at a subunit interface, assign its atoms so they are counted once per complex.

```matlab
% Z: metals x proteins, in the same protein order as the rows of W
% Qavail_umol_gDW: one available quota per metal, Inf for an uncapped metal

nProt = size(W, 1);
massToMoles = spdiags(1000 ./ MW_g_mol(:), 0, nProt, nProt);
H = sparse(Z) * massToMoles * W;

% Append before both the growth and minimum-protein solves.
quota = Qavail_umol_gDW(:);
hasQuota = isfinite(quota);
A = [A; H(hasQuota, :)];
b = [b; quota(hasQuota)];

% After solving for q, recover modeled enzyme-bound metal demand.
Qenzyme_umol_gDW = H * q;
```

As a unit check, a 50 kDa subunit required at \(5\) mg gDW\(^{-1}\) corresponds to \(0.1\) µmol subunit gDW\(^{-1}\). One \([4\mathrm{Fe}\!-\!4\mathrm{S}]\) cluster per subunit gives a demand of \(0.4\) µmol Fe gDW\(^{-1}\).

Set \(Q^{\mathrm{avail}}\) to the share of the cellular quota available to the proteins represented in `W`. If you start from a whole-cell Fe measurement, account for storage and any Fe-bearing machinery outside the modeled pool. For your cyanobacterial GEM, check whether the photosystems are already represented as Fe-bearing complexes. If their abundance is prescribed separately, you can calculate their Fe requirement from that abundance and deduct it from the available quota. Phytoplankton quota models have explicitly represented photosystem and storage Fe as separate pools. [pmc.ncbi.nlm.nih.gov](https://pmc.ncbi.nlm.nih.gov/articles/PMC9749492/?utm_source=chatgpt.com)

## If your input is an iron uptake rate

The quota above is an **inventory** in µmol Fe gDW\(^{-1}\). Uptake is a **rate** in µmol Fe gDW\(^{-1}\) h\(^{-1}\). At balanced growth with negligible Fe loss, net uptake must cover growth dilution:

\[
J_{\mathrm{Fe}} \;\ge\;
\mu\left(Q_{\mathrm{Fe}}^{\mathrm{enz}}+Q_{\mathrm{Fe}}^{\mathrm{other}}\right).
\]

At a specified growth rate \(\mu\), this is still a linear constraint. If you optimize \(\mu\) in the same solve, \(\mu H_{\mathrm{Fe}}q\) is bilinear. For your dynamic model, a simple alternative is to **carry the cellular Fe quota forward as a state**, update it from uptake and dilution, and pass the current available quota into each GECKO solve.

I’d start by **sweeping the available Fe quota at fixed light and nutrient bounds**. Run the same growth and minimum-protein solves at each quota and track both growth and the Fe allocation by pathway. This shows whether the network can substitute lower-Fe routes while maintaining growth, and where further reductions in Fe start to lower maximum growth.

# Handling multiple metals
Yes. The MATLAB formulation already handles **multiple metals in one LP**. Give `Z` one row per metal and one column per protein, in the same protein order as `W`. Give `Qavail_umol_gDW` one entry per metal in the same row order. Then each row of `H*q <= Qavail_umol_gDW` constrains a different metal.

For example, with three proteins and budgets for iron, nickel, and zinc:

```matlab
metalIDs = ["Fe"; "Ni"; "Zn"];
Z = sparse([4 0 2;    % Fe atoms per copy of proteins A, B, C
            0 1 0;    % Ni
            0 0 1]);  % Zn

Qavail_umol_gDW = [FeBudget; NiBudget; ZnBudget];
```

Protein C draws from **both** the Fe and Zn budgets. The solver allocates flux subject to all three budgets and the total protein budget simultaneously. That means tightening Fe can shift flux toward a route that uses more Ni, and a tight Ni budget can in turn limit that substitution. Use `Inf` for any metal you want to track without imposing a cap.

One distinction matters when building `Z`. If a protein requires **both** Fe and Zn, put both counts in its column. If it can use **either** metal, represent the two metallated forms as separate catalytic options, each with its own metal cost and, where available, its own \(k_{\mathrm{cat}}\). If you have a measured abundance cap for the underlying protein, apply it to the **sum** of the two forms.

