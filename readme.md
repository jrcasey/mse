# Microbial Simulation Environment

The Microbial Simulation Environment (MSE) is a MATLAB toolbox for the simulation of genome-scale metabolic models (GEMs) in the natural environment. It was designed to relax the static parameterizations of cell physiology typical of standard flux balance analysis (FBA) simulations, by allowing for cellular acclimation processes (nutrient transport, photoacclimation, macromolecular allocation) which are important under environmental conditions which depart from 'optimal' laboratory growth conditions. 
  
The impact of physiological acclimation on fitness can be substantial. Below is a histogram of the relative increase in growth rates due to acclimation (see MSE Pipeline section below) for a collection of 69 strains of a cyanobacterial genus *Prochlorococcus* along a meridional section of the North and South Atlantic Oceans:

![FitnessGains](/docs/images/FitnessGains.jpg)

### Citation
Casey et al., 2022 [link to article](https://www.science.org/doi/10.1126/sciadv.abl4930)

### MSE Pipeline
This distribution includes a complete dataset for you to try out, since there is quite a bit of fairly specialized experimental data that are needed. MSE is compatible with the [PanGEM Toolbox](https://github.com/jrcasey/PanGEM), which generates strain-specific GEMs from a pangenome. The MSE pipeline is implemented in several sequential steps:

1. Load a strain GEM.
2. Parse environmental parameters. These currently include temperature, light (spectral downwelling irradiance), and nutrients (ammonia, nitrite, nitrate, phosphate). 
3. Specification of the GEM. Assigns initial physiological parameters from experimental data collected during exponential growth in 'optimal' laboratory growth conditions (i.e., nutrient replete, optimal temperature, optimal light). These data include cell size, macromolecular compositions, metabolomics, DNA and RNA base stoichiometry, maximum photosynthetic rates, transporter abundances from quantitative proteomics, growth and non-growth associated maintenance ATP requirements, and pigment concentrations.
4. Specification of constraints. Constraints include upper and lower bounds on cell size, macromolecular compositions, and pigment concentrations and pigment ratios. Upper bounds on cell size set upper bounds on nutrient transporter abundances, based on available membrane surface area.   
5. Nutrient transport optimization (OptTrans). Adjusts membrane transporter abundance and cell size to maximize growth rate. Based on the model of [Casey and Follows, 2020](https://jrcasey.github.io/assets/docs/CaseyFollows2020.pdf).
6. Photoacclimation (PhysOpt) - optimally adjusts pigment content to maximize growth rate, based on the *in situ* downwelling irradiance spectrum and the absorption spectra of each light-harvesting or photoprotective pigment, subject to constraints on their concentrations and photosystem ratios. Macromolecular allocation (also part of PhysOpt). optimally adjusts the macromolecular composition of biomass to maximize growth rate. The relative abundance of protein, lipid, carbohydrate, RNA, cell wall, pigments, and several intracellular dissolved metabolite pools are allowed to vary within some experimentally defined bounds, subject to the substrate uptake rate constraints determined in the nutrient transport acclimation step.  
7. $l_{1}$-norm FBA. Solves the FBA problem (max $c^{T}v$, s.t. $Sv=0$, $v^{lb}\leq v < v^{ub}$), stores the function value $f$, and then minimizes the euclidian of the flux vector $v$ subject to $Sv=0$, $c^{T}v = f$ and $v^{lb}\leq v < v^{ub}$.
8. Adjusts growth rate and fluxes for temperature effects. A parameterization of growth rate dependence on temperature is applied, specifying the optimal growth temperature predicted by a machine learning algorithm called [TOME](https://github.com/EngqvistLab/tome_cool) which requires only the translated genome sequence.

Additionally, there are quite a number of post-run clean-up steps, sanity checks and various analyses included to help you make sense of the output.


### Installation
Dependencies: [RAVEN 3.0.0b3](https://github.com/CompMetEng/RAVEN) (the upgrade from the previously bundled 2.0.0-alpha was executed on 2026-12-08 per `docs/developmentPlans/completedPlans/upgradeRAVEN_plan.md`, deviating from its v2.11.4 target to RAVEN 3 — see that plan's execution record), MATLAB R2019a or newer with the [Optimization Toolbox](https://www.mathworks.com/products/optimization.html) (the LP is solved with `linprog`; no commercial solver license is required).

1. Clone the repository to a local directory (using your SSH key): `git clone git@github.com:jrcasey/mse.git`
2. Add to MATLAB path: `addpath(genpath(path/to/mse/));`
3. MSE is typically run in batch. Start by specifying paths and other options with the script `toolbox/wrappers/BatchSetup.m` 
4. The outer wrapper for running MSE is the script `toolbox/wrappers/mse.m`. This wrapper is called by the shell script `job2.sh`, which is in turn called by the SLURM array loop `Job_loop.sh`. OR, if you would just like to run a batch locally, you can edit the `sbatch --array` line in Job_loop.sh to store the variable `SLURM_ARRAY_TASK_ID`, which is read by `mse.m`. OR, if you just want to run a single simulation, use the function `/toolbox/wrappers/runMSE.m`

### AOBA-S LX deployment (sample-array batch)
For the 500k-sample x 69-strain growth-surface batch, MSE is deployed on the AOBA-S LX environment (front-end `sfront.cc.tohoku.ac.jp`, queue `lx`, single node per job, 64 cores). The design is documented in `docs/developmentPlans/activePlans/aoba_s_deployment_plan.md`.

- **One shared entry point** — `toolbox/wrappers/mse_batch.m` runs locally and on the server; only the config differs: `toolbox/wrappers/localConfig.m` (10 workers) vs `toolbox/wrappers/aobaConfig.m` (64 workers, `/short` output).
- **Input** — a long CSV (one row per sample: `SampleID,PAR,T,NH4,NO2,NO3,PO4`) is turned into an environment master `.mat` (with the 400–686 nm downwelling spectrum synthesized from PAR via `toolbox/core/parEdFromPAR.m`) by `toolbox/wrappers/buildEnvMaster.m`.
- **Submission** — `submit_aoba.sh` emits one `qsub` per sample-chunk (`-q lx -b 1`, tight `elapstim_req`, `-m be` email notifications, `OMP_NUM_THREADS=1`). Track with `reqstat`, cancel with `qdel`. See the AOBA-S section of `usefulCommands.md`.
- **Checkpointing** — one `Solution_<globalIdx>.mat` per grid point under `<outRoot>/Solution/<chunkID>/`, written on completion and skipped if present, so resubmission of a chunk is safe.
- **Compilation** — `toolbox/analysis/compile_aoba_solutions.m` builds per-strain `FullSolution_<strain>.mat` (coordinates from the stored `strName`/`sampleID` fields) and reports the missing set in `missingIdx.mat`.
- **Tests** — `test/test_mse_batch.m` covers the spectrum unit tests, a serial `mse_batch` vs `runMSE` regression, idempotency, failure handling, and a 10-worker smoke run: `matlab -batch "run('test/test_mse_batch.m')"`.

Please send me your [feedback](https://jrcasey.github.io/)! 

