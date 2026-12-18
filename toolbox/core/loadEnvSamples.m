function [env, log] = loadEnvSamples(csvPath, opts)
%LOADENVSAMPLES Read the long-form environmental sample CSV for the batch.
%
%   [env, log] = loadEnvSamples(csvPath)
%   [env, log] = loadEnvSamples(csvPath, opts)
%
% One row per sample. The output contract is the MSE native unit set
% (what envDat / runMSE expect; getTpOptParams does 1e-6 * conc = mol m^-3,
% i.e. conc in nM):
%
%   env.PAR       - micromoles photons m^-2 s^-1
%   env.T         - deg C
%   env.NH4/NO2/NO3/PO4 - nM (nmol L^-1)
%
% CSV declaration (opts):
%
%   opts.logNutrients   - false (default) | 'ln' | 'log10'. The four
%                         nutrient columns hold the log of the
%                         concentration; it is inverted before conversion
%                         (exp or 10.^). The production CSV is 'ln'.
%   opts.nutrientUnits  - 'uM' (default) | 'nM'. Units of the CSV nutrient
%                         concentrations (after un-logging). 'uM' values
%                         are converted x1000 to nM for the output.
%   opts.columnMap      - cellstr of column names in file order, used for
%                         headerless files (must have exactly 6 entries).
%                         Names: 'PAR', 'T', 'NH4', 'NO2', 'NO3', 'PO4'.
%                         Default (the production layout):
%                         {'NO3','NO2','NH4','PO4','T','PAR'}.
%
% Column layout:
%   - with a header, columns are matched by name (case-insensitive;
%     aliases: SampleID/Sample_ID/ID, T/Temp/temperature,
%     NH4/Ammonia/Ammonium, NO2/Nitrite, NO3/Nitrate,
%     PO4/Orthophosphate/Phosphate, origin/Origin/Source);
%   - without a header, columns are mapped by opts.columnMap;
%   - SampleIDs are generated as 'S000001'... when the file has no
%     SampleID column.
%
% Loader behavior (deliberately different from the legacy getCruiseData):
%   - Units are declared explicitly (opts) and converted to the MSE
%     contract (nM); no implicit x1000 conversions baked in anywhere.
%   - Rows with a NaN in any of the six state variables are EXCLUDED and
%     reported by SampleID in log.excluded (explicit log, not silent).
%   - Rows with T outside 0-35 degC, negative nutrients, or PAR <= 0 are
%     KEPT but FLAGGED in log.warnings: the user decides whether to
%     exclude them before submission (no silent zeroing). The production
%     hull has 3351 rows with T < 0 (ECCO potential-temperature artifact
%     near the freezing point); they are flagged, not dropped.
%
% Outputs
%   env - struct with fields:
%         env.SampleID  - N x 1 cellstr.
%         env.PAR       - N x 1 double (micromoles photons m^-2 s^-1).
%         env.T         - N x 1 double (deg C).
%         env.NH4       - N x 1 double (nM).
%         env.NO2       - N x 1 double (nM).
%         env.NO3       - N x 1 double (nM).
%         env.PO4       - N x 1 double (nM).
%         env.origin    - N x 1 cell (only if the CSV had an origin column).
%   log - struct with fields:
%         log.nRows        - rows in the file (before exclusion).
%         log.nKept        - rows kept.
%         log.nExcluded    - rows excluded (NaN state variables).
%         log.excluded     - cellstr of excluded SampleIDs.
%         log.nWarnings    - number of flagged (kept) rows.
%         log.warnings     - cellstr of 'SampleID: reason' entries.
%
% 20261217 (rewritten: log-transformed nutrients, explicit column map,
%                nM output contract; 20261216 original)
% John R. Casey

%% Options
if nargin >= 2
    if ~isstruct(opts)
        error('MSE:loadEnvSamples:badOpts','opts must be a struct.');
    end
    % struct('columnMap', cell(1,6)) with 6 entries yields a 1x6 struct
    % array; fold it back to a scalar struct with the cell columnMap.
    if ~isscalar(opts)
        cm = cell(1,0);
        for k = 1:numel(opts)
            if isfield(opts(k), 'columnMap') && ~isempty(opts(k).columnMap)
                cm{end+1} = opts(k).columnMap;
            end
        end
        opts = opts(1);
        opts.columnMap = cm;
    end
end
if nargin < 2
    opts = struct;
end
if ~isfield(opts,'logNutrients'),    opts.logNutrients = false;  end
if ~isfield(opts,'nutrientUnits'),   opts.nutrientUnits = 'uM';  end
if ~isfield(opts,'columnMap'),
    opts.columnMap = {'NO3','NO2','NH4','PO4','T','PAR'};
end

