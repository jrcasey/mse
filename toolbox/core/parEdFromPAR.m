function [Ed, shape] = parEdFromPAR(PAR,lambdaVec,varargin)
%PAR_ED_FROM_PAR Synthesize the downwelling spectrum from PAR-only input.
%
%   [Ed, shape] = parEdFromPAR(PAR, lambdaVec)
%   [Ed, shape] = parEdFromPAR(PAR, lambdaVec, opts)
%
% Inputs
%   PAR       -       N x 1 double. Photosynthetically active radiation in
%                     micromoles photons m^-2 s^-1, one entry per sample.
%   lambdaVec -       1 x L double. Wavelength grid (nm). The canonical MSE
%                     grid is 400:2:686 (144 bands, 2 nm bandwidth).
%   opts      -       Optional struct with fields:
%                     opts.irrFile  - Path to the HyperPro archive .mat.
%                                     Default: <root>/data/envData/IrrDat.mat
%                     opts.station  - Station name in the archive used for
%                                     the reference profile.
%                                     Default: 'A13_02'
%                     opts.depth    - Depth (m) of the reference profile.
%                                     Default: 10
%
% Outputs
%   Ed    -       N x L double. Downwelling spectral irradiance in mmol
%                 photons m^-2 h^-1 per band — the per-band units runMSE
%                 expects (same convention as standardizeIrr output).
%   shape -       1 x L double. Reference spectral shape on lambdaVec,
%                 normalized so that sum(shape) == 1.
%
% Convention
%   Ed(row, lambda) = PAR(row) * 3.6 * shape(lambda)
%   The factor 3.6 converts micromoles photons m^-2 s^-1 to
%   mmol photons m^-2 h^-1. By construction sum(Ed, 2) = PAR * 3.6.
%
% Reference spectral shape
%   A canonical open-ocean downwelling profile from the AMT-13 HyperPro
%   archive (data/envData/IrrDat.mat): station A13_02 (48.4 N, mid-latitude
%   North Atlantic), 10 m (near surface). The profile is resampled to
%   lambdaVec and normalized to unit sum.
%
%   NOTE (provisional): this reference profile was chosen as a clean
%   mid-latitude near-surface profile and has not yet been re-derived or
%   re-validated for the production run; revisit before Phase 4.
%
%   The HyperPro archive has no instrument signal below ~414 nm and at
%   686 nm (stored as NaN). Those bands are filled by linear edge
%   extrapolation from the nearest valid bands, clamped at zero, so the
%   shape retains the smooth open-ocean blue peak instead of the flat zero
%   that zero-filling the NaNs would produce.
%
% Deliberate modeling choice: spectral quality (shape) is held constant
% across the whole sample hull; the hull explores PAR intensity,
% temperature, and nutrients. If spectral shape should later become an
% axis (e.g., open-ocean vs coastal shapes), this function is the single
% swap point.
%
% 20261216
% John R. Casey

%% Parse options
opts = struct;
if nargin >= 3 && ~isempty(varargin)
    opts = varargin{1};
end
if ~isfield(opts,'irrFile')
    rootPath = fileparts(fileparts(fileparts(mfilename('fullpath'))));
    opts.irrFile = fullfile(rootPath,'data','envData','IrrDat.mat');
end
if ~isfield(opts,'station'), opts.station = 'A13_02'; end
if ~isfield(opts,'depth'),   opts.depth   = 10;   end

%% Validate inputs
if any(~isfinite(PAR))
    error('MSE:parEdFromPAR:badPAR','PAR must be finite (found %d bad entries).', ...
        sum(~isfinite(PAR)));
end
PAR = PAR(:);
nSamples = numel(PAR);
lambdaVec = lambdaVec(:)';
L = numel(lambdaVec);

%% Build the reference spectral shape on the canonical 400:2:686 grid
canonLam = 400:2:686;
S = load(opts.irrFile,'IrrDat');
IrrDat = S.IrrDat;

stInd = find(cellfun(@(x) strcmp(x,opts.station), IrrDat.Station), 1);
if isempty(stInd)
    error('MSE:parEdFromPAR:noStation', ...
        ['Station %s not found in %s. Available: %s'], ...
        opts.station, opts.irrFile, strjoin(IrrDat.Station, ', '));
end
depInd = find(abs(IrrDat.Depth - opts.depth) < 1e-9, 1);
if isempty(depInd)
    % nearest depth, with a warning (grid is 10 m here, so this is a fallback)
    [~, depInd] = min(abs(IrrDat.Depth - opts.depth));
    warning('MSE:parEdFromPAR:nearestDepth', ...
        ['Requested reference depth %g m is not on the archive grid; ', ...
         'using nearest grid depth %g m.'], opts.depth, IrrDat.Depth(depInd));
end

profile = IrrDat.Data{stInd}(depInd, :);
valid = ~isnan(profile);
if sum(valid) < 10
    error('MSE:parEdFromPAR:noData', ...
        ['Reference profile %s @ %g m has only %d valid bands; cannot derive a shape.'], ...
        opts.station, IrrDat.Depth(depInd), sum(valid));
end
lamNative = IrrDat.Lambda(valid);
vals = profile(valid);

% Resample to the canonical grid; edge-extrapolate the instrument gaps at
% the blue edge (400-412 nm) and at 686 nm; clamp small negative values
% from interpolation to zero.
p = interp1(lamNative, vals, canonLam, 'linear', 'extrap');
nClamped = sum(p < 0);
p(p < 0) = 0;
if nClamped > 0
    warning('MSE:parEdFromPAR:clamped', ...
        ['%d band(s) below zero in the reference profile were clamped to 0.'], nClamped);
end
canonShape = p / sum(p);

%% Resample the shape to the requested grid (identity for 400:2:686)
if isequal(lambdaVec, canonLam)
    shape = canonShape;
else
    shape = interp1(canonLam, canonShape, lambdaVec, 'linear', 'extrap');
    shape(shape < 0) = 0;
    if sum(shape) <= 0
        error('MSE:parEdFromPAR:badGrid', ...
            ['Requested grid %g-%g nm yields a non-positive shape.'], ...
            min(lambdaVec), max(lambdaVec));
    end
    shape = shape / sum(shape);
end

%% Synthesize Ed
% 3.6: micromoles photons m^-2 s^-1 -> mmol photons m^-2 h^-1
Ed = (3.6 * PAR) * shape;

end
