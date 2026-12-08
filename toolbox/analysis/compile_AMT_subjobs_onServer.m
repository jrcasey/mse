%% Post processing on server
% Self-locating checkout root (previously hardcoded to ~/mse_AMT). This
% file lives two folders below the repo root (toolbox/analysis/), so three
% fileparts up from mfilename('fullpath') is the root. When MATLAB reads
% the file from stdin, mfilename is empty and the caller must have cd'd
% into the checkout, so pwd is the root.
wp = mfilename('fullpath');
if isempty(wp)
    rootPath = pwd;
else
    rootPath = fileparts(fileparts(fileparts(wp)));
end
if ~exist(fullfile(rootPath,'toolbox'),'dir')
    error('Cannot locate the MSE checkout root (looked in: %s).', rootPath);
end
cd(rootPath)
addpath(genpath(rootPath))
ResultsDirectory = '/nobackup1/jrcasey/';
load('data/output/Gridding.mat');
load('data/output/FileNames.mat');
load('data/output/CruiseData.mat');
load('data/output/PanGEM.mat');

[FullSolution] = get_AMT_Results_server(ResultsDirectory,PanGEM,FileNames,Gridding,CruiseData);

save('~/mse_AMT/data/output/FullSolution.mat','FullSolution');