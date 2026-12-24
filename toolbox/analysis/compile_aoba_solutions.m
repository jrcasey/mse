function [FullSolution, missing] = compile_aoba_solutions(solRoot, envFile, opts)
%COMPILE_AOBA_SOLUTIONS Compile per-grid-point AOBA-S solutions into per-strain results.
%
%   [FullSolution, missing] = compile_aoba_solutions(solRoot, envFile)
%   [FullSolution, missing] = compile_aoba_solutions(solRoot, envFile, opts)
%
% Inputs
%   solRoot - run output root containing Solution/<chunkID>/Solution_<globalIdx>.mat
%   envFile - the environment master .mat for the run (provides nSamples,
%             SampleID, FileNames, Gridding).
%   opts    - optional struct:
%             opts.nWorkers   - parpool workers for the file loop (default 1).
%             opts.memLimitGB - max GB to keep in the returned FullSolution
%                               (default 8). Per-strain arrays are always
%                               saved to disk as FullSolution_<strain>.mat.
%             opts.strSubset  - strain indices expected for the run
%                               (default: all). The missing set is computed
%                               over the subset's grid, matching mse_batch's
%                               strSubset runs.
%
% Outputs
%   FullSolution - struct. If the estimated total size is within
%                  opts.memLimitGB, the compiled per-strain arrays are
%                  returned in memory: FullSolution.(strainName).{Growth,
%                  Fluxes, Shadow, BOF_coefs, TpOpt, r_opt, pigAbs,
%                  uptakeBounds, S_star, Ks, Vmax, StrMod1_growth, ...,
%                  runtime} indexed by sample row (a field whose size
%                  varies across samples is compiled as a cell array of
%                  per-sample values and flagged with a warning), plus
%                  FullSolution.sampleID / .strNameVec / .FileNames /
%                  .Gridding. Otherwise a summary struct with
%                  .strainFiles (path of each saved FullSolution_<strain>.mat)
%                  is returned.
%   missing  - struct with the missing-set report:
%              missing.nExpected, missing.nFound,
%              missing.missingIdx  - global indices with no file
%                                   (saved to <solRoot>/missingIdx.mat),
%              missing.failIdx     - indices present in failures.log,
%              missing.failMsgs    - their messages,
%              missing.missingNotInFail - missing indices with no logged
%                                   failure (e.g., killed mid-write).
%
% Differences from the legacy get_AMT_Results_server:
%   - coordinates come from each Solution struct's stored strName/sampleIdx
%     fields — no legacy (station, depth, strain) ind2sub arithmetic;
%   - no CWD-dependent 'load Solution_1' template;
%   - the missing set is computed and saved for resubmission, and
%     cross-checked against each chunk's failures.log.
%
% Memory: per strain, Fluxes is nSamples x nFlux and Shadow is
% nSamples x nMet, so the production 500k-sample run needs ~7-8 GB per
% strain. Strains are therefore compiled one at a time; only the
% (small) summary or the full struct is returned in memory.
%
% 20261216
% John R. Casey

%% Options
if nargin < 3 || isempty(opts), opts = struct; end
if ~isfield(opts,'nWorkers'),    opts.nWorkers = 1; end
if ~isfield(opts,'memLimitGB'),  opts.memLimitGB = 8; end

%% Locate root and load run metadata
wp = mfilename('fullpath');
if isempty(wp)
    rootPath = pwd;
else
    rootPath = fileparts(fileparts(fileparts(wp)));
end
if ~exist(fullfile(rootPath,'toolbox'),'dir')
    error('MSE:locateRoot','Cannot locate the MSE checkout root (looked in: %s).', rootPath);
end
cd(rootPath)
addpath(genpath(rootPath));

% Load only the metadata the compiler needs (the production master also
% holds a ~576 MB Ed matrix that would otherwise be loaded for nothing).
master = load(envFile, 'SampleID', 'FileNames', 'Gridding');
nSamples = numel(master.SampleID);
strList = load(fullfile(rootPath,'data','db','strainList.mat'),'strList').strList;
nStr = numel(strList);
if ~isfield(opts,'strSubset')
    opts.strSubset = 1:nStr;
end
if any(opts.strSubset < 1) || any(opts.strSubset > nStr)
    error('MSE:compileAoba:badStrSubset','strSubset must index into the strain list.');
end
nTot = nStr * nSamples;

%% Enumerate result files across all chunks
solParent = fullfile(solRoot, 'Solution');
if ~exist(solParent, 'dir')
    error('MSE:compileAoba:noSolutionDir','No Solution directory at %s', solParent);
