%BENCH_PHASE2 Phase 2 benchmark: per-point t_run distribution on LX hardware.
%
% Runs mse_batch over a 30-sample x 10-strain (300-point) production-shaped
% subset at the production worker count (63), then reads Solution.runtime
% from every grid point and reports median/p95/p99/mean/min/max plus the
% failure tally. The per-point runtime is recorded by mse_batch's own
% processGridPoint (Solution.runtime = tic/toc around the runMSE call) -
% i.e. the exact production code path, including the env pre-validation
% guard and its fast-fail behavior.
%
% The 30 benchmark samples are spread across the full 500k CSV
% (indices round(linspace(1,500000,30)); see envMeta.sourceCsv in the
% master's provenance), so the t_run distribution samples the full
% environment range rather than one corner of the hull. The 10 strains
% are spread across the 69-strain list and include MIT1303 (48) and
% MIT1320 (49) to exercise the TCorr(1) StrMod5_growth path (20261224).
%
% Called from test/aoba_bench_p2.sh (the job cd's into the checkout
% root first):
%   matlab -batch "addpath(genpath(pwd)); run('test/bench_phase2.m')"
%
% Output contract: one greppable line
%   BENCH_P2_DONE n=300 ok=<n> failures=<n> wall=<s>s median=<s>s
%   p95=<s>s p99=<s>s mean=<s>s min=<s>s max=<s>s
% The sizing inputs for submit_aoba.sh / aobaConfig.m (samples per
% chunk, elapstim_req, job count, cost) are computed from median +
% p95 per the Sizing & cost model table in aoba_s_deployment_plan.md.

addpath(genpath(pwd));

masterFile = '/uhome/a02127/mse_bench/bench_master30.mat';
outRoot    = '/uhome/a02127/mse_bench/Solution';

cfg = struct;
cfg.nWorkers = 63; % production worker count (core 0 reserved on LX)
cfg.chunkID = 1;
cfg.nSamplesPerChunk = 30;
cfg.envFile = masterFile;
cfg.outRoot = outRoot;
cfg.modelDir = 'data/GEM/StrMod';
cfg.strSubset = [1, 8, 16, 24, 32, 40, 48, 49, 57, 65];
cfg.progressEvery = 25;

nSamples = cfg.nSamplesPerChunk;
nStr = numel(cfg.strSubset);

tWall = tic;
failures = mse_batch(cfg);
wallSec = toc(tWall);

% Per-point runtimes from the Solution files (globalIdx spans the 30-
% sample master: (strain-1)*30 + sample).
rts = NaN(nStr * nSamples, 1);
nOk = 0;
for si = 1:nStr
    s = cfg.strSubset(si);
    for j = 1:nSamples
        k = (si-1) * nSamples + j;
        gIdx = (s-1) * nSamples + j;
        f = fullfile(outRoot, 'Solution', '1', sprintf('Solution_%d.mat', gIdx));
        if exist(f, 'file')
            rts(k) = load(f, 'Solution').Solution.runtime;
            nOk = nOk + 1;
        end
    end
end

rtsF = rts(isfinite(rts));
fprintf('BENCH_P2_DONE n=%d ok=%d failures=%d wall=%.1fs median=%.1fs p95=%.1fs p99=%.1fs mean=%.1fs min=%.1fs max=%.1fs\n', ...
    numel(rts), nOk, numel(failures), wallSec, median(rtsF), prctile(rtsF, 95), ...
    prctile(rtsF, 99), mean(rtsF), min(rtsF), max(rtsF));
