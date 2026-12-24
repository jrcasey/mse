function [failures] = mse_batch(cfg)
%MSE_BATCH Single shared entry point for MSE batch runs (local + AOBA-S).
%
%   [failures] = mse_batch(cfg)
%
% One qsub job (AOBA-S LX) — or a local test run — is one sample-chunk
% times all strains. The same code path runs in both places; only cfg
% differs (localConfig / aobaConfig).
%
% Returns:
%   failures  - cell array of 'globalIdx<TAB>message' lines, one per
%               skipped grid point (empty when none). The same lines are
%               appended to <chunkDir>/failures.log. Return the lines
%               instead of parsing the log in-process: on local R2025b
%               U1 (macOS ARM64) an fgetl read of a just-append-written
%               text file triggers a runtime file-I/O memory runaway
%               (uniform ~3 MB region allocation until OOM-kill) — see
%               the execution record in aoba_s_deployment_plan.md.
%
%   cfg fields:
%     nWorkers          - number of local parpool workers (10 local, 64 on
%                         AOBA-S LX; 1 runs the path serially).
%     chunkID           - 1-based chunk index.
%     nSamplesPerChunk  - samples per chunk (all strains are run for each).
%     outRoot           - output root, e.g. 'data/output/local_test/' or
%                         '/uhome/a02127/mse_prod<version>/' (absolute paths
%                         are used as-is; relative resolve against the
%                         checkout root)
%     envFile           - path to the environment master .mat (built by
%                         buildEnvMaster).
%     modelDir          - dir with one <strain>.mat per strain (variable
%                         'mod'). Default: 'data/GEM/StrMod'
%     strSubset         - optional. Indices into the strain list to run
%                         (default: all). The global index space is always
%                         defined over the full list, so subset runs write
%                         the same file names as full runs.
%     progressEvery     - optional. Iterations per progress line
%                         (default: 25).
%
% Grid-point contract
%   globalIdx = (strain - 1) * nSamples + sampleIdx   (strain-major: the
%   sample index is the fastest-varying dimension). Files are written to
%   <outRoot>/Solution/<chunkID>/Solution_<globalIdx>.mat. Each Solution
%   struct also stores strName, sampleID, and sampleIdx, so downstream
%   compilation never re-derives coordinates from the index.
%
% Checkpointing / idempotency
%   One .mat per grid point, written immediately on completion. The worker
%   body skips any grid point whose file already exists, so resubmitting a
%   chunk (NQSV's default rerun '-r y', or a manual qsub after a time-limit
%   kill) recomputes only the missing tail. Workers only ever write
%   distinct files, so concurrent writes are safe without locking.
%
% Failure handling
%   try/catch in the worker body: a failing grid point is skipped and its
%   index + message are collected; the client appends them to
%   <chunkDir>/failures.log after each parfor batch (parallel-safe
%   equivalent of in-worker appends). Grid points without a file are
%   reported as the missing set by compile_aoba_solutions.
%
% Logging
%   One scalar progress line per completed iteration batch (the LX stdout
%   cap is 1 GB; this produces at most a few hundred lines per job).
%   No array printing anywhere in this file.
%
% 20261216
% John R. Casey

%% Self-locating checkout root (same pattern as mse.m)
wp = mfilename('fullpath');
if isempty(wp)
    rootPath = pwd;
else
    rootPath = fileparts(fileparts(fileparts(wp)));
end
if ~exist(fullfile(rootPath,'toolbox'),'dir')
    error('MSE:locateRoot', ...
        'Cannot locate the MSE checkout root (looked in: %s).', rootPath);
end
cd(rootPath)
addpath(genpath(rootPath));

% Guard: MSE's own solveLP (the linprog backend) must win over the bundled
% RAVEN copy. If another copy wins, LP objective signs flip silently.
if ~strcmp(which('solveLP'), fullfile(rootPath,'toolbox','core','solveLP.m'))
    error('MSE:pathShadowing', ...
        ['solveLP resolves to %s instead of toolbox/core/solveLP.m. ', ...
         'Remove stray RAVEN/toolbox copies from the MATLAB path.'], ...
        char(which('solveLP')));
end

%% Defaults
if ~isfield(cfg,'modelDir'),  cfg.modelDir = 'data/GEM/StrMod'; end
if ~isfield(cfg,'progressEvery'), cfg.progressEvery = 25; end

%% Load the environment master (chunk is sliced from it)
master = load(cfg.envFile);
nSamples = numel(master.SampleID);
lambdaVec = master.lambdaVec;

% Chunk range (the last chunk may be shorter)
s0 = (cfg.chunkID - 1) * cfg.nSamplesPerChunk;
if s0 >= nSamples
    error('MSE:mseBatch:chunkOutOfRange', ...
        ['chunkID %d starts at sample %d but the env master has only %d samples.'], ...
        cfg.chunkID, s0 + 1, nSamples);
end
s1 = min(s0 + cfg.nSamplesPerChunk, nSamples);
rows = s0 + 1 : s1;
C = numel(rows);

