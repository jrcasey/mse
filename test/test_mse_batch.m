%% test_mse_batch — Phase 1 tests for the mse_batch pipeline (local).
%
% Sections:
%   1. parEdFromPAR unit tests
%   2. loadEnvSamples unit tests (incl. the production ln/uM CSV format)
%   3. Build a small AMT13 env master (legacy spectrum) — the input to
%      localConfig / run_local
%   4. Regression (critical): serial mse_batch (nWorkers=1) vs direct
%      runMSE on identical inputs — field-by-field exact agreement
%   5. Idempotency: re-run the same chunk — zero recomputation
%   6. Failure path: NaN-T row in the master — catch path + failures.log
%   7. Smoke (doSmoke): serial run, 50 samples x 3 strains (AMT13
%      subset), then compile_aoba_solutions — zero missing
%   8. Real-data subset: first 50 rows of the production ECCO-Darwin CSV
%      (headerless, ln-space uM nutrients) -> master -> 10-worker run ->
%      compile; unit-conversion checked against the raw CSV numbers
%
% Run from the repo root:
%   matlab -batch "run('test/test_mse_batch.m')"
%
% Any assertion failure raises an error and aborts the run.

doSmoke = true; % set false to skip the smoke section (~40 min serial, ~4 min with a working 10-worker pool)
% Quick mode for short test/debug loops: MSE_TEST_QUICK=1 shrinks the two
% big smoke sections (50 -> 5 samples each); sections 1-6 are unchanged.
quickMode = ~isempty(getenv('MSE_TEST_QUICK'));

%% Self-locating checkout root
wp = mfilename('fullpath');
if isempty(wp)
    rootPath = pwd;
else
    rootPath = fileparts(fileparts(wp)); % test/ is one level below the root
end
cd(rootPath)
addpath(genpath(rootPath));

tmpDir = fullfile(tempdir, 'mse_batch_test');
if ~exist(tmpDir, 'dir'), mkdir(tmpDir); end

localTestDir = fullfile('data', 'output', 'local_test');
if ~exist(localTestDir, 'dir'), mkdir(localTestDir); end

%% ---------------------------------------------------------------
% 1. parEdFromPAR unit tests
%% ---------------------------------------------------------------
fprintf('=== 1. parEdFromPAR ===\n');
lambdaVec = 400:2:686;
PARtest = [382.5; 148.2; 1.0];
[Ed, shape] = parEdFromPAR(PARtest, lambdaVec);
assert(isequal(size(Ed), [3, 144]), 'Ed must be N x 144');
assert(abs(sum(shape) - 1) < 1e-12, 'sum(shape) must be 1');
assert(max(abs(sum(Ed, 2) - 3.6 * PARtest)) < 1e-9 * max(3.6 * PARtest), ...
    'sum(Ed,2) must equal PAR*3.6 to machine precision');
assert(all(isfinite(Ed(:))), 'Ed must be finite');
assert(all(Ed(:) >= 0), 'Ed must be non-negative');
assert(max(abs(Ed(2, :) - Ed(1, :) * (PARtest(2) / PARtest(1)))) < 1e-12 * max(abs(Ed(1, :))), ...
    'rows must scale linearly with PAR');

% resampling to a non-canonical grid
[Ed2, shape2] = parEdFromPAR(PARtest, 400:4:686);
assert(isequal(size(Ed2), [3, 72]), 'Ed2 must be N x 72');
assert(abs(sum(shape2) - 1) < 1e-12, 'sum(shape2) must be 1 after resampling');
assert(max(abs(sum(Ed2, 2) - 3.6 * PARtest)) < 1e-9 * max(3.6 * PARtest), ...
    'sum(Ed2,2) must equal PAR*3.6');
assert(all(isfinite(Ed2(:))) && all(Ed2(:) >= 0), 'Ed2 must be finite, non-negative');

% spot-check the shape against the raw HyperPro profile
S = load('data/envData/IrrDat.mat');
IrrDat = S.IrrDat;
stInd = find(cellfun(@(x) strcmp(x, 'A13_02'), IrrDat.Station), 1);
row = IrrDat.Data{stInd}(find(IrrDat.Depth == 10), :);
valid = ~isnan(row);
pRaw = interp1(IrrDat.Lambda(valid), row(valid), lambdaVec, 'linear', 'extrap');
pRaw = max(pRaw, 0);
shapeRaw = pRaw / sum(pRaw);
assert(max(abs(shape - shapeRaw)) < 1e-12, 'shape must match the raw profile (edge-extrapolated, normalized)');
fprintf('pass: shape matches A13_02 @ 10 m; Ed unit convention holds\n');

