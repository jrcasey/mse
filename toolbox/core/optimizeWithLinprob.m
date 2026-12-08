function res=optimizeWithLinprob(prob,params)
% optimizeWithLinprob
%   Solves a MOSEK-style LP with the MATLAB Optimization Toolbox
%   linprog (dual simplex) and returns a synthetic MOSEK-style result
%   structure ("dual contract": MOSEK fields plus res.stat), so that
%   RAVEN's checkSolution works on both RAVEN 2.0 (reads res.sol.bas.*)
%   and RAVEN >= 2.11 (reads res.stat) without forking it.
%
%   prob      MOSEK-style problem structure:
%                   c   objective (minimized), nRxns x 1
%                   a   metabolite stoichiometry matrix S (nMets x nRxns)
%                   blc lower bounds on S*x (nMets x 1)
%                   buc upper bounds on S*x (nMets x 1)
%                   blx lower bounds on x (empty => -inf)
%                   bux upper bounds on x (empty => +inf)
%                   ints  integer variables. NOT supported: MILP solving
%                         was removed together with MOSEK
%   params    options structure, any of the following fields (all optional):
%                   maxTime     maximal running time in minutes
%                               (default 600, i.e. 10 h, Mosek-era default)
%                   printReport true to print the solver report
%                   relGap      ignored (LP only, no integer gap)
%
%   res       synthetic result structure:
%                   sol.bas.xx     flux vector (nRxns x 1)
%                   sol.bas.pobjval objective value (minimized c'*x)
%                   sol.bas.prosta  problem status string
%                                   (contains 'INFEASIBLE' iff infeasible)
%                   sol.bas.solsta  solution status string
%                                   (contains 'OPTIMAL' iff optimal)
%                   sol.bas.y      metabolite duals, synthesized as zeros
%                                   (shadow prices are not reported by
%                                   linprog's simplex; consumers such as
%                                   hsSolOut.y keep working, see replaceMosek_plan.md)
%                   rcode, rcodestr, rmsg   MOSEK-style error fields
%                   stat          1: optimal, 2: feasible but not optimal,
%                                 0: infeasible/other (read by the RAVEN
%                                 >= 2.11 rewrite of checkSolution)
%
%   Usage: res=optimizeWithLinprob(prob,params)
%
%   J. Casey, 2026 (replaces the mosekopt call in solveLP.m, see
%   replaceMosek_plan.md)
%

% MILP guard: binary/integer variables are not supported without MOSEK
if isfield(prob,'ints')
    error('MILP solving was removed together with MOSEK; use minFlux=0 or 1');
end

%
% 1. Translate to the linprog form used by modern RAVEN's own solveLP:
%    append one auxiliary variable per metabolite so the interval
%    constraints blc <= S*x <= buc become box bounds on the auxiliaries.
%    No row-splitting of inequality rows is needed.
%
if isfield(prob,'a') && ~isempty(prob.a)
    nMets=size(prob.a,1);
else
    nMets=0;
end
nRxns=numel(prob.c);

%Variable bounds on the fluxes (empty => unbounded)
if isfield(prob,'blx') && ~isempty(prob.blx)
    blx=full(prob.blx);
else
    blx=-inf(nRxns,1);
end
if isfield(prob,'bux') && ~isempty(prob.bux)
    bux=full(prob.bux);
else
    bux=inf(nRxns,1);
end

f=[prob.c;zeros(nMets,1)];
if nMets>0
    %Sparse prob.a passes through as a sparse Aeq; a dense prob.a yields
    %a dense Aeq (concatenation rules), as with MOSEK
    Aeq=[prob.a -eye(nMets)];
    beq=zeros(nMets,1);
    lb=[blx;full(prob.blc)];
    ub=[bux;full(prob.buc)];
else
    Aeq=[];
    beq=[];
    lb=blx;
    ub=bux;
end

%
% 2. Options (R2019a-compatible; built inline instead of getMILPParams,
%    which was Mosek-specific). dual-simplex mirrors the old
%    MSK_OPTIMIZER_FREE_SIMPLEX choice. relGap is ignored for an LP.
%
maxTime=36000; %seconds (10 h, Mosek-era default)
if isfield(params,'maxTime')
    maxTime=params.maxTime*60;
end
displayMode='off';
if isfield(params,'printReport') && params.printReport
    displayMode='iter';
end
opts=optimoptions('linprog','Display',displayMode,'MaxTime',maxTime);
%Prefer the dual simplex (mirrors the old MSK_OPTIMIZER_FREE_SIMPLEX
%choice). The option value is 'dual-simplex' on the legacy solvers (the
%R2019a target, per job2.sh) but 'dual' on modern, HiGHS-based linprog.
%Try each and fall back to the solver default.
for alg={'dual-simplex','dual'}
    try
        opts=optimset(opts,'Algorithm',alg{1});
        break;
    catch
    end
end

%
% 3. Solve
%
%The 7-argument call is valid on both the R2019a legacy linprog (where
%the x0 and nonlcon slots are omitted) and the modern, HiGHS-based
%linprog (which removed those slots entirely)
[x,fval,exitflag]=linprog(f,[],[],Aeq,beq,lb,ub,opts);

%
% 4. Synthesize the MOSEK-style result (dual contract, see header).
%    Exit flag mapping: the plan (replaceMosek_plan.md) gives the target
%    semantics; the flags below follow the documented R2019a legacy
%    linprog table, where 4/-4 = infeasible and -101 = numeric error
%    (the plan's draft table had 4/-4 as "numeric error" and 3/-3 as
%    "unbounded" - corrected here; re-verify empirically on R2019a via
%    test/linprobdiag.m, tests 5 and 7).
%
%x contains the fluxes plus the auxiliary variables. On failure (e.g.
%infeasibility) linprog may return a scalar NaN or an empty x; report
%NaNs so downstream code sees "no solution"
if numel(x)==nRxns+nMets
    fluxes=x(1:nRxns);
else
    fluxes=NaN(nRxns,1);
end
prosta='MSK_PRO_STA_AT_UPPER_LEVEL';
solsta='MSK_SOL_STA_OPTIMAL';
rcode=0;
rcodestr='MSK_RES_OK';
rmsg='Optimal solution found';
stat=1;
switch exitflag
    case 1
        %All is well; defaults above
    case {2,5,-2,-5}
        %Iteration/time limit: no reliable solution; report as infeasible
        prosta='MSK_PRO_STA_INFEASIBLE';
        solsta='MSK_SOL_STA_INFEASIBLE';
        rcode=1;
        rcodestr='MSK_RES_ERR_INFEASIBLE';
        rmsg=['Optimization stopped at the iteration or time limit ' ...
              '(linprog exit flag ',num2str(exitflag),'); no reliable ' ...
              'solution reported.'];
        stat=0;
    case {3,-3}
        %Treated as infeasible; unbounded (if that is what it was) is
        %reported the same way, as with MOSEK
        prosta='MSK_PRO_STA_INFEASIBLE';
        solsta='MSK_SOL_STA_INFEASIBLE';
        rcode=1;
        rcodestr='MSK_RES_ERR_INFEASIBLE_OR_UNBOUNDED';
        rmsg=['Optimization stopped because the problem may be unbounded ' ...
              '(linprog exit flag ',num2str(exitflag),').'];
        stat=0;
    case -1
        %Stopped for other reasons: feasible but not necessarily optimal
        solsta='MSK_SOL_STA_ITERATION_LIMIT';
        prosta='MSK_PRO_STA_FEASIBLE';
        rcode=0;
        rcodestr='MSK_RES_OK';
        rmsg=['Optimization stopped for other reasons (linprog exit flag -1); ' ...
              'the solution is feasible but not necessarily optimal.'];
        stat=2;
    case {4,-4}
        %Infeasible problem (R2019a legacy linprog) or infeasible/unbounded
        %(modern, HiGHS-based linprog)
        prosta='MSK_PRO_STA_INFEASIBLE';
        solsta='MSK_SOL_STA_INFEASIBLE';
        rcode=1;
        rcodestr='MSK_RES_ERR_INFEASIBLE';
        rmsg=['The problem is infeasible (or unbounded) (linprog exit ' ...
              'flag ',num2str(exitflag),').'];
        stat=0;
    case -101
        %Numeric error (R2019a legacy linprog); treated as infeasible
        prosta='MSK_PRO_STA_INFEASIBLE';
        solsta='MSK_SOL_STA_INFEASIBLE';
        rcode=1;
        rcodestr='MSK_RES_ERR_NUMERIC';
        rmsg=['A numeric error occurred during optimization (linprog exit ' ...
              'flag ',num2str(exitflag),').'];
        stat=0;
    otherwise
        %Any other flag (e.g. -100 infeasible initial point): report as
        %infeasible/other
        prosta='MSK_PRO_STA_INFEASIBLE';
        solsta='MSK_SOL_STA_INFEASIBLE';
        rcode=1;
        rcodestr='MSK_RES_ERR_OTHER';
        rmsg=['Optimization failed (linprog exit flag ' ...
              num2str(exitflag),'); no reliable solution reported.'];
        stat=0;
end

res=struct;
res.sol.bas.xx=full(fluxes);
res.sol.bas.pobjval=fval;
res.sol.bas.prosta=prosta;
res.sol.bas.solsta=solsta;
%Synthesized duals: linprog's simplex does not return the metabolite
%simplex multipliers. Consumers of hsSolOut.y (shadow prices) get zeros;
%shadow-price analyses are therefore uninformative (accepted decision).
res.sol.bas.y=zeros(nMets,1);
res.rcode=rcode;
res.rcodestr=rcodestr;
res.rmsg=rmsg;
res.stat=stat;
end
