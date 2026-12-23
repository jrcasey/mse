% PCT_CANARY - Verify local-PCT health on the current MATLAB build.
%
%   matlab -batch "MODE='<mode>'; run('test/pct_canary.m')"
%
% Modes:
%   emptyfor    - empty-for mis-execution (R2025b U1 quirk: body ran once)
%   saveparfor  - save() in a parfor body (R2025b U1: spurious transparency
%                 violation on every parfor with a save in the body)
%   parenassign - paren-indexed char->cell assignment C(i) = 'text'
%                 (R2025b U1: "Conversion to cell from char is not possible")
%   assignin    - assignin('local',...) + whos('base') (both broken on
%                 R2025b U1: unknown option / 0x1 result)
%   scale       - parpool('local',10) comes up; trivial parfor works
%   ab          - production-shape canary: mse_batch serial vs parfor(2) on
%                 8 real CSV rows x 2 strains, outputs diffed field-by-field
%                 (NaN-aware), then compile_aoba_solutions with nWorkers=2
%                 (exercises its parfor)
%
% Each mode prints PMARK lines to stdout and appends them to
% /tmp/pct_canary_markers.log. The last marker that fired names the op a
% failing mode died in. This file is the local twin of the Phase 0 AOBA-S
% canary probe list (aoba_s_deployment_plan.md).
%
% 20261221 John R. Casey

% Repo root = parent of the test/ directory this script lives in
% (portable across checkouts: local + AOBA-S sfront).
rootPath = fileparts(fileparts(mfilename('fullpath')));
cd(rootPath);
addpath(genpath(rootPath));
if ~exist('MODE','var') || isempty(MODE), MODE = 'emptyfor'; end
mk(sprintf('CANARY_START mode=%s matlab=%s', MODE, version));

switch MODE

    case 'emptyfor'
        n1 = countFor_1to0();
        n2 = countFor_findEmpty();
        assert(n1 == 0, 'for k = 1:0 mis-executed %d time(s) (R2025b quirk present)', n1);
        assert(n2 == 0, 'for k = find(empty) mis-executed %d time(s) (R2025b quirk present)', n2);
        mk('EMPTYFOR_OK');

    case 'saveparfor'
        d = [tempname '_pctsave'];
        mkdir(d);
        runSaveParfor(d);
        f = dir(fullfile(d, 'p_*.mat'));
        assert(numel(f) >= 2, ...
            ['expected >=2 worker files after a parfor with save in the body, ' ...
             'got %d (check markers for a transparency violation)'], numel(f));
        mk(sprintf('SAVEPARFOR_OK files=%d', numel(f)));
        delete(d, 's');

    case 'parenassign'
        C = cell(1, 3);
        C(2) = 'text';
        assert(strcmp(C{2}, 'text'), 'paren char->cell assign stored the wrong value');
        c2 = parenProbe();
        assert(strcmp(c2, 'again'), 'paren char->cell assign failed in function context');
        mk('PAREN_ASSIGN_OK');

    case 'assignin'
        assignin('local', 'canaryVar', 42);
        assert(canaryVar == 42, 'assignin(local) did not create the variable');
        w = whos('base');
        assert(~isempty(w), 'whos(base) returned empty (R2025b quirk present)');
        nm = {w.name};
        assert(ismember('MODE', nm), 'whos(base) does not list the known base var MODE');
        mk(sprintf('ASSIGNIN_OK whos_base_nvars=%d', numel(w)));

    case 'scale'
        pool = parpool('local', 10);
        nW = pool.NumWorkers;
        x = zeros(1, 100);
        parfor k = 1:100
            x(k) = k^2;
        end
        assert(isequal(x, (1:100).^2), 'trivial parfor produced wrong values');
        delete(pool);
        mk(sprintf('SCALE_OK workers=%d', nW));

    case 'ab'
        abCanary();

    otherwise
        error('MSE:pctCanary:badMode','Unknown MODE: %s', MODE);
end

pause(5);
fprintf('PCT_CANARY_%s_DONE\n', upper(MODE));