end
chunks = dir(solParent);
chunks = chunks([chunks.isdir]);

% Growth idiom note: 'fileNo(1,end+1)' grows the row. The original
% 'fileNo(end+1,1)' over zeros(1,0) grows a *column* and leaves a phantom
% leading 0 (the empty first row survives as element 1) - that phantom
% crashed the posOf index below ("16/15 grid points found") and offset
% filePaths by one.
fileNo = zeros(1,0);
filePaths = cell(1,0);
for c = 1:numel(chunks)
    f = dir(fullfile(solParent, chunks(c).name, 'Solution_*.mat'));
    for k = 1:numel(f)
        t = regexp(f(k).name, '_([0-9]+)\.mat', 'tokens');
        if isempty(t)
            warning('MSE:compileAoba:skip', 'Skipping unrecognized file name: %s', f(k).name);
            continue;
        end
        fileNo(1,end+1) = str2double(t{1}{1});
        filePaths{1,end+1} = fullfile(solParent, chunks(c).name, f(k).name);
    end
end

% Guard: stale or out-of-range files from a killed/older run must not
% abort a production compile - exclude them from the index map and report.
badNo = ~(fileNo > 0 & fileNo <= nTot) | (fileNo ~= round(fileNo));
if any(badNo)
    warning('MSE:compileAoba:stale', ...
        '%d Solution file(s) with out-of-range global index(es) excluded from the index map: %s', ...
        nnz(badNo), mat2str(fileNo(badNo)));
    fileNo(badNo) = [];
    filePaths(badNo) = [];
end
[~, firstOcc] = unique(fileNo, 'stable');
if numel(firstOcc) < numel(fileNo)
    warning('MSE:compileAoba:duplicate', ...
        '%d duplicate global index(es) collapsed to first occurrence.', ...
        numel(fileNo) - numel(firstOcc));
    fileNo = fileNo(firstOcc);
    filePaths = filePaths(firstOcc);
end
nFound = numel(fileNo);
if nFound == 0
    error('MSE:compileAoba:noFiles','No Solution_*.mat files found under %s', solParent);
end

%% Missing set (expected \ found) + failures.log cross-check
% The expected grid covers the strains in opts.strSubset (all by default).
expected = zeros(1, numel(opts.strSubset) * nSamples);
for si = 1:numel(opts.strSubset)
    s = opts.strSubset(si);
    expected((si-1)*nSamples + (1:nSamples)) = (s-1)*nSamples + (1:nSamples);
end
[sortedNo, sortOrd] = sort(fileNo);
missingIdx = setdiff(expected, sortedNo);

