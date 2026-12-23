function buildEnvMaster(csvPath, outFile)
%BUILDENVMASTER Build the environment master .mat for the AOBA-S LX batch run.
%
% The master file is the single input to mse_batch (local and server). It
% holds, as separate variables:
%   SampleID, PAR, T, NH4, NO2, NO3, PO4   - per-sample state variables,
%                                            in the MSE native units:
%                                            PAR in micromoles photons
%                                            m^-2 s^-1, T in deg C,
%                                            nutrients in nM (nmol L^-1)
%                                            (what envDat / runMSE
%                                            consume; see getTpOptParams)
%   Ed                                      - N x 144 downwelling spectrum
%                                             (mmol photons m^-2 h^-1 per
%                                             band; synthesized from PAR via
%                                             parEdFromPAR)
%   lambdaVec, shape                        - spectral grid + reference shape
%   FileNames, Gridding, Options            - run configuration passed
%                                             through to runMSE unchanged
%   envMeta                                 - provenance (source CSV, load
%                                             options, shape source, date)
%
% Usage:
%   buildEnvMaster                      % use the defaults below
%   buildEnvMaster(csvPath, outFile)    % explicit paths
%
% A function (not a script): R2026b rejects executing a script as a
% function with arguments (hit on LX U1, dry-run job 485884, 20261223).
%
% The production CSV is the ECCO-Darwin 6D hull sample array
% (data/envData/ECCODarwin_HullSampling/hitandrun_samples_6d.csv): 500k
% headerless rows in the order NO3, NO2, NH4, PO4, THETA, PAR, with the
% four nutrients ln-transformed and in micromolar (hit-and-run sampling
% over the ECCO-Darwin convex hull, surrogateDarwin project; ln-space
% floor 1e-12 uM). The load options below invert the log (exp) and
% convert uM -> nM; see loadEnvSamples for the full contract.
%
% NOTE: the 500k-sample CSV and its master file are user data; both are
% gitignored (.gitignore). Generate the master where the data live
% (locally, or on sfront from the uploaded CSV).

%% Run config (defaults; override via the function arguments)
if nargin < 1 || isempty(csvPath)
    csvPath = 'data/envData/ECCODarwin_HullSampling/hitandrun_samples_6d.csv';
end
runTag = strcat('_v', datestr(now,'yyyymmdd'));
if nargin < 2 || isempty(outFile)
    outFile = fullfile('data','envData',['env_master' runTag '.mat']);
end
lambdaVec = 400:2:686; % nm; the canonical MSE grid

% Production CSV declaration: headerless, columns in file order, nutrients
% ln-transformed concentrations in uM. (The column order was verified
% against the generator's hull artifact, convex_hull_6d.pkl 'variables'.)
loadOpts.columnMap = {'NO3', 'NO2', 'NH4', 'PO4', 'T', 'PAR'};
loadOpts.logNutrients = 'ln';
loadOpts.nutrientUnits = 'uM';

%% Load samples
if ~isfile(csvPath)
    error('MSE:buildEnvMaster:noCsv', ...
        ['CSV not found: %s. Set csvPath in the header block above or pass ', ...
         'it as the first argument.'], csvPath);
end
[env, loadLog] = loadEnvSamples(csvPath, loadOpts);
fprintf('loadEnvSamples: %d row(s) kept, %d excluded, %d flagged\n', ...
    loadLog.nKept, loadLog.nExcluded, loadLog.nWarnings);
if isempty(env.SampleID)
    error('MSE:buildEnvMaster:noSamples','No samples left after NaN exclusion.');
end

%% Synthesize the downwelling spectrum (built once, here, at setup time)
nSamples = numel(env.SampleID);
t0 = tic;
[Ed, shape] = parEdFromPAR(env.PAR, lambdaVec);
fprintf('parEdFromPAR: %d x %d Ed matrix in %.1f s (%.1f MB on disk, v7)\n', ...
    size(Ed,1), size(Ed,2), toc(t0), nSamples*numel(lambdaVec)*8/1e6);
assert(max(abs(sum(Ed,2) - 3.6*env.PAR)) < 1e-9 * max(3.6*env.PAR), ...
    'MSE:buildEnvMaster:edSum', ...
    'sum(Ed,2) must equal PAR*3.6 to machine precision.');

%% Run configuration passed through to runMSE (mirrors BatchSetup.m)
FileNames = struct;
FileNames.orgDB_Path = 'data/db/orgDatabase.csv';
FileNames.TpDat_fileName = 'data/db/TpDat.csv';
FileNames.PhysOptPigOptConstraints_fileName = 'data/db/BOFConstraints.csv';
FileNames.PigDB_fileName = 'data/db/AbsorptionDatabase.csv';
FileNames.OGTDat_Path = 'data/db/OGTDat.csv';

Gridding = struct;
Gridding.lambdaVec = lambdaVec;
Gridding.bandwidth = median(diff(lambdaVec));

Options = struct;
Options.saveSolution = false;
Options.saveStrMod = false;
Options.maxIter_TpOpt = 1000;
Options.maxIter_physOpt = 1000;
Options.stepTol_TpOpt = 1e-8;
Options.fmax = 0.085;

%% Provenance
envMeta = struct;
envMeta.sourceCsv = csvPath;
envMeta.sourceCsvBytes = dir(csvPath).bytes;
envMeta.sourceCsvMDate = datestr(dir(csvPath).datenum, 'yyyy-mm-dd HH:MM:SS');
envMeta.nSamples = nSamples;
% Nutrient provenance: stored in nM after these conversions
envMeta.nutrientUnitsStored = 'nM';
envMeta.loadOpts = loadOpts;
envMeta.shapeSource = sprintf('IrrDat.mat station A13_02 @ 10 m (provisional)');
envMeta.shape = shape;
envMeta.lambdaVec = lambdaVec;
envMeta.dateBuilt = datestr(now, 'yyyy-mm-dd HH:MM:SS');
envMeta.runTag = runTag;
envMeta.matlabVersion = version; % MATLAB version string

%% Save
outDir = fileparts(outFile);
if ~isempty(outDir) && ~exist(outDir,'dir')
    mkdir(outDir);
end
% save requires workspace variables, so destructure env for it (the master
% contract is per-variable, matching mse_batch's load).
[SampleID, PAR, T, NH4, NO2, NO3, PO4] = deal(env.SampleID, env.PAR, env.T, ...
    env.NH4, env.NO2, env.NO3, env.PO4);
save(outFile, ...
    'SampleID','PAR','T','NH4','NO2','NO3','PO4','Ed','lambdaVec','shape', ...
    'FileNames','Gridding','Options','envMeta','loadLog');
fprintf('saved %s\n', outFile);
