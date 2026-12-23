function cfg = aobaConfig(chunkID)
%AOBA_CONFIG AOBA-S LX (NQSV) server config for mse_batch.
%
%   cfg = aobaConfig(chunkID)
%
% Called from the qsub job script (submit_aoba.sh) via:
%   matlab -batch "mse_batch(aobaConfig(<chunkID>))"
%
% The job script cd's into the checkout root before launching MATLAB, so
% relative paths below resolve against the repo checkout on sfront.
%
% ---- Run configuration (edit per run; submit_aoba.sh must match) ----
ProjectCode = 'TODO_project';  % billing project from `project` on sfront (Phase 0)
runTag = '_v20261216';         % _v<yyyymmdd>; must match the env master's tag
nSamplesPerChunk = 2000;       % placeholder until the Phase 2 benchmark fixes it
nWorkers = 63;                 % LX jobs get cores 1-63 (core 0 reserved by the
                               % cluster; cpuset 1-63, cfs_quota unlimited -
                               % canary 0a3, req 485828, 20261223: 63-worker
                               % parfor wall 0.49s). OMP_NUM_THREADS=1 in job.
% -----------------------------------------------------------------------

shortRoot = fullfile('/short', ProjectCode, 'mse', runTag);
envFile = fullfile(shortRoot, 'env_master.mat');

cfg.nWorkers = nWorkers;
cfg.chunkID = chunkID;
cfg.nSamplesPerChunk = nSamplesPerChunk;
cfg.envFile = envFile;
cfg.outRoot = shortRoot;
cfg.modelDir = 'data/GEM/StrMod';
cfg.progressEvery = 25;

end