%% ------------------------------------------------------------------------
function abCanary()
% Production-shape canary: 8 rows of the real CSV x 2 strains, run serially
% and with a 2-worker parfor, diffed field-by-field.
% (Local functions cannot see script-level variables, so rootPath is
% re-derived here; the script cd()'d into it at start.)
rootPath = pwd;
src = 'data/envData/ECCODarwin_HullSampling/hitandrun_samples_6d.csv';
assert(isfile(src), 'production CSV missing at %s', src);
nRows = 8;
lines = readlines(src);
assert(numel(lines) >= nRows, 'CSV shorter than expected');
d = [tempname '_ab'];
mkdir(d);
tmpCsv = fullfile(d, 'canary8.csv');
fid = fopen(tmpCsv, 'w');
for i = 1:nRows
    fprintf(fid, '%s\n', lines{i});
end
fclose(fid);
masterFile = fullfile(d, 'canary_master.mat');
mk('AB_MASTER_PRE');
% buildEnvMaster is a script, and R2026b rejects calling a script with
% arguments from a function ("Execution of script ... as a function is
% not supported"). Mirror its core here via the same production functions
% and load options (the script itself is exercised by the normal setup
% flow, not by the canary).
loadOpts.columnMap = {'NO3', 'NO2', 'NH4', 'PO4', 'T', 'PAR'};
loadOpts.logNutrients = 'ln';
loadOpts.nutrientUnits = 'uM';
[env, loadLog] = loadEnvSamples(tmpCsv, loadOpts);
assert(loadLog.nKept == nRows, ...
    'canary CSV: expected %d rows kept, got %d (excluded: %d)', ...
    nRows, loadLog.nKept, loadLog.nExcluded);
lambdaVec = 400:2:686; % canonical MSE grid (mirrors buildEnvMaster)
[Ed, shape] = parEdFromPAR(env.PAR, lambdaVec);
assert(max(abs(sum(Ed, 2) - 3.6 * env.PAR)) < 1e-9 * max(3.6 * env.PAR), ...
    'canary Ed synthesis failed the PAR*3.6 invariant');
FileNames.orgDB_Path = 'data/db/orgDatabase.csv';
FileNames.TpDat_fileName = 'data/db/TpDat.csv';
FileNames.PhysOptPigOptConstraints_fileName = 'data/db/BOFConstraints.csv';
FileNames.PigDB_fileName = 'data/db/AbsorptionDatabase.csv';
FileNames.OGTDat_Path = 'data/db/OGTDat.csv';
Gridding.lambdaVec = lambdaVec;
Gridding.bandwidth = median(diff(lambdaVec));
Options.saveSolution = false;
Options.saveStrMod = false;
Options.maxIter_TpOpt = 1000;
Options.maxIter_physOpt = 1000;
Options.stepTol_TpOpt = 1e-8; % getTpOptLP requires it (mirrors buildEnvMaster)
Options.fmax = 0.085;
% save needs workspace variables (the suite's deal pattern; the master
% contract is per-variable, matching mse_batch's load).
[SampleID, PAR, T, NH4, NO2, NO3, PO4] = deal(env.SampleID, env.PAR, env.T, ...
    env.NH4, env.NO2, env.NO3, env.PO4);
save(masterFile, 'SampleID', 'PAR', 'T', 'NH4', 'NO2', 'NO3', 'PO4', ...
    'Ed', 'lambdaVec', 'shape', 'FileNames', 'Gridding', 'Options');
mk('AB_MASTER_DONE');

strSubset = [2, 9];
% Under data/output/local_test/ (gitignored) alongside the suite's outputs.
mkpt = fullfile('data', 'output', 'local_test', 'canary');
base = struct('nWorkers', 1, 'chunkID', 1, 'nSamplesPerChunk', nRows, ...
    'envFile', masterFile, 'modelDir', 'data/GEM/StrMod', ...
    'strSubset', strSubset, 'progressEvery', 100);

cfgS = base;
cfgS.outRoot = [mkpt filesep 'ser'];
clearTestDir(fullfile(rootPath, cfgS.outRoot));
mk('AB_SERIAL_PRE');
fS = mse_batch(cfgS);
mk('AB_SERIAL_DONE');

cfgP = base;
cfgP.nWorkers = 2;
cfgP.outRoot = [mkpt filesep 'par'];
clearTestDir(fullfile(rootPath, cfgP.outRoot));
mk('AB_PAR_PRE');
fP = mse_batch(cfgP);
mk('AB_PAR_DONE');

% Failure lines must match
if ~isequal(fS, fP)
    mk(sprintf('AB_FAILS_DIFF ser=[%s] par=[%s]', strjoin(cellstr(fS), ' | '), strjoin(cellstr(fP), ' | ')));
    assert(false, 'failure lines differ between serial and parfor runs');
end

% File sets must match
fs = dir(fullfile(rootPath, cfgS.outRoot, 'Solution', '1', 'Solution_*.mat'));
fp = dir(fullfile(rootPath, cfgP.outRoot, 'Solution', '1', 'Solution_*.mat'));
ns = sort({fs.name});
np = sort({fp.name});
assert(numel(fs) == numel(fp) && all(strcmp(ns, np)), ...
    'file sets differ: serial %d vs parfor %d files', numel(fs), numel(fp));

% Field-by-field, NaN-aware (runtime excluded: wall-clock)
for i = 1:numel(fs)
    S1 = load(fullfile(rootPath, cfgS.outRoot, 'Solution', '1', fs(i).name), 'Solution').Solution;
    S2 = load(fullfile(rootPath, cfgP.outRoot, 'Solution', '1', fp(i).name), 'Solution').Solution;
    fn = fieldnames(S1);
    for j = 1:numel(fn)
        nm = fn{j};
        if strcmp(nm, 'runtime')
            continue;
        end
        assert(nanEq(S1.(nm), S2.(nm)), ...
            'field %s differs between serial and parfor in %s', nm, fs(i).name);
    end
end
mk(sprintf('AB_DIFF_OK files=%d', numel(fs)));

% Compile the parfor output with workers (exercises compile's parfor path)
[FS, missing] = compile_aoba_solutions(fullfile(rootPath, cfgP.outRoot), masterFile, ...
    struct('nWorkers', 2, 'memLimitGB', 8, 'strSubset', strSubset));
nExp = numel(strSubset) * nRows;
assert(missing.nFound == nExp, 'compile found %d, expected %d', missing.nFound, nExp);
assert(numel(missing.missingIdx) == 0, 'compile reports %d missing', numel(missing.missingIdx));
for s = 1:numel(strSubset)
    sname = load(fullfile(rootPath, 'data', 'db', 'strainList.mat'), 'strList').strList{strSubset(s)};
    assert(isfile(fullfile(rootPath, cfgP.outRoot, sprintf('FullSolution_%s.mat', sname))), ...
        'per-strain FullSolution file missing for %s', sname);
end
mk(sprintf('AB_COMPILE_OK found=%d strains=%d', nExp, numel(strSubset)));
end

%% ------------------------------------------------------------------------
function runSaveParfor(d)
% The documented R2025b failure: any save() anywhere in the parfor body
% (function context, fixed filename per worker).
pool = parpool('local', 2);
parfor j = 1:4
    x = j * 2;
    save(fullfile(d, sprintf('p_%d.mat', labindex)), 'x');
end
delete(pool);
end

%% ------------------------------------------------------------------------
function n = countFor_1to0()
n = 0;
for k = 1:0
    n = n + 1;
end
end

%% ------------------------------------------------------------------------
function n = countFor_findEmpty()
flag = false(1, 0);
n = 0;
for k = find(flag)
    n = n + 1;
end
end

%% ------------------------------------------------------------------------
function c = parenProbe()
C = cell(1, 2);
C(1) = 'first';
C(2) = 'again';
c = C{2};
end

%% ------------------------------------------------------------------------
function tf = nanEq(a, b)
% Element-wise equality treating matching NaNs as equal (the suite's
% contract: zero-growth points NaN their outputs).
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

%% ------------------------------------------------------------------------
function clearTestDir(p)
if ~exist(p, 'dir')
    return;
end
entries = dir(p);
nEnt = size(entries, 1);
for k = 3:nEnt % skip . and ..
    f = entries(k);
    full = fullfile(p, f.name);
    if f.isdir
        rmdir(full, 's');
    else
        delete(full);
    end
end
end

%% ------------------------------------------------------------------------
function mk(s)
t = datestr(now, 'HH:MM:SS.FFF');
fprintf('PMARK %s %s\n', t, s);
fid = fopen('/tmp/pct_canary_markers.log', 'a');
if fid > 0
    fprintf(fid, '%s  %s\n', t, s);
    fclose(fid);
end
end
