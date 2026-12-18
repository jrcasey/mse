%MATLAB_R2025B_FGETL_REPRO Minimal repro for the fgetl file-I/O memory runaway
% found during AOBA-S Phase 1 (R2025b U1, macOS 27.2.1, Apple Silicon).
%
% Symptom
%   After the fgetl loop below, one thread holds ~100% CPU and RSS grows
%   at ~250 MB/s, allocating uniform 3072 KB (3 MB) anonymous regions
%   (vmmap: thousands of exactly-3-MB Untagged regions, each with a small
%   ~4 KB Malloc companion), until the kernel OOM-kills the process
%   (exit 137). On a 48 GB machine the runaway is visible within ~15 s
%   and the process is killed at ~12 GB with a shell-side guard.
%
% Trigger (established by bisection, see docs/developmentPlans/
% activePlans/aoba_s_deployment_plan.md, Execution record, probes 12-17)
%   fgetl ramps UNLESS the same process fully wrote that exact file in
%   'w' mode. It ramps for:
%     - a file written by another process (shell), even as the process's
%       first file operation, and even after a .mat load;
%     - a file just append-written ('a') by the same process, same or
%       different file from a later append, immediate or delayed.
%   Verified safe under the same conditions: readlines, fread(fid,'*char'),
%   readtable, textscan, type (void), and fopen('r')/fclose without a read.
%
% Usage
%   Run matlab -batch "run('test/matlab_r2025b_fgetl_repro.m')" from the
%   repository root. The script writes its own input file with 'w' (the
%   safe case: prints SAFE) and then, in a second phase, demonstrates the
%   ramp by fgetl-ing a file written by a different process - guard with
%   the shell one-liner below or run under a memory limit:
%
%   ( while sleep 2; do rss=$(ps -o rss= -p $(pgrep -f 'Contents/MacOS/MATLAB' | head -1) 2>/dev/null | tr -d ' '); [ -n "$rss" ] && [ "$rss" -gt 12582912 ] && kill -9 $(pgrep -f 'Contents/MacOS/MATLAB'); done ) &
%
% The full bisection (probes 12-17) is recorded in the deployment plan;
% this file is the reduced repro for a MathWorks bug report.

%% Phase 1 (safe control): 'w'-written file, fgetl read-back
fCtl = tempname;
fid = fopen(fCtl, 'w');
fprintf(fid, '4\tLower and upper bounds must not be NaN.\n');
fprintf(fid, '18\tLower and upper bounds must not be NaN.\n');
fclose(fid);
fid = fopen(fCtl, 'r');
line = fgetl(fid);
nCtl = 0;
while ~isempty(line)
    nCtl = nCtl + 1;
    line = fgetl(fid);
end
fclose(fid);
fprintf('CONTROL fgetl of w-written file: %d lines read, no runaway so far\n', nCtl);
delete(fCtl);
pause(5);

%% Phase 2 (repro): append-write, then fgetl read-back of the same file
fRep = tempname;
fid = fopen(fRep, 'a');
fprintf(fid, '4\tLower and upper bounds must not be NaN.\n');
fprintf(fid, '18\tLower and upper bounds must not be NaN.\n');
fclose(fid);
fprintf('fgetl of append-written file follows (expected: runaway on R2025b U1 macOS)\n');
fid = fopen(fRep, 'r');
line = fgetl(fid);
nRep = 0;
while ~isempty(line)
    nRep = nRep + 1;
    line = fgetl(fid);
end
fclose(fid);
fprintf('UNEXPECTED: fgetl read %d lines without runaway (bug not present on this build)\n', nRep);
delete(fRep);
pause(300);
