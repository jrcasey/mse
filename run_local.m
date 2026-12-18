%% run_local
% Local test harness for the MSE batch pipeline. Runs the exact same code
% path as the AOBA-S LX jobs (mse_batch), with the local config
% (10 workers, small chunk, data/output/local_test/ outputs):
%
%   run_local          % chunk 1
%   run_local(3)       % chunk 3
%
% Prerequisite: an env master at data/output/local_test/env_master_local.mat
% (build one with buildEnvMaster pointed at a small CSV, or let
% test/test_mse_batch.m build one from AMT13 data).

% Self-locating checkout root (this file lives at the repo root)
wp = mfilename('fullpath');
if isempty(wp)
    rootPath = pwd;
else
    rootPath = fileparts(wp);
end
cd(rootPath)
addpath(genpath(rootPath));

chunkID = 1;
if nargin >= 1
    chunkID = varargin{1};
end

cfg = localConfig(chunkID);
mse_batch(cfg);
