function Solution = runMSE(model,envDat,FileNames,Gridding,Options)

% Run MSE pipeline for one strain at one grid point

% Inputs
% strName       -       String. StrainID (e.g., MED4)
% Gridding      -       Struct. Contains the ranges and resolutions for
%                       stations, depths, and wavelengths. 
% EnvDat        -       Struct. Environmental data (nutrients, temp, light)
% FileNames     -       Struct. Contains a list of filenames to be used for
%                       loading strain models, cruise data, and databases.
% Options       -       Struct. Contains various options like 'save',
%                       'maxIter', whether to save the acclimated StrMod's. 

% Outputs
% Solution      -       Struct. Solution contains growth rates, fluxes, BOF
%                       coefficients, uptake rate bounds, pigment specific
%                       absorption, transporter numbers, and cell size.


%% Guard: the right solveLP must resolve (see mse.m / AMT_Wrapper.m)
% RAVEN bundles its own solveLP. RAVEN's checkRaven persists the RAVEN
% folders into the MATLAB saved default path, so in a session where
% toolbox/core does not precede them (e.g. calling runMSE directly
% without addpath(genpath(rootPath))), RAVEN's copy wins. That copy has
% a different .f sign convention and, with glpk, returns hsSolOut
% without the .y field (crash at the shadow step below) - silent wrong
% growth rates otherwise.
rootPath = fileparts(fileparts(fileparts(mfilename('fullpath'))));
if ~strcmp(which('solveLP'), fullfile(rootPath,'toolbox','core','solveLP.m'))
    error('MSE:pathShadowing', ...
        ['solveLP resolves to %s instead of toolbox/core/solveLP.m. ', ...
         'Put the MSE checkout on the path with addpath(genpath(rootPath)) ', ...
         '(so toolbox/core precedes the bundled RAVEN), or remove the RAVEN ', ...
         'folders from the saved MATLAB path (checkRaven adds them).'], ...
        char(which('solveLP')));
end

%% Prepare strain model for simulation
StrMod2 = prepEnvMod(model,FileNames);
StrMod2.description = strcat('Un-acclimated strain model initialized with size and composition constraints - Prochlorococcus strain',{' '},model.id);

%% Optimal Transport
% Load TpDat
TpDat = readtable(FileNames.TpDat_fileName,'ReadVariableNames',true,'Delimiter',',');

% Compile environmental data to retrieve and format TpOpt parameter table
TpDat = getTpOptParams(TpDat,envDat);

% Set up LP
[TpOptLP] = getTpOptLP(StrMod2, TpDat, Options);

% Solve LP
[n_opt,fval,exitflag,output,lambdaTemp,grad,hessian] = fmincon(TpOptLP);

% Calculate and store S_star
S_star = calc_S_star(StrMod2,n_opt(1),TpDat,envDat.T);

% Update model with TpRxns constraints
[StrMod3, vOut, KsOut, VmaxOut] = updateModel_TpOpt(StrMod2,n_opt,TpDat);

% Save optimal cell radius
r_opt = StrMod3.rInit;

%% MM Acclimation and Photoacclimation

% Load physOpt and pigOpt constraints together
Constraints = readtable(FileNames.PhysOptPigOptConstraints_fileName,'ReadVariableNames',true,'Delimiter',',');

% parse entries and get crude fractions
clb_ind = find(contains(Constraints.Constraint,'clb_'));
cub_ind = find(contains(Constraints.Constraint,'cub_'));
crudeFractions = strrep(Constraints.Constraint(clb_ind),'clb_','');

% Prepare pigOpt
% load PigDB
PigDB = readtable(FileNames.PigDB_fileName,'ReadVariableNames',true);

% Specify which pigments to include
PigsIncluded = [{'Divinylchlorophyll_a'},{'Divinylchlorophyll_b'},{'alpha_Carotene'},{'Zeaxanthin'}];
PigMW = [891.4731  905.4566  536.8726  568.8714];
nPigs = numel(PigsIncluded);

% Get reformated pigment specific absorption spectra
PigDat = getSpecificAbsorption(PigDB,PigsIncluded,PigMW,Gridding.lambdaVec); %m2 mmol-1 bandwidth(nm)^-^1