%% Strain list and model preload (broadcast once to the workers)
strList = load(fullfile(rootPath,'data','db','strainList.mat'),'strList').strList;
nStr = numel(strList);
if ~isfield(cfg,'strSubset')
    strSubset = 1:nStr;
else
    strSubset = cfg.strSubset;
end
if any(strSubset < 1) || any(strSubset > nStr)
    error('MSE:mseBatch:badStrSubset','strSubset must index into the strain list.');
end

% load(file,'var') returns a struct with one field per requested variable,
% so index .mod to get the model itself.
StrMods = cell(nStr,1);
for k = 1:numel(strSubset)
    s = strSubset(k);
    StrMods{s} = load(fullfile(rootPath, cfg.modelDir, [strList{s} '.mat']), 'mod').mod;
end

%% Slice the chunk
EdC = master.Ed(rows, :);
TC   = master.T(rows);
NH4C = master.NH4(rows);
NO2C = master.NO2(rows);
NO3C = master.NO3(rows);
PO4C = master.PO4(rows);
SampleIDC = master.SampleID(rows);

% Run configuration passed through to runMSE (saved in the master by
% buildEnvMaster; identical on local and server).
FileNames = master.FileNames;
Gridding  = master.Gridding;
Options   = master.Options;

nIters = numel(strSubset) * C;

