clear
close all

%% MSE Batch Setup - surrogateDarwin
% Prepare MSE for batch run (local or on AOBA-S) of the surrogateDarwin
% environmental state samples. 

% Defines directories, filenames, gridding parameters, and various options
% to set up a batch run. Loads and formats environmental data to match the
% gridding.

% Steps required to set up a run:
% Filenames - define paths to data, models, databases, and outputs
% Optimization options - define step sizes, tolerances, etc for the solvers
% Other options - there are a few other miscellaneous parameters to attend
% to

% Saves FileNames, Gridding, CruiseData, and Options structures to ~/data/output folder


% John R. Casey
% 20261214

%% Change directory
% Self-locating checkout root (previously hardcoded to a Mac path). This
% file lives two folders below the repo root (toolbox/wrappers/), so three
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
% make sure the toolbox is in Matlab's path
addpath(genpath(rootPath));

%% Version
version = strcat({'_v'},datestr(date,'yyyymmdd'));

%% Data, config, output, error paths (save a copy of this to the server)
% These files are required to run MSE

FileNames = struct;
% Current PanGEM
FileNames.PanGEM_Path = 'data/GEM/PanGEM.mat';
% Organism database
FileNames.orgDB_Path = 'data/db/orgDatabase.csv';
% Current strain models
FileNames.StrMod_Path = 'data/GEM/StrMod.mat';
% List of strains to be analyzed
FileNames.strainList_Path = 'data/db/strainList.mat';
% Current OGTDat
FileNames.OGTDat_Path = 'data/db/OGTDat.csv';
% TpDat path
FileNames.TpDat_fileName = 'data/db/TpDat.csv';
% PhysOpt and PigOpt constraints path
FileNames.PhysOptPigOptConstraints_fileName = 'data/db/BOFConstraints.csv';
% PigDB path
FileNames.PigDB_fileName = 'data/db/AbsorptionDatabase.csv';
% Environmental data
FileNames.EnvDB_filename = 'data/envData/hitandrun_samples_6d.csv';
% Destination for solution
FileNames.destination_fileName = strcat(rootPath,"_",version,'.mat');

%% Save and output options

Options = struct;
Options.saveSolution = true;
Options.saveStrMod = false;

%% Optimization solver options

Options.maxIter_TpOpt = 1000; % maximum iterations for TpOpt algorithm
Options.maxIter_physOpt = 1000; % maximum iterations for PhysOpt algorithm
Options.stepTol_TpOpt = 1e-8; % step tolerance for TpOpt algorithm

%% Other options

Options.fmax = 0.085; % maximum coverage of cell surface area by transporters (proportion; see Casey and Follows, 2020 Plos CompBio)

%% Import environmental data

% Some notes:
% - nutrient concentrations should be in nM
% - temperature is in degrees C
% - Spectral downwelling irradiance should be in W m-2 (nm bandwidth)-1

% --- Import (no header; 500000 x 6; column order NO3 NO2 NH4 PO4 THETA PAR) ---
sampledData = csvread('data/hitandrun_samples_6d_bak.csv');

% --- Reverse the pipeline's ln transform; convert umol/L (uM) -> nmol/L (nM) ---
% Nutrients (cols 1:4) were stored as log(umol/L); THETA [degC] and
% PAR [umol photons m^-2 s^-1] were passed through linearly.
%   nM = 1000 * exp(ln(uM))        (1 umol/L = 1000 nmol/L)
sampledData(:,1:4) = 1000 .* exp(sampledData(:,1:4));

% S is now in physical units:
%   col 1-4: NO3, NO2, NH4, PO4   [nM]
%   col 5:   THETA                [degC]
%   col 6:   PAR                  [umol photons m^-2 s^-1]

%% Import spectral irradiance
% load and format HyperPro profiles
load(FileNames.IrrDat_fileName);
[IrrDat2] = standardizeIrr(IrrDat,Gridding.lambdaVec,Gridding.depthVec); %mmoles photons m-2 h-1 bandwidth*nm-1
IrrDat3 = reshape([IrrDat2{:}],numel(Gridding.depthVec),numel(Gridding.lambdaVec),numel(IrrDat2));
CruiseData.IrrDat = IrrDat3;
CruiseData.PAR = squeeze(nansum(IrrDat3,2))';

%% Parse strain models and save to data/GEM/StrMod/ folder

load(FileNames.StrMod_Path);
for a = 1:Gridding.nStr
    strName = Gridding.strNameVec{a};
    mod = StrMod.(strName);
    mod.id = strName;
    save(strcat('data/GEM/StrMod/',strName,'.mat'),'mod');
end

%% Save to output folder

save('data/output/Gridding.mat','Gridding');
save('data/output/FileNames.mat','FileNames');
save('data/output/Options.mat','Options');
save('data/output/CruiseData.mat','CruiseData');

