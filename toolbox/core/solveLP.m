function [solution hsSolOut]=solveLP(model,minFlux,params,hsSol)
% solveLP
%   Solves a linear programming problem
%
%   model         a model structure
%   minFlux       determines if a second optimization should be performed
%                 in order to get rid of loops in the flux distribution
%                 0: no such optimization is performed
%                 1: the sum of abs(fluxes) is minimized. This is the
%                 fastest way of getting rid of loops
%                 2: the square of fluxes is minimized. This tends to
%                 distribute fluxes across iso-enzymes, which results in a
%                 larger number of reactions being used
%                 3: the number of fluxes is minimized. This can result
%                 in the flux distributions that are the easiest to
%                 interpret. Note that this optimization can be very slow
%                 (opt, default 0)
%   params        parameter structure as used by optimizeWithLinprob
%                 (maxTime, printReport). Used for the main LP; passed on to
%                 getMinNrFluxes when minFlux==3 (opt)
%   hsSol         hot-start solution for the LP solver. The linprog backend
%                 (see optimizeWithLinprob) has no hot-start, so this input
%                 is accepted for compatibility but ignored (opt)
%
%   solution
%         f       objective value
%         x       primal (flux distribution)
%         stat    exit flag 
%                 1: the optimization terminated successfully
%                 0: the solution is feasible, but not necessarily optimal
%                -1: no feasible solution found
%                -2: solution found, but flux minimization failed
%         msg     string describing the status of the optimization
%   hsSolOut      solution to be used as hot-start solution (see the input
%                 parameters). Only used if minFlux is 0 or 1
%
%   Usage: [solution hsSolOut]=solveLP(model,minFlux,params,hsSol)
%
%   Rasmus Agren, 2013-07-16
%

if nargin<2
    minFlux=0;
end
if nargin<3
    params.relGap=0.4;
end
if nargin<4
    hsSol=[];
end

%Default return values
hsSolOut=[];
solution.x=[];
solution.f=[];
solution.stat=-1;

%Ignore the hot-start if the previous solution wasn't feasible
if isfield(hsSol,'prosta')
   if strfind(hsSol.prosta,'INFEASIBLE')
        hsSol=[];
   end
end
    
% Setup the problem to feed to the LP solver.
% double() casts: linprog (unlike MOSEK) requires double inputs, and
% integer-typed model fields (e.g. a uint8 c, as in the 2021-era .mat
% files) would otherwise saturate in model.c*-1 (uint8(1)*-1 == 0 on
% R2025b) before ever reaching the solver. Mirrors the casts in the
% MSEpy verification shim (tests/matlab/shim/solveLP.m).
prob=[];
prob.c=double(model.c(:))*-1;
prob.a=model.S;
prob.blc=double(model.b(:,1));
%If model.b has two column, then they are for lower/upper bound on the RHS
prob.buc=double(model.b(:,min(size(model.b,2),2)));
prob.blx=double(model.lb(:));
prob.bux=double(model.ub(:));

%Solve with the linprog backend (the MOSEK backend was removed; see
%optimizeWithLinprob and replaceMosek_plan.md). The hot-start solution
%hsSol is ignored by that backend, and there is no re-solve without
%hot-start since no hot-start is ever used.
res=optimizeWithLinprob(prob,params);

%Check if the problem was feasible and that the solution was optimal
[isFeasible isOptimal]=checkSolution(res);

%Return without solution if the problem was infeasible
if ~isFeasible
    solution.msg='The problem is infeasible';
    return;
end
if ~isOptimal
    solution.msg='The problem is feasible, but not necessarily optimal';
    solution.stat=0;
else
    %All is well
    solution.stat=1;
    solution.msg='Optimal solution found';
end

%Construct the output structure
if isfield(res.sol,'bas')
    solution.x=res.sol.bas.xx;
    if minFlux<=1;
        hsSolOut=res.sol.bas;
    end
    solution.f=res.sol.bas.pobjval;
else
    %Interior-point. This is not used at the moment
    solution.x=res.sol.itr.xx;
    solution.f=res.sol.itr.pobjval;
end