%% Output layout
% Absolute outRoot (e.g. aobaConfig's /uhome root) is used as-is; relative
% outRoots resolve against the checkout root. (fullfile() would concatenate
% an absolute path onto rootPath - hit on LX dry run 485900, 20261223.)
outRoot = cfg.outRoot;
if ~startsWith(outRoot, filesep)
    outRoot = fullfile(rootPath, outRoot);
end
solDir = fullfile(outRoot, 'Solution', num2str(cfg.chunkID));
if ~exist(solDir,'dir')
    mkdir(solDir);
end
failLog = fullfile(solDir, 'failures.log');

%% Execution mode
fprintf('mse_batch: chunk %d, samples %d-%d (%d), strains %d/%d, workers %d, out %s\n', ...
    cfg.chunkID, s0 + 1, s1, C, numel(strSubset), nStr, cfg.nWorkers, solDir);

% nWorkers=1 runs a plain for loop (contract in the header). The suite
% stays serial to stay independent of the local PCT install: R2025b
% showed instabilities, and R2026b still rejects a literal save() written
% in a parfor block (spurious transparency violation) even though the
% production path (save in a callee) is clean - see test/pct_canary.m
% (MODE=ab) and aoba_s_deployment_plan.md, Execution record. The parfor
% path is validated on AOBA-S by the Phase 0 canary.
usePar = cfg.nWorkers > 1;
pool = [];
if usePar
    pool = parpool('local', cfg.nWorkers);
end

% Context bundle handed to the per-grid-point worker (sent to the pool
% once per parfor, as the individual captured variables used to be).
pctx = struct;
pctx.strSubset = strSubset;
pctx.C = C;
pctx.s0 = s0;
pctx.nSamples = nSamples;
pctx.solDir = solDir;
pctx.StrMods = StrMods;
pctx.strList = strList;
pctx.NH4C = NH4C;
pctx.NO2C = NO2C;
pctx.NO3C = NO3C;
pctx.PO4C = PO4C;
pctx.TC = TC;
pctx.EdC = EdC;
pctx.SampleIDC = SampleIDC;
pctx.FileNames = FileNames;
pctx.Gridding = Gridding;
pctx.Options = Options;

failMsg = cell(nIters,1);
skipFlag = false(nIters,1);
nFail = 0;
tStart = tic;
try
    %% Batched loop (one progress line per batch)
    nBatches = ceil(nIters / cfg.progressEvery);
    for b = 1:nBatches
        jLo = (b-1) * cfg.progressEvery + 1;
        jHi = min(b * cfg.progressEvery, nIters);

        if usePar
            parfor j = jLo:jHi
                [sk, fm] = processGridPoint(j, pctx);
                skipFlag(j) = sk;
                if ~isempty(fm)
                    failMsg{j} = fm; % brace, not paren: this R2025b build
                                    % rejects paren-indexed char->cell assign
                end
            end
        else
            for j = jLo:jHi
                [sk, fm] = processGridPoint(j, pctx);
                skipFlag(j) = sk;
                if ~isempty(fm)
                    failMsg{j} = fm; % brace, not paren: this R2025b build
                                    % rejects paren-indexed char->cell assign
                end
            end
        end

        % Scalar progress line (client side only).
        fprintf('chunk %d: %d/%d grid points processed (%.1f%%), elapsed %s\n', ...
            cfg.chunkID, jHi, nIters, 100 * jHi / nIters, sec2str(toc(tStart)));
    end
catch ME
    delete(gcp('nocreate'));
    % Dump the stack: an abort is a wrapper bug (or bad master), not a
    % grid-point failure - grid-point failures are caught inside
    % processGridPoint and logged per point.
    fprintf('mse_batch: chunk %d aborted:\n', cfg.chunkID);
    for k = 1:numel(ME.stack)
        fprintf('  In %s (line %d)\n', ME.stack(k).name, ME.stack(k).line);
    end
    error('MSE:mseBatch:aborted', 'mse_batch aborted: %s', ME.message);
end

%% Count outcomes
files = dir(fullfile(solDir, 'Solution_*.mat'));
nFiles = numel(files);
nSkip = sum(skipFlag);

%% Append failures (parallel-safe: written by the client, not the workers)
if any(~cellfun(@isempty, failMsg))
    fid = fopen(failLog, 'a');
    if fid >= 0
        % 1:numel over the find() result: 'for k = find(...)' mis-executes
        % once over an empty array on this machine's MATLAB (R2025b).
        kFail = find(~cellfun(@isempty, failMsg));
        for k = 1:numel(kFail)
            fprintf(fid, '%s\n', failMsg{kFail(k)});
        end
        fclose(fid);
        nFail = sum(~cellfun(@isempty, failMsg));
        fprintf('chunk %d: %d failure(s) appended to %s\n', cfg.chunkID, nFail, failLog);
    else
        warning('MSE:mseBatch:failLog', 'Could not open %s for appending.', failLog);
    end
end

if usePar
    delete(pool);
end

%% Scalar summary
fprintf(['mse_batch: chunk %d done in %s. %d file(s) in %s ' ...
         '(%d grid points attempted: %d computed, %d skipped as existing).\n'], ...
    cfg.chunkID, sec2str(toc(tStart)), nFiles, solDir, nIters, nIters - nSkip, nSkip);

%% Failure lines (returned to the caller; same content as failures.log)
kFail = find(~cellfun(@isempty, failMsg));
failures = failMsg(kFail);

end

%% ------------------------------------------------------------------------
function s = sec2str(t)
% Format a duration in seconds as 'Hh MMm SSs' / 'MMm SSs' / 'SSs'.
h = floor(t / 3600);
m = floor(mod(t, 3600) / 60);
ss = mod(t, 60);
if h > 0
    s = sprintf('%dh %02dm %02ds', h, m, ss);
elseif m > 0
    s = sprintf('%dm %02ds', m, ss);
else
    s = sprintf('%ds', ss);
end
end

%% ------------------------------------------------------------------------
function [sk, fm] = processGridPoint(j, pctx)
%PROCESSGRIDPOINT Compute and save one (strain, sample) grid point.
%   [sk, fm] = processGridPoint(j, pctx) is the per-iteration worker body,
%   shared by mse_batch's serial for loop and its parfor. pctx is the
%   context bundle built in mse_batch. Returns sk=true when the output
%   file already exists (idempotent skip) and fm = '' on success; on
%   failure fm is the 'globalIdx<TAB>message' line the client appends to
%   <chunkDir>/failures.log.

[strLocal, sLocal] = ind2sub([numel(pctx.strSubset), pctx.C], j);
strIdx = pctx.strSubset(strLocal);
sGlob = pctx.s0 + sLocal;
globalIdx = (strIdx - 1) * pctx.nSamples + sGlob;
outFile = fullfile(pctx.solDir, sprintf('Solution_%d.mat', globalIdx));

% Idempotency: skip grid points that already have a file.
if exist(outFile, 'file')
    sk = true;
    fm = '';
    return;
end

sk = false;
fm = '';
try
    % Pre-validate the environment data: a non-finite T or nutrient row
    % (e.g. a NaN-T row in the gridded master) would otherwise fail deep
    % inside fmincon's first objective evaluation with a cryptic
    % bound-check message. Fail fast with a precise, greppable one.
    envRow = [pctx.TC(sLocal), pctx.NH4C(sLocal), pctx.NO2C(sLocal), ...
              pctx.NO3C(sLocal), pctx.PO4C(sLocal)];
    if ~all(isfinite(envRow)) || ~all(isfinite(pctx.EdC(sLocal, :)))
        error('MSE:envData:nonFinite', ...
            'non-finite environment data (T or nutrients) at grid point');
    end

    envDat = struct;
    envDat.Ammonia = pctx.NH4C(sLocal);
    envDat.Nitrite = pctx.NO2C(sLocal);
    envDat.Nitrate = pctx.NO3C(sLocal);
    envDat.Orthophosphate = pctx.PO4C(sLocal);
    envDat.T = pctx.TC(sLocal);
    envDat.Ed = pctx.EdC(sLocal, :);

    t0 = tic;
    Solution = runMSE(pctx.StrMods{strIdx}, envDat, pctx.FileNames, pctx.Gridding, pctx.Options);
    Solution.runtime = toc(t0);
    Solution.strName = pctx.strList{strIdx};
    Solution.sampleID = pctx.SampleIDC{sLocal};
    Solution.sampleIdx = sGlob;

    save(outFile, 'Solution');
catch ME
    fm = sprintf('%d\t%s', globalIdx, ME.message);
end
end