%% ---------------------------------------------------------------
% 2. loadEnvSamples unit tests
%% ---------------------------------------------------------------
fprintf('=== 2. loadEnvSamples ===\n');

% with header, one NaN row excluded
csv1 = fullfile(tmpDir, 't1.csv');
fid = fopen(csv1, 'w');
fprintf(fid, 'SampleID,PAR,T,NH4,NO2,NO3,PO4\n');
fprintf(fid, 'S000001,382.5,24.1,1.2,0.35,12.4,2.8\n');
fprintf(fid, 'S000002,148.2,NaN,2.1,0.41,15.9,3.1\n');
fprintf(fid, 'S000003,55.0,18.9,0.9,0.20,8.7,1.9\n');
fclose(fid);
[env1, log1] = loadEnvSamples(csv1);
assert(numel(env1.SampleID) == 2, 't1: NaN row must be excluded');
assert(isequal(env1.SampleID, {'S000001', 'S000003'}'), 't1: kept SampleIDs wrong');
assert(numel(log1.excluded) == 1 && strcmp(log1.excluded{1}, 'S000002'), 't1: excluded SampleID wrong');
% output contract: nutrients in nM (the CSV gave uM, default conversion)
assert(abs(env1.PAR(1) - 382.5) < 1e-12, 't1: PAR wrong');
assert(abs(env1.NO3(2) - 8700) < 1e-9, 't1: NO3 must be in nM (8.7 uM -> 8700 nM)');
assert(abs(env1.NH4(1) - 1200) < 1e-9, 't1: NH4 must be in nM (1.2 uM -> 1200 nM)');

% without header, 6 columns -> generated SampleIDs (explicit column map,
% non-production order)
csv2 = fullfile(tmpDir, 't2.csv');
fid = fopen(csv2, 'w');
fprintf(fid, '382.5,24.1,1.2,0.35,12.4,2.8\n');
fprintf(fid, '148.2,23.9,2.1,0.41,15.9,3.1\n');
fclose(fid);
[env2, log2] = loadEnvSamples(csv2, struct('columnMap', {'PAR', 'T', 'NH4', 'NO2', 'NO3', 'PO4'}));
assert(numel(env2.SampleID) == 2, 't2: row count wrong');
assert(strcmp(env2.SampleID{1}, 'S000001') && strcmp(env2.SampleID{2}, 'S000002'), 't2: generated SampleIDs wrong');
assert(abs(env2.T(2) - 23.9) < 1e-12, 't2: column mapping wrong');
assert(abs(env2.PAR(1) - 382.5) < 1e-12, 't2: PAR mapping wrong');

% flags are warnings, not exclusions (T out of range, negative nutrient, PAR<=0)
csv3 = fullfile(tmpDir, 't3.csv');
fid = fopen(csv3, 'w');
fprintf(fid, 'SampleID,PAR,T,NH4,NO2,NO3,PO4\n');
fprintf(fid, 'A,10.0,40.0,1.0,0.1,5.0,1.0\n');  % T out of range
fprintf(fid, 'B,10.0,20.0,-1.0,0.1,5.0,1.0\n'); % negative NH4
fprintf(fid, 'C,0.0,20.0,1.0,0.1,5.0,1.0\n');   % PAR <= 0
fprintf(fid, 'D,10.0,20.0,1.0,0.1,5.0,1.0\n');  % clean
fclose(fid);
[env3, log3] = loadEnvSamples(csv3);
assert(numel(env3.SampleID) == 4, 't3: flagged rows must be kept');
assert(numel(log3.warnings) == 3, 't3: expected 3 flags, got %d', numel(log3.warnings));

% origin column is optional
csv4 = fullfile(tmpDir, 't4.csv');
fid = fopen(csv4, 'w');
fprintf(fid, 'SampleID,PAR,T,NH4,NO2,NO3,PO4,origin\n');
fprintf(fid, 'S1,382.5,24.1,1.2,0.35,12.4,2.8,observed\n');
fprintf(fid, 'S2,148.2,23.9,2.1,0.41,15.9,3.1,synthetic\n');
fclose(fid);
[env4, ~] = loadEnvSamples(csv4);
assert(strcmp(env4.origin{2}, 'synthetic'), 't4: origin column not parsed');

% 7 numeric columns without header must be rejected
csv5 = fullfile(tmpDir, 't5.csv');
fid = fopen(csv5, 'w');
fprintf(fid, '1,2,3,4,5,6,7\n');
fclose(fid);
flagged = false;
try
    loadEnvSamples(csv5);
catch
    flagged = true;
end
assert(flagged, 't5: 7-column headerless CSV must be rejected');

% production format: headerless NO3,NO2,NH4,PO4,T,PAR, nutrients ln(uM).
% ln(1)=0, ln(0.5)=-0.6931471805599453, ln(2)=0.6931471805599453,
% ln(0.1)=-2.302585092994046 (full precision so exp() round-trips)
csv6 = fullfile(tmpDir, 't6.csv');
fid = fopen(csv6, 'w');
fprintf(fid, '0,-0.6931471805599453,0.6931471805599453,-2.302585092994046,20,150\n');
fprintf(fid, '-6.907755278982137,0,-2.302585092994046,0,15,25\n');
fclose(fid);
[env6, ~] = loadEnvSamples(csv6, ...
    struct('logNutrients', 'ln', 'nutrientUnits', 'uM'));
% default columnMap is the production layout (NO3 first, PAR last)
assert(abs(env6.NO3(1) - 1000) < 1e-9, 't6: NO3 ln(1 uM) must be 1000 nM');
assert(abs(env6.NO2(1) - 500) < 1e-9, 't6: NO2 ln(0.5 uM) must be 500 nM');
assert(abs(env6.NH4(1) - 2000) < 1e-9, 't6: NH4 ln(2 uM) must be 2000 nM');
assert(abs(env6.PO4(1) - 100) < 1e-9, 't6: PO4 ln(0.1 uM) must be 100 nM');
assert(abs(env6.T(1) - 20) < 1e-12 && abs(env6.PAR(1) - 150) < 1e-12, ...
    't6: T/PAR must pass through unchanged');
assert(abs(env6.NO3(2) - 1) < 1e-9, 't6: NO3 ln(1e-3 uM) must be 1 nM');

% log10 variant (10^x, not exp)
csv7 = fullfile(tmpDir, 't7.csv');
fid = fopen(csv7, 'w');
fprintf(fid, '0,-1,-2,-3,20,150\n');
fclose(fid);
[env7, ~] = loadEnvSamples(csv7, ...
    struct('logNutrients', 'log10', 'nutrientUnits', 'uM'));
assert(abs(env7.NO3(1) - 1000) < 1e-9, 't7: log10(0) uM must be 1000 nM');
assert(abs(env7.NO2(1) - 100) < 1e-9, 't7: log10(-1) uM must be 100 nM');
assert(abs(env7.NH4(1) - 10) < 1e-9, 't7: log10(-2) uM must be 10 nM');
assert(abs(env7.PO4(1) - 1) < 1e-9, 't7: log10(-3) uM must be 1 nM');

% bad columnMaps must be rejected (duplicate, unknown name, length)
csv8 = fullfile(tmpDir, 't8.csv');
fid = fopen(csv8, 'w');
fprintf(fid, '1,2,3,4,5,6\n');
fclose(fid);
badOpts = { ...
    struct('columnMap', {'NO3', 'NO3', 'NH4', 'PO4', 'T', 'PAR'}), ...
    struct('columnMap', {'NO3', 'NO2', 'NH4', 'PO4', 'T', 'OXY'}), ...
    struct('columnMap', {'NO3', 'NO2', 'NH4'}), ...
    struct('logNutrients', 'log2')};
for k = 1:numel(badOpts)
    flagged = false;
    try
        loadEnvSamples(csv8, badOpts{k});
    catch
        flagged = true;
    end
    assert(flagged, 't8: bad opts case %d must be rejected', k);
end
fprintf('pass: header/no-header, NaN exclusion, flagging, origin, layout errors,\n');
fprintf('       ln/log10 uM->nM conversion, column map, bad-opts rejection\n');

%% ---------------------------------------------------------------
% 3. Build a small AMT13 env master (legacy spectrum)
%% ---------------------------------------------------------------
fprintf('=== 3. AMT13 env master ===\n');
G = load('data/output/Gridding.mat', 'Gridding').Gridding;
C = load('data/output/CruiseData.mat', 'CruiseData').CruiseData;
FileNames = load('data/output/FileNames.mat', 'FileNames').FileNames;
Gridding = G;
Options = load('data/output/Options.mat', 'Options').Options;
lambdaVec = Gridding.lambdaVec;

master = buildAmT13Master(C, G, [2 5; 8 12], 'AMT13 gridded (test subset, legacy spectrum)');
% Expand the contract variables into the workspace for save()
[SampleID, PAR, T, NH4, NO2, NO3, PO4, Ed, lambdaVec] = deal( ...
    master.SampleID, master.PAR, master.T, master.NH4, master.NO2, master.NO3, ...
    master.PO4, master.Ed, master.lambdaVec);
envMeta = master.envMeta;
envMasterLocal = fullfile(rootPath, localTestDir, 'env_master_local.mat');
save(envMasterLocal, 'SampleID', 'PAR', 'T', 'NH4', 'NO2', 'NO3', 'PO4', ...
    'Ed', 'lambdaVec', 'FileNames', 'Gridding', 'Options', 'envMeta');
fprintf('saved %s (%d samples)\n', localTestDir, numel(master.SampleID));

%% ---------------------------------------------------------------
% 4. Regression: serial mse_batch vs direct runMSE (exact agreement)
%% ---------------------------------------------------------------
fprintf('=== 4. Regression (serial mse_batch vs direct runMSE) ===\n');
nMaster = numel(master.SampleID);
pts = [2 5; 8 12];
cfg = localConfig(1);
assert(endsWith(cfg.envFile, 'env_master_local.mat'), ...
    'localConfig envFile must point at the test master');
cfg.nWorkers = 1;
cfg.nSamplesPerChunk = nMaster;
cfg.strSubset = [2, 9]; % AS9601, NATL2A
cfg.outRoot = [localTestDir filesep 'regress'];
clearTestDir(fullfile(rootPath, cfg.outRoot));

mse_batch(cfg);

% Reference: direct runMSE with the legacy envDat builder, identical inputs
for j = 1:numel(cfg.strSubset)
    strIdx = cfg.strSubset(j);
    strName = G.strNameVec{strIdx};
    modJ = load(fullfile(rootPath, cfg.modelDir, [strName '.mat']), 'mod').mod;
    for i = 1:nMaster
        globalIdx = (strIdx - 1) * nMaster + i;
        outFile = fullfile(rootPath, cfg.outRoot, 'Solution', '1', sprintf('Solution_%d.mat', globalIdx));
        assert(isfile(outFile), 'missing Solution file for globalIdx %d', globalIdx);
        got = load(outFile, 'Solution').Solution;

        envDatRef = getEnvVars(C, pts(i, 1), pts(i, 2));
        refSol = runMSE(modJ, envDatRef, FileNames, Gridding, Options);

        % Coordinates stored in the file must match
        assert(strcmp(got.strName, strName), 'strName mismatch');
        assert(strcmp(got.sampleID, master.SampleID{i}), 'sampleID mismatch');
        assert(isequal(got.sampleIdx, i), 'sampleIdx mismatch');

        % Field-by-field exact agreement on all result fields except
        % runtime. runMSE NaNs the outputs of zero-growth grid points, so
        % use NaN-aware equality (isequal(NaN, NaN) is false).
        fNames = setdiff(fieldnames(got), {'runtime', 'strName', 'sampleID', 'sampleIdx'});
        for k = 1:numel(fNames)
            f = fNames{k};
            assert(nanEq(got.(f), refSol.(f)), ...
                'field mismatch: %s (strain %s, sample %d)', f, strName, i);
        end
    end
end
fprintf('pass: %d grid points, all result fields match exactly\n', numel(cfg.strSubset) * nMaster);

%% ---------------------------------------------------------------
% 5. Idempotency: re-run -> zero recomputation
%% ---------------------------------------------------------------
fprintf('=== 5. Idempotency ===\n');
solDir = fullfile(rootPath, cfg.outRoot, 'Solution', '1');
files1 = dir(fullfile(solDir, 'Solution_*.mat'));
mtimes1 = [files1.datenum]';
mse_batch(cfg);
files2 = dir(fullfile(solDir, 'Solution_*.mat'));
mtimes2 = [files2.datenum]';
assert(numel(files1) == numel(files2), 'file count changed after re-run');
assert(all(mtimes1 == mtimes2), 'files were rewritten on re-run (expected skips)');
fprintf('pass: %d files untouched on re-run\n', numel(files1));

%% ---------------------------------------------------------------
% 6. Failure path: NaN-T row -> catch path + failures.log
%% ---------------------------------------------------------------
fprintf('=== 6. Failure path ===\n');
T = master.T;
T(2) = NaN; % corrupt sample 2
envMeta = masterEnvMeta('AMT13 gridded (test subset, NaN-T row)', numel(master.SampleID));
envMasterBad = fullfile(rootPath, localTestDir, 'env_master_badrow.mat');
save(envMasterBad, 'SampleID', 'PAR', 'T', 'NH4', 'NO2', 'NO3', 'PO4', ...
    'Ed', 'lambdaVec', 'FileNames', 'Gridding', 'Options', 'envMeta');

cfgFail = cfg;
cfgFail.envFile = envMasterBad;
cfgFail.outRoot = [localTestDir filesep 'failtest'];
clearTestDir(fullfile(rootPath, cfgFail.outRoot));
failures = mse_batch(cfgFail);

failSolDir = fullfile(rootPath, cfgFail.outRoot, 'Solution', '1');
failLog = fullfile(failSolDir, 'failures.log');
filesBad = dir(fullfile(failSolDir, 'Solution_*.mat'));
% sample 1 (rows for both strains) must be present; sample 2 must be absent
nGood = 0; nBad = 0;
for f = 1:numel(filesBad)
    globalIdx = str2double(filesBad(f).name(10:end - 4));
    sampleIdx = mod(globalIdx - 1, nMaster) + 1;
    if sampleIdx == 1, nGood = nGood + 1; else, nBad = nBad + 1; end
end
assert(nGood == 2, 'expected 2 good files, got %d', nGood);
assert(nBad == 0, 'expected no files for the bad sample, got %d', nBad);
assert(isfile(failLog), 'failures.log must exist');
% Verify from mse_batch's returned failure lines instead of reading the
% log back in-process: on local R2025b U1 (macOS ARM64), an fgetl read of
% a just-written text file triggers a runtime file-I/O memory runaway
% (uniform ~3 MB region allocation until OOM-kill). See the execution
% record in aoba_s_deployment_plan.md (probe14 minimal repro).
nLogged = 0;
for ln = 1:numel(failures)
    parts = strsplit(failures{ln}, char(9));
    idx = str2double(parts{1});
    sampleIdx = mod(idx - 1, nMaster) + 1;
    if sampleIdx == 2
        nLogged = nLogged + 1;
        assert(~isempty(regexp(parts{2}, '\S+')), 'failure message must be non-empty');
    end
end
assert(nLogged == 2, 'expected 2 logged failures, got %d', nLogged);
fprintf('pass: bad sample skipped, %d failure(s) logged with messages\n', nLogged);

%% ---------------------------------------------------------------
% 7. Smoke: 10 workers, 50 samples x 3 strains, then compile
%% ---------------------------------------------------------------
if doSmoke
    fprintf('=== 7. Smoke (serial, 50 x 3) ===\n');
    nSmoke = 50;
    if quickMode, nSmoke = 5; end
    smokePts = zeros(nSmoke, 2);
    for i = 1:nSmoke
        smokePts(i, 1) = mod(i - 1, G.nStations) + 1;
        smokePts(i, 2) = mod(i - 1, G.nZ) + 1;
    end
    smokeMaster = buildAmT13Master(C, G, smokePts, 'AMT13 gridded (smoke subset, legacy spectrum)');
    [SampleID, PAR, T, NH4, NO2, NO3, PO4, Ed, lambdaVec] = deal( ...
        smokeMaster.SampleID, smokeMaster.PAR, smokeMaster.T, smokeMaster.NH4, smokeMaster.NO2, ...
        smokeMaster.NO3, smokeMaster.PO4, smokeMaster.Ed, smokeMaster.lambdaVec);
    envMeta = smokeMaster.envMeta;
    envMasterSmoke = fullfile(rootPath, localTestDir, 'env_master_smoke.mat');
    save(envMasterSmoke, 'SampleID', 'PAR', 'T', 'NH4', 'NO2', 'NO3', 'PO4', ...
        'Ed', 'lambdaVec', 'FileNames', 'Gridding', 'Options', 'envMeta');

    cfgSmoke = localConfig(1);
    cfgSmoke.nWorkers = 1; % the suite stays serial (build-independent); local
                           % parfor is canaried separately (test/pct_canary.m
                           % MODE=ab, green on R2026b 20261221) and on AOBA-S by
                           % the Phase 0 canary
    cfgSmoke.envFile = envMasterSmoke;
    cfgSmoke.nSamplesPerChunk = nSmoke;
    cfgSmoke.strSubset = [2, 9, 10]; % 3 strains
    cfgSmoke.outRoot = [localTestDir filesep 'smoke'];
    clearTestDir(fullfile(rootPath, cfgSmoke.outRoot));

    mse_batch(cfgSmoke);

    % Compile and check the missing set (over the strain subset)
    solRoot = [localTestDir filesep 'smoke'];
    [FS, missing] = compile_aoba_solutions(fullfile(rootPath, solRoot), envMasterSmoke, ...
        struct('nWorkers', 1, 'memLimitGB', 8, 'strSubset', cfgSmoke.strSubset));
    nExpected = numel(cfgSmoke.strSubset) * nSmoke;
    assert(missing.nFound == nExpected, 'expected %d found, got %d', nExpected, missing.nFound);
    assert(numel(missing.missingIdx) == 0, 'expected zero missing, got %d', numel(missing.missingIdx));

    % Spot-check one value against a direct runMSE call
    strIdx = cfgSmoke.strSubset(1);
    strName = G.strNameVec{strIdx};
    modJ = load(fullfile(rootPath, cfgSmoke.modelDir, [strName '.mat']), 'mod').mod;
    envDatRef = getEnvVars(C, smokePts(3, 1), smokePts(3, 2));
    refSol = runMSE(modJ, envDatRef, FileNames, Gridding, Options);
    assert(isequal(FS.(strName).Growth(3), refSol.Growth), ...
        'compiled growth != direct runMSE growth (strain %s, sample 3)', strName);
    assert(isfile(fullfile(rootPath, solRoot, ['FullSolution_' strName '.mat'])), ...
        'per-strain FullSolution file must be saved');
    fprintf('pass: %d files compiled, zero missing, spot-check matches\n', missing.nFound);
else
    fprintf('=== 7. Smoke: skipped (doSmoke=false) ===\n');
end

%% ---------------------------------------------------------------
% 8. Real-data subset: first 50 rows of the production ECCO-Darwin CSV
%% ---------------------------------------------------------------
fprintf('=== 8. Real-data subset (ECCO-Darwin 6D hull, ln uM) ===\n');
realCsv = fullfile('data', 'envData', 'ECCODarwin_HullSampling', 'hitandrun_samples_6d.csv');
if ~isfile(realCsv)
    warning('MSE:test:skipReal', 'Production CSV not found at %s; skipping section 8.', realCsv);
else
    nReal = 50;
    if quickMode, nReal = 5; end
    realSub = fullfile(tmpDir, 'real50.csv');
    % readlines, not fgetl: the section-6 mse_batch above append-writes
    % failures.log in this same process; on local R2025b U1 (macOS ARM64)
    % any later fgetl triggers a runtime file-I/O memory runaway. See
    % aoba_s_deployment_plan.md execution record (probe14/15/16/17).
    % (The production CSV has no header: every line is a data row.)
    allLines = readlines(realCsv);
    assert(numel(allLines) >= nReal, 'production CSV shorter than expected');
    lines = allLines(1:nReal);
    fid = fopen(realSub, 'w');
    for i = 1:nReal
        fprintf(fid, '%s\n', lines{i});
    end
    fclose(fid);

    % Production CSV declaration (mirrors buildEnvMaster.m)
    loadOpts.columnMap = {'NO3', 'NO2', 'NH4', 'PO4', 'T', 'PAR'};
    loadOpts.logNutrients = 'ln';
    loadOpts.nutrientUnits = 'uM';
    [envR, logR] = loadEnvSamples(realSub, loadOpts);
    assert(logR.nKept == nReal && logR.nExcluded == 0, ...
        'real50: expected %d kept rows, got %d', nReal, logR.nKept);

    % Unit-conversion check against the raw CSV numbers:
    % nM = exp(ln_uM) * 1000; T and PAR pass through unchanged.
    raw = readmatrix(realSub);
    assert(norm(envR.NO3 - exp(raw(:, 1)) * 1000) < 1e-6 * norm(exp(raw(:, 1)) * 1000), ...
        'real50: NO3 must be exp(col1) uM -> nM');
    assert(norm(envR.NO2 - exp(raw(:, 2)) * 1000) < 1e-6 * norm(exp(raw(:, 2)) * 1000), ...
        'real50: NO2 must be exp(col2) uM -> nM');
    assert(norm(envR.NH4 - exp(raw(:, 3)) * 1000) < 1e-6 * norm(exp(raw(:, 3)) * 1000), ...
        'real50: NH4 must be exp(col3) uM -> nM');
    assert(norm(envR.PO4 - exp(raw(:, 4)) * 1000) < 1e-6 * norm(exp(raw(:, 4)) * 1000), ...
        'real50: PO4 must be exp(col4) uM -> nM');
    assert(norm(envR.T - raw(:, 5)) < 1e-9, 'real50: T must pass through unchanged');
    assert(norm(envR.PAR - raw(:, 6)) < 1e-9, 'real50: PAR must pass through unchanged');
    assert(all(envR.NO3 > 0) && all(envR.NO2 > 0) && all(envR.NH4 > 0) && all(envR.PO4 > 0), ...
        'real50: unlogged nutrients must be positive');
    fprintf('real50 units: NO3 [%.3g, %.3g] nM, NO2 [%.3g, %.3g] nM, NH4 [%.3g, %.3g] nM, PO4 [%.3g, %.3g] nM, T [%.2f, %.2f] C, PAR [%.1f, %.1f]\n', ...
        min(envR.NO3), max(envR.NO3), min(envR.NO2), max(envR.NO2), ...
        min(envR.NH4), max(envR.NH4), min(envR.PO4), max(envR.PO4), ...
        min(envR.T), max(envR.T), min(envR.PAR), max(envR.PAR));

    % Build the subset master (synthesized spectrum, nM nutrients)
    realLam = 400:2:686;
    [EdR, ~] = parEdFromPAR(envR.PAR, realLam);
    masterR = struct;
    masterR.SampleID = envR.SampleID;
    masterR.PAR = envR.PAR;
    masterR.T = envR.T;
    masterR.NH4 = envR.NH4;
    masterR.NO2 = envR.NO2;
    masterR.NO3 = envR.NO3;
    masterR.PO4 = envR.PO4;
    masterR.Ed = EdR;
    masterR.lambdaVec = realLam;
    masterR.envMeta = masterEnvMeta('ECCO-Darwin 6D hull, first 50 rows (ln uM -> nM)', nReal);
    envMasterReal = fullfile(rootPath, localTestDir, 'env_master_real50.mat');
    [SampleID, PAR, T, NH4, NO2, NO3, PO4, Ed, lambdaVec] = deal( ...
        masterR.SampleID, masterR.PAR, masterR.T, masterR.NH4, masterR.NO2, ...
        masterR.NO3, masterR.PO4, masterR.Ed, masterR.lambdaVec);
    envMeta = masterR.envMeta;
    save(envMasterReal, 'SampleID', 'PAR', 'T', 'NH4', 'NO2', 'NO3', 'PO4', ...
        'Ed', 'lambdaVec', 'FileNames', 'Gridding', 'Options', 'envMeta');

    % Serial run, 3 strains (the suite stays serial regardless of build; the
    % parfor path is canaried by test/pct_canary.m and on AOBA-S by the
    % Phase 0 canary)
    cfgReal = localConfig(1);
    cfgReal.nWorkers = 1;
    cfgReal.envFile = envMasterReal;
    cfgReal.nSamplesPerChunk = nReal;
    cfgReal.strSubset = [2, 9, 10];
    cfgReal.outRoot = [localTestDir filesep 'real50'];
    clearTestDir(fullfile(rootPath, cfgReal.outRoot));
    mse_batch(cfgReal);

    % Compile; found + logged failures must account for every grid point
    [FS, missing] = compile_aoba_solutions(fullfile(rootPath, cfgReal.outRoot), cfgReal.envFile, ...
        struct('nWorkers', 1, 'memLimitGB', 8, 'strSubset', cfgReal.strSubset));
    nExp = numel(cfgReal.strSubset) * nReal;
    nLogged = numel(unique(missing.failIdx));
    assert(missing.nFound + nLogged == nExp, ...
        'real50: found (%d) + logged (%d) must equal expected %d', missing.nFound, nLogged, nExp);
    assert(numel(missing.missingNotInFail) == 0, ...
        'real50: %d missing index(es) have no failure log entry', ...
        numel(missing.missingNotInFail));
    strName0 = G.strNameVec{cfgReal.strSubset(1)};
    nGrow = sum(~isnan(FS.(strName0).Growth));
    fprintf('pass: %d found, %d logged failure(s), %d non-NaN growth of %d\n', ...
        missing.nFound, nLogged, nGrow, nReal);
end

fprintf('\nAll mse_batch Phase 1 tests passed.\n');

%% --------------------------------------------------------------------
function master = buildAmT13Master(C, G, pts, sourceDesc)
% Build an env-master struct from AMT13 (station, depth) points using the
% legacy HyperPro spectrum (the Phase 1 regression input).
n = size(pts, 1);
SampleID = cell(n, 1);
PAR = zeros(n, 1); T = zeros(n, 1);
NH4 = zeros(n, 1); NO2 = zeros(n, 1); NO3 = zeros(n, 1); PO4 = zeros(n, 1);
Ed = zeros(n, numel(G.lambdaVec));
for i = 1:n
    envDat = getEnvVars(C, pts(i, 1), pts(i, 2));
    Ed(i, :) = envDat.Ed;
    PAR(i) = sum(Ed(i, :)) / 3.6; % mmol m-2 h-1 -> umol m-2 s-1
    T(i) = envDat.T;
    NH4(i) = envDat.Ammonia;
    NO2(i) = envDat.Nitrite;
    NO3(i) = envDat.Nitrate;
    PO4(i) = envDat.Orthophosphate;
    SampleID{i} = sprintf('%s_%dm', G.stationsVec{pts(i, 1)}, G.depthVec(pts(i, 2)));
end
master.SampleID = SampleID;
master.PAR = PAR;
master.T = T;
master.NH4 = NH4;
master.NO2 = NO2;
master.NO3 = NO3;
master.PO4 = PO4;
master.Ed = Ed;
master.lambdaVec = G.lambdaVec;
master.envMeta = masterEnvMeta(sourceDesc, n);
end

%% --------------------------------------------------------------------
function envMeta = masterEnvMeta(sourceDesc, nSamples)
envMeta = struct;
envMeta.sourceCsv = sourceDesc;
envMeta.nSamples = nSamples;
envMeta.shapeSource = 'not used (legacy Ed)';
envMeta.shape = zeros(1, 144);
envMeta.lambdaVec = 400:2:686;
envMeta.dateBuilt = datestr(now, 'yyyy-mm-dd HH:MM:SS');
envMeta.runTag = '_test';
end

%% --------------------------------------------------------------------
function clearTestDir(p)
% Recursively remove the contents of p (created as needed).
if ~exist(p, 'dir')
    return;
end
entries = dir(p);
nEnt = size(entries, 1);
for k = 3:nEnt % skip . and .. (1:numel form: safe over empty on R2025b)
    f = entries(k);
    full = fullfile(p, f.name);
    if f.isdir
        rmdir(full, 's');
    else
        delete(full);
    end
end
end

%% --------------------------------------------------------------------
function tf = nanEq(a, b)
% Element-wise equality that treats matching NaNs as equal (isequal
% treats NaN ~= NaN; runMSE NaNs the outputs of zero-growth points).
if ~isequal(size(a), size(b))
    tf = false;
    return;
end
if isempty(a)
    tf = true;
    return;
end
if isnumeric(a) && isnumeric(b)
    af = a(:);
    bf = b(:);
    tf = all(af == bf | (isnan(af) & isnan(bf)));
else
    tf = isequal(a, b);
end
end