nutrientNames = {'NH4','NO2','NO3','PO4'};

% Validate opts
if ~islogical(opts.logNutrients) && ...
        ~any(strcmp(opts.logNutrients, {'ln', 'log10'}))
    error('MSE:loadEnvSamples:badOpts', ...
        "opts.logNutrients must be false, 'ln', or 'log10'.");
end
if ~any(strcmp(opts.nutrientUnits, {'uM', 'nM'}))
    error('MSE:loadEnvSamples:badOpts', ...
        "opts.nutrientUnits must be 'uM' or 'nM'.");
end
if ~iscellstr(opts.columnMap)
    error('MSE:loadEnvSamples:badOpts', ...
        'opts.columnMap must be a cellstr of column names in file order.');
end
cmLow = lower(opts.columnMap);
if numel(unique(cmLow)) ~= numel(cmLow)
    error('MSE:loadEnvSamples:badOpts', 'opts.columnMap has duplicate names.');
end
if ~all(ismember(cmLow, [lower(nutrientNames), {'par', 't'}]))
    error('MSE:loadEnvSamples:badOpts', ...
        ['opts.columnMap entries must be among PAR, T, %s.'], ...
        strjoin(nutrientNames, ', '));
end

if ~isfile(csvPath)
    error('MSE:loadEnvSamples:noFile','CSV not found: %s', csvPath);
end

%% Detect header
% readlines, not fgetl: on local R2025b U1 (macOS ARM64), fgetl on a file
% this process has not 'w'-written triggers a runtime file-I/O memory
% runaway (uniform ~3 MB region allocation until OOM-kill); readlines is
% verified safe. See aoba_s_deployment_plan.md execution record (probe14/17).
rl = readlines(csvPath);
if isempty(rl)
    error('MSE:loadEnvSamples:emptyFile','CSV is empty: %s', csvPath);
end
firstLine = rl{1};
% A header line is present if the first field is not purely numeric.
firstField = strsplit(firstLine, ',');
if isempty(firstField)
    error('MSE:loadEnvSamples:emptyFile','CSV is empty: %s', csvPath);
end
hasHeader = ~isNumericToken(firstField{1});

%% Read table
T_in = readtable(csvPath, 'Delimiter', ',', 'ReadVariableNames', hasHeader, ...
    'VariableNamingRule', 'preserve');
nRows = height(T_in);
if nRows == 0
    error('MSE:loadEnvSamples:emptyFile','CSV has no data rows: %s', csvPath);
end
V = T_in.Properties.VariableNames;

if hasHeader
    [PARv, Tt, NH4v, NO2v, NO3v, PO4v, idv, orgv] = ...
        matchColumns(V, T_in);
else
    nCols = numel(V);
    if nCols ~= numel(opts.columnMap)
        error('MSE:loadEnvSamples:layout', ...
            ['%s has %d columns without a header but opts.columnMap has %d ', ...
             'entries. Headerless files are mapped by opts.columnMap.'], ...
            csvPath, nCols, numel(opts.columnMap));
    end
    % Map file columns to state variables by name (opts.columnMap,
    % already validated: 6 unique names, each a state-variable name).
    colOf = containers.Map('KeyType', 'char', 'ValueType', 'int32');
    for c = 1:nCols
        colOf(lower(opts.columnMap{c})) = c;
    end
    for k = 1:4
        if ~isKey(colOf, lower(nutrientNames{k}))
            error('MSE:loadEnvSamples:layout', ...
                ['Column %s missing from opts.columnMap for headerless %s'], ...
                nutrientNames{k}, csvPath);
        end
    end
    NH4v = T_in{:, colOf('nh4')};
    NO2v = T_in{:, colOf('no2')};
    NO3v = T_in{:, colOf('no3')};
    PO4v = T_in{:, colOf('po4')};
    Tt   = T_in{:, colOf('t')};
    PARv = T_in{:, colOf('par')};
    idv = cell(0,1);
    orgv = cell(0,1);
end

% Generate SampleIDs if absent (N x 1 cell, the documented contract)
if isempty(idv)
    idv = cellstr(compose('S%06d', (0:nRows-1) + 1));
    idv = idv(:);
end

%% Un-log nutrients, then convert to the MSE contract (nM)
nutv = {NH4v, NO2v, NO3v, PO4v};
for k = 1:4
    v = nutv{k};
    switch opts.logNutrients
        case false
            % values as given
        case 'ln'
            v = exp(v);
        case 'log10'
            v = 10 .^ v;
    end
    if strcmp(opts.nutrientUnits, 'uM')
        v = v * 1000; % uM -> nM
    end
    nutv{k} = v;
end
NH4v = nutv{1};
NO2v = nutv{2};
NO3v = nutv{3};
PO4v = nutv{4};

