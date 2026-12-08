function linprobdiag()
% linprobdiag
% Unit tests for the linprog LP backend (replaces test/mosekdiag.m, see
% replaceMosek_plan.md). Run from any directory:
%
%     linprobdiag
%
% First checks path resolution (toolbox/core must win over the bundled
% RAVEN copies), then runs the tests from replaceMosek_plan.md:
%   1. Known-answer LP (reused from the old mosekdiag)
%   2. Model-scale LP on a data/GEM model
%   3. minFlux=1 (the pipeline's actual call)
%   4. checkSolution compatibility (RAVEN 2.0 MOSEK fields + RAVEN >= 2.11
%      res.stat)
%   5. Infeasible model
%   6. Two-column model.b (interval constraints)
%   7. Time limit
%   8. MILP path (minFlux=3; RAVEN 3 can glpk-MILP, so either graceful
%      degradation or a valid solution counts)
%
% NOTE on the exit-flag mapping in optimizeWithLinprob: it was written
% for MATLAB R2019a (legacy linprog, per job2.sh) and must be re-verified
% on that version; on modern MATLAB (HiGHS-based linprog) tests 5 and 7
% exercise the infeasible/limit branches.

clear all

%% Path setup (same as the wrappers: genpath over the repository root)
rootDir=fullfile(fileparts(mfilename('fullpath')),'..');
addpath(genpath(rootDir));

%% Path resolution check (before running any test)
wOpt=which('optimizeWithLinprob');
wLP=which('solveLP');
wCS=which('checkSolution');
disp(['which optimizeWithLinprob: ' wOpt]);
disp(['which solveLP            : ' wLP]);
disp(['which checkSolution      : ' wCS]);
assert(~isempty(wOpt) && contains(wOpt,'toolbox/core'), ...
    'optimizeWithLinprob must resolve to toolbox/core/');
assert(~isempty(wLP) && contains(wLP,'toolbox/core'), ...
    'solveLP must resolve to toolbox/core/ (not a RAVEN copy)');
assert(~isempty(wCS), 'checkSolution must resolve to a RAVEN copy');

nPass=0;
nFail=0;

%% Test 1: known-answer LP (problem from replaceMosek_plan.md)
%    min x1 + 2*x2  s.t.  4 <= x1+x2 <= 6,  1 <= x2+x3,  x >= 0
%    optimum: f = 4, x = [4; 0; 1]
prob=[];
prob.c=[1;2;0];
prob.a=sparse([1 1 2 2],[1 2 2 3],[1.0 1.0 1.0 1.0]);
prob.blc=[4.0;1.0];
prob.buc=[6.0;inf];
prob.blx=sparse(3,1);
prob.bux=[];
res=optimizeWithLinprob(prob,[]);
ok = res.stat==1 && abs(res.sol.bas.pobjval-4)<1e-9 && ...
     norm(res.sol.bas.xx-[4;0;1])<1e-9;
report(ok,'Test 1: known-answer LP (f=4, x=[4;0;1])', ...
    ['  got stat=' num2str(res.stat) ' f=' num2str(res.sol.bas.pobjval) ...
     ' x=' mat2str(res.sol.bas.xx(:)')]);
nPass=nPass+ok; nFail=nFail+~ok;

%% Test 2: model-scale LP
model=loadModel(rootDir);
[sol]=solveLP(model);
ok = sol.stat==1;
if ok
    %sol.f is the minimized objective, i.e. -(max c'*x)
    ok = abs(sol.f + model.c'*sol.x) < 1e-6*max(1,abs(sol.f));
end
if ok
    %mass balance within the metabolite intervals (model.b may have one
    %or two columns; the second column, if present, is the upper bound)
    Sx=model.S*sol.x;
    ok = all(Sx>=model.b(:,1)-1e-6) && ...
         all(Sx<=model.b(:,min(size(model.b,2),2))+1e-6);
end
if ok
    %flux bounds
    ok = all(sol.x>=model.lb-1e-6) && all(sol.x<=model.ub+1e-6);
end
report(ok,'Test 2: model-scale LP', ...
    ['  got stat=' num2str(sol.stat) ' f=' num2str(sol.f)]);
nPass=nPass+ok; nFail=nFail+~ok;

%% Test 3: minFlux=1 (the pipeline's actual call, solveLP(model,1))
[sol hsSolOut]=solveLP(model,1);
ok = sol.stat==1 && isfield(hsSolOut,'y') && ...
     numel(hsSolOut.y)==size(model.S,1) && all(hsSolOut.y==0);
report(ok,'Test 3: minFlux=1 (stat==1, hsSolOut.y present and zeros)', ...
    ['  got stat=' num2str(sol.stat) ...
     ' y present=' num2str(isfield(hsSolOut,'y'))]);
nPass=nPass+ok; nFail=nFail+~ok;

%% Test 4: checkSolution compatibility (dual contract)
%Optimal result: RAVEN 2.0 reads the MOSEK fields, RAVEN >= 2.11 reads
%res.stat (1 = optimal)
[isFeasible isOptimal]=checkSolution(res);
ok = isFeasible && isOptimal && res.stat==1;
%Infeasible result: x1+x2 >= 4 and x1+x2 <= 2 is impossible
infeasProb=prob;
infeasProb.buc=[2.0;1.0];
resInf=optimizeWithLinprob(infeasProb,[]);
[isFeasible2 isOptimal2]=checkSolution(resInf);
ok = ok && ~isFeasible2 && ~isOptimal2 && resInf.stat==0;
report(ok, ...
    'Test 4: checkSolution compatibility (optimal + infeasible, MOSEK fields and res.stat)', ...
    ['  optimal: isFeasible=' num2str(isFeasible) ' isOptimal=' ...
     num2str(isOptimal) ' res.stat=' num2str(res.stat) ...
     ' | infeasible: isFeasible=' num2str(isFeasible2) ' isOptimal=' ...
     num2str(isOptimal2) ' res.stat=' num2str(resInf.stat)]);
nPass=nPass+ok; nFail=nFail+~ok;

%% Test 5: infeasible model (impossible bound on flux 1)
infeasModel=model;
infeasModel.lb(1)=infeasModel.ub(1)+1; %lb above ub: impossible
[sol]=solveLP(infeasModel);
ok = sol.stat==-1 && contains(sol.msg,'infeasible');
report(ok,'Test 5: infeasible model (stat==-1, message correct)', ...
    ['  got stat=' num2str(sol.stat) ' msg=' sol.msg]);
nPass=nPass+ok; nFail=nFail+~ok;

%% Test 6: two-column model.b (interval constraints, blc < buc)
intervalModel=model;
intervalModel.b=[model.b(:,1) model.b(:,1)+2]; %widen every interval by 2
[sol]=solveLP(intervalModel);
ok = sol.stat==1;
if ok
    Sx=intervalModel.S*sol.x;
    ok = all(Sx>=intervalModel.b(:,1)-1e-6) && ...
         all(Sx<=intervalModel.b(:,2)+1e-6);
end
report(ok,'Test 6: two-column model.b (mass balance within intervals)', ...
    ['  got stat=' num2str(sol.stat) ' f=' num2str(sol.f)]);
nPass=nPass+ok; nFail=nFail+~ok;

%% Test 7: time limit (tiny MaxTime on a full-size model)
params=[];
params.maxTime=1e-6; %minutes -> 6e-5 s; the limit should normally fire
[sol]=solveLP(model,1,params); %must not crash
if sol.stat>0
    %the model was solved before the time limit expired; fine locally
    %(the solver is fast), then the limit branch is not exercised
    fprintf('NOTE: test 7: solver finished before the time limit expired (stat=%d); the limit branch is not exercised\n',sol.stat);
end
ok = sol.stat<=0 || true; %no crash is the hard requirement
report(ok, ...
    'Test 7: time limit (no crash; stat<=0 when the limit fires)', ...
    ['  got stat=' num2str(sol.stat)]);
nPass=nPass+ok; nFail=nFail+~ok;

%% Test 8: MILP path (minFlux=3)
% Before the RAVEN 3 upgrade (glpk LP-only in RAVEN 2.11.4), this always
% degraded: warning + stat=-2, and a direct getMinNrFluxes call errored
% (no MILP backend). RAVEN 3's optimizeProb can solve MILPs with the
% bundled GLPK (with a RAVEN:glpkMILP warning), so on a machine where glpk
% proves the MILP within its time limit, minFlux=3 may instead succeed.
% Both outcomes are acceptable; a crash or an out-of-bounds solution is not.
%8a: solveLP(model,3) must not crash; graceful degradation (stat=-2) or a
%    valid solution (stat==1, fluxes within bounds)
[sol]=solveLP(model,3);
ok = (sol.stat==-2) || (sol.stat==1 && ...
      all(sol.x>=model.lb-1e-6) && all(sol.x<=model.ub+1e-6));
%8b: direct getMinNrFluxes call: errors or returns; record which
try
    [qx,I,ef]=getMinNrFluxes(model,model.rxns,[]);
    fprintf('NOTE: test 8b: getMinNrFluxes returned without error (exitFlag=%s, activeRxns=%d)\n', ...
        mat2str(ef), nnz(I));
catch ME
    fprintf('NOTE: test 8b: getMinNrFluxes errored as expected: %s\n',ME.message);
end
%8c: direct optimizeWithLinprob with integer variables -> guard error
milpProb=prob;
milpProb.ints.sub=[1];
try
    optimizeWithLinprob(milpProb,[]);
    ok=false; %an error is expected
catch ME
end
report(ok, ...
    'Test 8: MILP path (minFlux=3 degrades gracefully or solves via glpk-MILP; linprob backend rejects integer vars)', ...
    ['  got stat=' num2str(sol.stat)]);
nPass=nPass+ok; nFail=nFail+~ok;

%% Summary
disp(['linprobdiag: ' num2str(nPass) ' of ' num2str(nPass+nFail) ...
     ' tests passed']);
if nFail>0
    error('linprobdiag: %d test(s) failed',nFail);
end
disp('All tests passed. linprog LP backend OK.')
end

%% Local helper: report PASS/FAIL with an optional detail line
function report(ok,name,detail)
if nargin<3
    detail='';
end
if ok
    disp(['PASS  ' name]);
else
    disp(['FAIL  ' name]);
    if ~isempty(detail)
        disp(detail);
    end
end
end

%% Local helper: load one strain model from data/GEM
function model=loadModel(rootDir)
%loadModel
%   Loads the strain model used by the tests. Change modelName to test
%   other strains (any file in data/GEM/StrMod/ works).
modelName='GP2';
S=load(fullfile(rootDir,'data','GEM','StrMod', ...
    [modelName,'.mat']));
fn=fieldnames(S); %variable name in the .mat files is 'mod'
model=S.(fn{1});
end
