function cfg = localConfig(chunkID)
%LOCALCONFIG Local (MacBook Pro M4) config for mse_batch.
%
%   cfg = localConfig()          % chunk 1
%   cfg = localConfig(3)         % chunk 3
%
% One shared code path with the AOBA-S jobs (mse_batch); only these values
% differ: a small local worker pool, a small chunk, and local_test outputs.
%
% The local env master is a small development file (NOT the 500k production
% array). Point it at any env master built by buildEnvMaster; the Phase 1
% regression/smoke tests build one from AMT13 data under
% data/output/local_test/ (see test/test_mse_batch.m).

if nargin < 1 || isempty(chunkID)
    chunkID = 1;
end

% Paths are relative to the checkout root; mse_batch cd's there first.
cfg.nWorkers = 10;               % 20261221: R2026b U3 PCT battery (test/pct_canary.m)
                                 % confirmed the local parfor path - MODE=ab ran mse_batch
                                 % serial vs 2-worker on real CSV rows with identical
                                 % field-level results, and MODE=scale verified a
                                 % 10-worker pool. R2026b still rejects a literal save()
                                 % in a parfor block (spurious transparency violation);
                                 % the committed code contains no such statement.
cfg.chunkID = chunkID;
cfg.nSamplesPerChunk = 20;       % small subset for local testing
cfg.envFile = 'data/output/local_test/env_master_local.mat';
cfg.outRoot = 'data/output/local_test/';
cfg.modelDir = 'data/GEM/StrMod';
cfg.progressEvery = 25;

end