%If either the square, the number, or the sum of fluxes should be minimized
%then the objective function value should be fixed before another
%optimization. It is not correct to fix the reactions which participate in
%the objective function to their values in solution.x, as there can be
%multiple solutions with the same objective function value. In addition, this
%approach could result in numerical issues when several fluxes are fixed.
%Instead a new "fake metabolite" is added to the problem. This metabolite
%is produced by each reaction with the stoichiometry that reaction has in
%the objective function. The equality constraint of that "fake metabolite"
%is then set to be at least as good as the objective function value.
if minFlux~=0
    model.S=[model.S;prob.c'];
    model.mets=[model.mets;'TEMP'];
    
    %If the constraint on the objective function value is exact there is a
    %larger risk of numerical errors. However for the quadratic fitting
    %intervals are not allowed.
    %The relative slack is 1e-4 (it used to be 1e-6 in the MOSEK era): the
    %slack is the only margin between the objective constraint and the
    %optimal face, and its absolute size |f|*slack must stay above the LP
    %solver's feasibility tolerance. With the linprog backend (HiGHS,
    %feasibility tolerance ~1e-7) a 1e-6 relative slack gives margins of
    %only ~|f|*1e-6 (e.g. ~3e-8 for a growth rate of 0.03), which the
    %solver can declare infeasible; 1e-4 keeps the margin an order of
    %magnitude above the tolerance for any realistic |f|.
    if minFlux~=2
        if size(model.b,2)==1
            model.b=[model.b model.b];
        end
        if solution.f<0
            model.b=[model.b;[-inf solution.f*0.9999]];
        else
            model.b=[model.b;[-inf solution.f*1.0001]];
        end
    else
        model.b=[model.b;ones(1,size(model.b,2))*solution.f];
    end
    
    switch minFlux
        %The sum of fluxes should be minimized
        case 1
            %The objective-fix constraint of the sum-fluxes problem needs
            %an absolute margin above the solver's feasibility tolerance:
            %with the 1e-4 relative slack above, that margin is
            %|f|*1e-4, which drops below the tolerance (~1e-7) when
            %|f|<1e-3. In that regime the model is effectively
            %non-growing (the MSE pipeline reports growth < 1e-3 as NaN)
            %and the fluxes are numerically zero, so the loop-removal
            %step is skipped and the original fluxes are kept
            if abs(solution.f)>=1e-3
                %Convert the model to the irreversible format
                revRxns=find(model.rev);
                if ~isempty(revRxns)
                   iModel=convertToIrrev(model);
                else
                    iModel=model;
                end
                
                %Minimize all fluxes
                iModel.c(:)=-1;
                sol=solveLP(iModel);
                
                %Map back to reversible fluxes
                if sol.stat>=0
                    solution.x=sol.x(1:numel(model.c));
                    solution.x(revRxns)=solution.x(revRxns)-sol.x(numel(model.c)+1:end);
                else
                    fprintf('WARNING: Could not solve the problem of minimizing the sum of fluxes. Uses output from original problem\n');
                    solution.stat=-2;
                end
            end
        %The square of fluxes should be minimized. This only works when
        %there is no interval on the mass balance constraints (model.b is a
        %vector)
        case 2
%         if size(model.b,2)==1
%             qsol=solveQP(model,model.rxns,zeros(numel(model.lb),1));
%             %There is a problem that the solver seldom converges totally in this
%             %kind of minimization. Print a warning but use the fluxes
%             if any(qsol.x)
%                 solution.x=qsol.x;
%                 if qsol.stat==-1
%                     fprintf('WARNING: The quadratic fitting did not converge\n');
%                 end
%             else
%                 fprintf('WARNING: Could not solve the problem of minimizing the square of fluxes. Uses output from linear program\n');
%             end
%         else
%         	fprintf('WARNING: Cannot minimize square of fluxes when size(model.b,2)==2. Uses output from linear program\n');
%         end
        fprintf('WARNING: Quadratic solver currently not working. Uses output from original problem\n');
        solution.stat=-2;
        %The number of fluxes should be minimized. This is a MILP; MILP
        %solving was removed together with MOSEK, so this is expected to
        %fail. Degrade gracefully: warning + stat=-2
        % (see replaceMosek_plan.md)
        case 3
            try
                [qx,I]=getMinNrFluxes(model,model.rxns,params);
                qx(~I)=0;
                if any(I)
                    solution.x=qx;
                else
                    fprintf('WARNING: Could not solve the problem of minimizing the number of fluxes. Uses output from linear program\n');
                    solution.stat=-2;
                end
            catch ME
                fprintf('WARNING: Could not solve the problem of minimizing the number of fluxes. Uses output from linear program\n');
                solution.stat=-2;
            end
    end
end
end