failIdx = zeros(1,0);
failMsgs = cell(1,0);
for c = 1:numel(chunks)
    fl = fullfile(solParent, chunks(c).name, 'failures.log');
    if ~isfile(fl), continue; end
    % readlines, not fgetl: on local R2025b U1 (macOS ARM64), fgetl after
    % any in-process append (e.g. mse_batch's own failures.log write)
    % triggers a runtime file-I/O memory runaway until OOM-kill; readlines
    % is verified safe. See aoba_s_deployment_plan.md execution record
    % (probe14/15/16/17).
    rl = readlines(fl);
    for ln = 1:numel(rl)
        line = rl{ln};
        if isempty(line), continue; end
        parts = strsplit(line, char(9)); % tab
        if ~isempty(parts{1}) && ~isempty(regexp(parts{1}, '^[0-9]+$'))
            failIdx(1,end+1) = str2double(parts{1});
            if numel(parts) >= 2
                failMsgs{1,end+1} = sprintf('%d\t%s', parts{1}, strjoin(parts(2:end), char(9)));
            end
        end
    end
end
failIdx = failIdx(failIdx > 0 & failIdx <= nTot);

missing = struct;
missing.nExpected = numel(expected);
missing.nFound = nFound;
missing.nMissing = numel(missingIdx);
missing.missingIdx = missingIdx(:);
missing.failIdx = failIdx(:);
missing.failMsgs = failMsgs;
missing.missingNotInFail = setdiff(missingIdx, failIdx);
missing.staleFailures = intersect(failIdx, sortedNo); % logged but file now present
save(fullfile(solRoot, 'missingIdx.mat'), 'missingIdx');
fprintf('compile_aoba_solutions: %d/%d grid points found, %d missing (saved to missingIdx.mat)\n', ...
    nFound, numel(expected), numel(missingIdx));
if numel(missing.missingNotInFail) > 0
    warning('MSE:compileAoba:unlogged', ...
        '%d missing index(es) have no failures.log entry (e.g., killed mid-write).', ...
        numel(missing.missingNotInFail));
end

%% Compile strain by strain
% Index map: globalIdx -> position in (sortedNo, sortedOrd)
posOf = zeros(1, nTot);
posOf(sortedNo) = 1:numel(sortedNo);

% Generic field handling: the compiled arrays mirror whatever numeric
% fields the Solution struct stores (coordinates excluded, runtime kept).
% (load(file,'var') returns a struct with one field per requested variable)
Solution = load(filePaths{sortOrd(1)}, 'Solution').Solution;
fieldList = setdiff(fieldnames(Solution), {'strName','sampleID','sampleIdx'});
isScalar = false(numel(fieldList),1);
nVec = zeros(numel(fieldList),1);
for f = 1:numel(fieldList)
    v = Solution.(fieldList{f});
    if ~isnumeric(v) || iscell(v)
        error('MSE:compileAoba:fieldType', ...
            ['Field %s has an unsupported type for compilation (expected numeric).'], ...
            fieldList{f});
    end
    isScalar(f) = numel(v) == 1;
    nVec(f) = numel(v);
end

% Estimated on-disk size per strain (flux + shadow dominate; ~24 KB/sample)
bytesPerStrain = nSamples * 8 * (sum(nVec) + sum(isScalar));
keepInMemory = bytesPerStrain * numel(opts.strSubset) <= opts.memLimitGB * 1e9;
if keepInMemory
    fprintf('compile_aoba_solutions: keeping FullSolution in memory (~%.1f GB)\n', ...
        bytesPerStrain * nStr / 1e9);
else
    fprintf('compile_aoba_solutions: streaming mode (est. %.1f GB > %.0f GB limit); per-strain .mat files only\n', ...
        bytesPerStrain * nStr / 1e9, opts.memLimitGB);
end

if opts.nWorkers > 1 && isempty(gcp('nocreate'))
    parpool('local', opts.nWorkers);
end

strOutDir = solRoot;
strainFiles = cell(numel(opts.strSubset), 1);
for si = 1:numel(opts.strSubset)
    s = opts.strSubset(si);
    strName = strList{s};
    strRange = (s-1)*nSamples + (1:nSamples);
    pos = posOf(strRange);
    pos = pos(pos > 0);
    nPresent = numel(pos);

    % Load the present Solution structs first - the only part of the loop
    % that is both parallelizable AND PCT-classifiable (cell slice by the
    % loop index). A parfor body that slices a struct by dynamic field
    % names (A.(nm)(p)) fails PCT's variable classifier ("Unable to
    % classify the variable 'A'"), and the classifier runs at function
    % compile time even for branches not taken - so the dynamic-struct
    % extraction stays serial in both paths.
    Ss = cell(nPresent, 1);
    if opts.nWorkers > 1
        parfor p = 1:nPresent
            k = pos(p);
            Ss{p} = load(filePaths{sortOrd(k)}, 'Solution').Solution;
        end
    else
        % nWorkers=1 stays serial: a bare parfor with no pool implicitly
        % spawns one (defeating the nWorkers contract) - see
        % aoba_s_deployment_plan.md.
        for p = 1:nPresent
            k = pos(p);
            Ss{p} = load(filePaths{sortOrd(k)}, 'Solution').Solution;
        end
    end

    % Per-field shape check across the loaded samples (first file's shapes
    % are the reference: isScalar/nVec). A field whose numel varies per
    % sample - e.g. StrMod4_growth was stored empty instead of NaN for
    % infeasible stages (runMSE sol3/sol4 stat checks, fixed 20261218) -
    % is compiled as a cell array; uniform fields keep the matrix contract.
    varies = false(numel(fieldList), 1);
    for f = 1:numel(fieldList)
        nRef = numel(Ss{1}.(fieldList{f}));
        for p = 2:nPresent
            if numel(Ss{p}.(fieldList{f})) ~= nRef
                varies(f) = true;
                break;
            end
        end
    end
    if any(varies)
        warning('MSE:compileAoba:shapeVaries', ...
            'field(s) %s vary in size across samples; compiled as cell arrays.', ...
            strjoin(fieldList(varies), ', '));
    end

    % Per-strain shape classification. Field layout can differ across
    % strains: OGTDat.csv carries two OGT rows for MIT1303 and MIT1320, so
    % TemperatureCorr (and hence StrMod5_growth) is a 2-vector for those
    % strains and a scalar for the rest. The global reference at the top of
    % the function only seeds fieldList/type/size estimation; preallocation
    % must follow this strain's own first present sample (hit on LX dry run
    % 3, 20261224: scalar prealloc vs 2-vector value -> element-count error).
    strIsScalar = false(numel(fieldList),1);
    strNVec = zeros(numel(fieldList),1);
    for f = 1:numel(fieldList)
        v = Ss{1}.(fieldList{f});
        if ~isnumeric(v) || iscell(v)
            error('MSE:compileAoba:fieldType', ...
                ['Field %s has an unsupported type for compilation (expected numeric).'], ...
                fieldList{f});
        end
        strIsScalar(f) = numel(v) == 1;
        strNVec(f) = numel(v);
    end

    % Temporary arrays, row p = the p-th present file; the rows are
    % scattered into sampleIdx order after extraction.
    A = struct;
    for f = 1:numel(fieldList)
        if varies(f)
            A.(fieldList{f}) = cell(nPresent, 1);
        elseif strIsScalar(f)
            A.(fieldList{f}) = NaN(nPresent, 1);
        else
            A.(fieldList{f}) = NaN(nPresent, strNVec(f));
        end
    end
    rowSampleIdx = NaN(nPresent, 1);
    for p = 1:nPresent
        S = Ss{p};
        rowSampleIdx(p) = S.sampleIdx; % stored metadata: row = sample index
        for f = 1:numel(fieldList)
            nm = fieldList{f};
            if varies(f)
                A.(nm){p} = S.(nm);
            elseif strIsScalar(f)
                A.(nm)(p) = S.(nm);
            else
                A.(nm)(p,:) = S.(nm)';
            end
        end
    end
    clear Ss

    % Scatter into sampleIdx rows
    Final = struct;
    for f = 1:numel(fieldList)
        nm = fieldList{f};
        if varies(f)
            Final.(nm) = cell(nSamples, 1);
            Final.(nm)(rowSampleIdx) = A.(nm);
        elseif strIsScalar(f)
            Final.(nm) = NaN(nSamples, 1);
            Final.(nm)(rowSampleIdx) = A.(nm);
        else
            Final.(nm) = NaN(nSamples, strNVec(f));
            Final.(nm)(rowSampleIdx, :) = A.(nm);
        end
    end

    % Save the per-strain result (always, if the strain has any files).
    % Save Final - the nSamples-row array scattered into sampleIdx order -
    % not A: on a complete run the two are identical, but on a partial run
    % (dry runs, resubmitted failure indices) A holds only the present
    % rows with no sampleIdx mapping, while Final carries the NaN-padded
    % contract documented above (and in aoba_s_deployment_plan.md:
    % per-strain FullSolution_<strain>.mat, nSamples rows). Hit on the LX
    % dry run, 20261224: streaming mode saved A (20 rows) instead of Final
    % (500k rows) -> 25 KB files.
    if nPresent > 0
        strainFiles{si} = fullfile(strOutDir, sprintf('FullSolution_%s.mat', strName));
        % '-struct' saves each field as its own top-level variable (the
        % per-strain result contract). No assignin: the 'local' scope option
        % is rejected by assignin on local R2025b ("Unknown command option").
        save(strainFiles{si}, '-v7.3', '-struct', 'Final');
    else
        strainFiles{si} = '';
    end

    if keepInMemory
        FullSolution.(strName) = Final;
    else
        clear Final
    end
    fprintf('compiled strain %d/%d (%s): %d/%d samples\n', ...
        si, numel(opts.strSubset), strName, nPresent, nSamples);
end

if opts.nWorkers > 1
    delete(gcp('nocreate'));
end

%% Finalize
if keepInMemory
    FullSolution.sampleID = master.SampleID;
    FullSolution.strNameVec = strList;
    FullSolution.nSamples = nSamples;
    FullSolution.FileNames = master.FileNames;
    FullSolution.Gridding = master.Gridding;
    FullSolution.dateAnalyzed = datestr(now, 'yyyy-mm-dd HH:MM:SS');
else
    FullSolution = struct;
    FullSolution.summary = true;
    FullSolution.sampleID = master.SampleID;
    FullSolution.strNameVec = strList;
    FullSolution.nSamples = nSamples;
    FullSolution.nStrains = nStr;
    FullSolution.strainFiles = strainFiles;
    FullSolution.FileNames = master.FileNames;
    FullSolution.Gridding = master.Gridding;
    FullSolution.dateAnalyzed = datestr(now, 'yyyy-mm-dd HH:MM:SS');
end

end