% Compute pigment absorption total
EdSpec = envDat.Ed;
a = nansum(PigDat .* repmat(squeeze(EdSpec)',1,nPigs) .* Gridding.bandwidth); % mmol photons [mmol pig]-1 h-1

% Set up LP
[physOptLP] = getPhysOptLP(StrMod3,Constraints, a, PigsIncluded, Options.maxIter_physOpt);

% Solve LP
[xOut,fval,exitflag,output] = fmincon(physOptLP);

% Save absorption fluxes
pigAbs = a.*xOut(12:15); % mmol photons gDW-1 h-1

% Update model
[StrMod4] = updateModel_pigPhysOpt(StrMod3,xOut,a,crudeFractions);
StrMod4.description = strcat('Acclimated strain model Prochlorococcus strain',{' '},model.id);

%% Temperature correction
OGTDat = readtable(FileNames.OGTDat_Path,'Delimiter',',','ReadVariableNames',true);
T = 273.15 + envDat.T; % convert to K
TCorr = TemperatureCorr(OGTDat,model.id,T);

%% Solve pFBA and temporarily store output
[sol hsSolOut] = solveLP(StrMod4,1);
if sol.stat==1
    fluxes = sol.x.*TCorr(1);
    growth = -sol.f.*TCorr(1);
    shadow = hsSolOut.y;
else
    fluxes = zeros(numel(StrMod4.rxns),1);
    growth = 0;
    shadow = zeros(numel(StrMod4.mets),1);
end
BOF = xOut;

%% Store and save output
% replace zero growth entries with nans
if growth < 1e-3
growth = NaN;
fluxes = nan(numel(fluxes),1);
BOF = nan(numel(BOF),1);
n_opt = nan(numel(n_opt),1);
r_opt = NaN;
pigAbs = nan(numel(pigAbs),1);
vOut = nan(numel(vOut),1);
S_star = nan(numel(S_star),1);
KsOut = nan(numel(KsOut),1);
VmaxOut = nan(numel(VmaxOut),1);
end

% Store in results structure
Solution = struct;
Solution.Growth = growth;
Solution.Fluxes = fluxes;
Solution.Shadow = shadow;
Solution.BOF_coefs = BOF;
Solution.TpOpt = n_opt;
Solution.r_opt = r_opt;
Solution.pigAbs = pigAbs;
Solution.uptakeBounds = vOut;
Solution.S_star = S_star;
Solution.Ks = KsOut;
Solution.Vmax = VmaxOut;
if Options.saveStrMod
    Solution.StrMod = StrMod4;
end

% Store growth rates for each model version
sol1 = solveLP(model,1); % Unacclimated, unconditioned
if sol1.stat==1
    Solution.StrMod1_growth = -sol1.f;
else
    Solution.StrMod1_growth = NaN;
end
sol2 = solveLP(StrMod2,1); % Unacclimated, conditioned
if sol2.stat==1
    Solution.StrMod2_growth = -sol2.f;
else
    Solution.StrMod2_growth = NaN;
end
sol3 = solveLP(StrMod3,1); % Tp acclimated, conditioned
if sol3.stat==1
    Solution.StrMod3_growth = -sol3.f;
else
    Solution.StrMod3_growth = NaN;
end
sol4 = solveLP(StrMod4,1); % Tp and MM acclimated, conditioned
if sol4.stat==1
    Solution.StrMod4_growth = -sol4.f;
else
    Solution.StrMod4_growth = NaN;
end
sol5 = solveLP(StrMod4,1); % Tp and MM acclimated, Temperature corrected, conditioned
if sol5.stat==1
    % TCorr(1), not full TCorr: the first OGT row is the authoritative one
    % (OGTDat.csv carried duplicate rows for MIT1303/MIT1320, removed
    % 20261224; decision: keep the first entry). Same TCorr(1) idiom as
    % the fluxes/growth temperature correction above.
    Solution.StrMod5_growth = -sol5.f.*TCorr(1);
else
    Solution.StrMod5_growth = NaN;
end

end