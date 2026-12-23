function AcclimatedParams = getPhysiologicalParams(model)

%% Description
% Compute physiological parameters that are used in Darwin from the
% acclimated model. This includes Ks, Vmax, Pmax, Ik, alpha, QY, Kresp, 
% Kexudation, PAR_min. 
% Ks and Vmax were already calculated during the TpOpt step, so those are
% separately stored in Solution structure.

%%%%%%%%%%%%% Photosynthesis-Irradiance parameters %%%%%%%%%%%%%
nIrr = 100;
PARVec = linspace(0,1000,nIrr); % mumol photons m-2 s-1
PARVec = PARVec.* 3.6; % mmol photons m-2 h-1
for a = 1:nIrr
    PImod = model;
    PImod.ub





end
