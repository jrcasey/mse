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
cfg.nWorkers = 1;                % plan target is 10 on this 14-core machine, but the
                                 % local R2025b PCT is broken (parfor body with save ->
                                 % spurious transparency violation); serial until the
                                 % AOBA-S canary confirms PCT on R2026b, then restore 10
cfg.chunkID = chunkID;
cfg.nSamplesPerChunk = 20;       % small subset for local testing
cfg.envFile = 'data/output/local_test/env_master_local.mat';
cfg.outRoot = 'data/output/local_test/';
cfg.modelDir = 'data/GEM/StrMod';
cfg.progressEvery = 25;

end
