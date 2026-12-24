#!/bin/bash
# transfer_chunks.sh — pull completed MSE chunk Solution dirs from AOBA-S
# LX to a local directory as per-chunk tarballs.
#
# WHY tarballs: the raw set is 34.5M individual ~30 KB .mat files
# (117,300 per 1700-sample chunk); per-file scp would take days. A
# sequential tar stream of one chunk (~3.4 GB) transfers in ~50 s on the
# measured ~1 Gbps sfront<->Mac link (20261224: 570 MB in 5 s); the whole
# 1 TB raw set is ~16 min.
#
# Run from the Mac (NOT on sfront); uses the `Aoba-sfront` ssh alias.
# Idempotent — safe to rerun:
#   - chunks whose tarball is already local are skipped
#   - an existing tarball on LX is reused (no re-tar)
#   - a failed scp leaves the tarball on LX; rerun resumes from there
# Raw .mat files stay on LX after transfer (user decision 20261224: keep
# the full result set there).
#
#   bash transfer_chunks.sh <localDir> [chunkID ...]
#
#   <localDir>  destination for Solution_chunk<N>.tar (created if needed)
#   chunkID ... chunk ids to fetch (default: all 295)
#
# Expand on the NAS from the target results root:
#   tar -xf Solution_chunk<N>.tar      # recreates <chunkID>/Solution_*.mat
#
# Run-specific settings below must match toolbox/wrappers/aobaConfig.m.

set -u

LOCAL_DIR=${1:?usage: bash transfer_chunks.sh <localDir> [chunkID ...]}
shift 2>/dev/null || true

HOST=Aoba-sfront
RUNTAG=${RUNTAG:-_v20261224}     # must match aobaConfig.m runTag
ROOT=/uhome/a02127/mse_prod${RUNTAG}
STRAINS=69
NPER_CHUNK=1700                  # must match aobaConfig.m nSamplesPerChunk
NSAMPLES=500000
NCHUNKS=295

if [ $# -gt 0 ]; then
    CHUNKS="$*"
else
    CHUNKS=$(seq 1 $NCHUNKS)
fi

mkdir -p "$LOCAL_DIR"

for c in $CHUNKS; do
    start=$(( (c - 1) * NPER_CHUNK + 1 ))
    if [ "$start" -gt "$NSAMPLES" ]; then
        echo "chunk $c: beyond sample $NSAMPLES — skip"
        continue
    fi
    n=$NPER_CHUNK
    [ $(( start + n - 1 )) -gt $NSAMPLES ] && n=$(( NSAMPLES - start + 1 ))
    expected=$(( STRAINS * n ))
    tarball="Solution_chunk${c}.tar"

    if [ -f "$LOCAL_DIR/$tarball" ]; then
        echo "chunk $c: tarball already local — skip"
        continue
    fi

    nfiles=$(ssh "$HOST" "find ${ROOT}/Solution/${c} -name 'Solution_*.mat' 2>/dev/null | wc -l" | tr -d '[:space:]')
    nfiles=${nfiles:-0}
    if [ "$nfiles" -eq 0 ]; then
        echo "chunk $c: no Solution files on LX yet (expected $expected) — skip (chunk not run?)"
        continue
    fi
    if [ "$nfiles" -lt "$expected" ]; then
        echo "chunk $c: WARN — $nfiles/$expected files present; chunk still running or has failures. Tarring what exists."
    fi

    ssh "$HOST" "mkdir -p ${ROOT}/transfer; [ -f ${ROOT}/transfer/${tarball} ] || tar -cf ${ROOT}/transfer/${tarball} -C ${ROOT}/Solution ${c}" \
        || { echo "chunk $c: tar FAILED — will retry next run"; continue; }

    scp -q "$HOST:${ROOT}/transfer/${tarball}" "$LOCAL_DIR/" \
        || { echo "chunk $c: scp FAILED — tarball kept on LX; rerun to resume"; continue; }

    ssh "$HOST" "rm -f ${ROOT}/transfer/${tarball}"
    echo "chunk $c: OK ($nfiles files)"
done

echo "done — tarballs in $LOCAL_DIR"