%% Assemble and apply the NaN exclusion
vals = [PARv, Tt, NH4v, NO2v, NO3v, PO4v];
nanRows = any(~isfinite(vals), 2);
excluded = idv(nanRows);
keep = ~nanRows;

env = struct;
env.SampleID = idv(keep);
env.PAR = PARv(keep);
env.T = Tt(keep);
env.NH4 = NH4v(keep);
env.NO2 = NO2v(keep);
env.NO3 = NO3v(keep);
env.PO4 = PO4v(keep);
if ~isempty(orgv)
    env.origin = orgv(keep);
end

%% Sanity flags (warnings, not silent zeroing)
% env.* hold the kept rows only, so flag on them directly.
warnMsgs = cell(0,1);
warnMsgs = [warnMsgs, flagRows(env.T < 0 | env.T > 35, ...
    env.SampleID, 'T outside 0-35 degC')];
warnMsgs = [warnMsgs, flagRows(env.NH4 < 0, env.SampleID, 'negative NH4')];
warnMsgs = [warnMsgs, flagRows(env.NO2 < 0, env.SampleID, 'negative NO2')];
warnMsgs = [warnMsgs, flagRows(env.NO3 < 0, env.SampleID, 'negative NO3')];
warnMsgs = [warnMsgs, flagRows(env.PO4 < 0, env.SampleID, 'negative PO4')];
warnMsgs = [warnMsgs, flagRows(env.PAR <= 0, env.SampleID, 'PAR <= 0')];

log = struct;
log.nRows = nRows;
log.nKept = numel(env.SampleID);
log.nExcluded = numel(excluded);
log.excluded = excluded;
log.nWarnings = numel(warnMsgs);
log.warnings = warnMsgs;

if log.nExcluded > 0
    warning('MSE:loadEnvSamples:nanRows', ...
        ['Excluded %d row(s) with NaN state variables (e.g., %s). Full list in log.excluded.'], ...
        log.nExcluded, strjoin(excluded(1:min(3,end)), ', '));
end
if log.nWarnings > 0
    warning('MSE:loadEnvSamples:flags', ...
        ['Flagged %d kept row(s) outside plausible ranges (e.g., %s). Full list in log.warnings.'], ...
        log.nWarnings, strjoin(warnMsgs(1:min(3,end)), ', '));
end

end

%% ------------------------------------------------------------------------
function out = isNumericToken(tok)
% True if tok parses as a number (header detection on the first field).
out = false;
try
    val = str2double(tok);
    out = ~isnan(val);
catch
    out = false;
end
end

%% ------------------------------------------------------------------------
function [PARv, Tt, NH4v, NO2v, NO3v, PO4v, idv, orgv] = matchColumns(V, T_in)
% Match columns by name (case-insensitive) with aliases.
norm = lower(V);
idv = cell(0,1);
orgv = cell(0,1);
PARv = getCol(norm, V, T_in, {'par'});
Tt   = getCol(norm, V, T_in, {'t','temp','temperature'});
NH4v = getCol(norm, V, T_in, {'nh4','ammonia','ammonium'});
NO2v = getCol(norm, V, T_in, {'no2','nitrite'});
NO3v = getCol(norm, V, T_in, {'no3','nitrate'});
PO4v = getCol(norm, V, T_in, {'po4','orthophosphate','phosphate'});
idInd = find(ismember(norm, {'sampleid','sample_id','id'}), 1);
if ~isempty(idInd)
    idv = cellstr(T_in{:, idInd});
    idv = idv(:); % N x 1 cell, the documented contract
end
orgInd = find(ismember(norm, {'origin','source'}), 1);
if ~isempty(orgInd)
    orgv = T_in{:, orgInd};
end
end

%% ------------------------------------------------------------------------
function col = getCol(norm, V, T_in, names)
ind = find(ismember(norm, names), 1);
if isempty(ind)
    error('MSE:loadEnvSamples:noColumn', ...
        ['Column %s not found; available columns: %s'], strjoin(names, '/'), strjoin(V, ', '));
end
col = T_in{:, ind};
end

%% ------------------------------------------------------------------------
function msgs = flagRows(cond, sampleIDs, reason)
msgs = cell(0,1);
ind = find(cond);
% NOTE: loop over 1:numel(ind), not 'for i = ind': on this machine's
% MATLAB (R2025b) a 'for' over an empty double array (find() result)
% mis-executes once with an empty index; '1:numel' (i.e. 1:0 when empty)
% is immune. See aoba_s_deployment_plan.md, Execution record.
for k = 1:numel(ind)
    i = ind(k);
    msgs{end+1} = sprintf('%s: %s', sampleIDs{i}, reason);
end
end
