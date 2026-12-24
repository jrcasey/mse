%PARFOR_SCHED_PROBE A/B: single large parfor vs many small parfor waves.
% Phase 2 wave-quantization check on LX (63 workers), 20261224.
%
% mse_batch's progressEvery batching runs ceil(nIters/progressEvery)
% separate parfors; with progressEvery=25 and 63 workers each wave uses
% only 25 of 63 workers (the other 38 idle until the wave's slowest
% point). This probe compares, on the LX node:
%   A: 12 parfors x 25 iterations of pause(10)  (progressEvery=25 shape)
%   B: 1 parfor x 300 iterations of pause(10)   (progressEvery>=300 shape)
% against the ideal n*T/63. Output contract:
%   SCHED_PROBE_DONE n=300 T=10 ideal=<s> A_12x25=<s> B_single=<s>
%   A_over_ideal=<x> B_over_ideal=<x>

pool = parpool('local', 63);
T = 10; % pause seconds per iteration
n = 300;

tA = tic;
for b = 1:(n/25)
    parfor j = 1:25
        pause(T);
    end
end
wallA = toc(tA);

tB = tic;
parfor j = 1:n
    pause(T);
end
wallB = toc(tB);

ideal = n * T / 63;
fprintf('SCHED_PROBE_DONE n=%d T=%d ideal=%.1fs A_12x25=%.1fs B_single=%.1fs A_over_ideal=%.2f B_over_ideal=%.2f\n', ...
    n, T, ideal, wallA, wallB, wallA / ideal, wallB / ideal);
delete(pool);
