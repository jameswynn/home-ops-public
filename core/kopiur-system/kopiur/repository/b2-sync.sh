#!/bin/sh
# Off-site copy of the kopiur repository (NFS, /volume1/kopia on the NAS) to a
# Backblaze B2 bucket, as a native kopia repository: any machine with the B2
# key and the repository password can `kopia repository connect s3` (B2's S3
# endpoint) and restore straight from it. See operations.md "Off-site kopia
# copy (B2)". kopia's native `b2` backend is deprecated; the S3 backend reads
# the same objects (verified 2026-12-01: same Unique ID, identical restore).
set -eu

export KOPIA_CONFIG_PATH=/tmp/kopia/repository.config
export KOPIA_CACHE_DIRECTORY=/tmp/kopia/cache
export KOPIA_LOG_DIR=/tmp/kopia/logs
export KOPIA_CHECK_FOR_UPDATES=false

# --readonly: this client never writes to the source repository (the NFS
# volume is mounted read-only too); kopiur's movers and maintenance own it.
kopia repository connect filesystem --path=/repo --readonly

# Blob-level copy of everything missing in B2. kopia blobs are immutable, so
# after the first full upload each run only sends what kopiur wrote since.
# --delete removes blobs that maintenance deleted from the source; the bucket's
# lifecycle rule keeps those for 30 days, so a bad delete is recoverable.
# --must-exist stops a run from seeding an empty (wrong or wiped) bucket: the
# first, seeding run is done by hand with KOPIA_B2_SEED=true (see the runbook).
must_exist=--must-exist
[ "${KOPIA_B2_SEED:-false}" = "true" ] && must_exist=

# shellcheck disable=SC2086
kopia repository sync-to s3 \
  --bucket="${KOPIA_B2_BUCKET}" \
  --endpoint="${KOPIA_B2_S3_ENDPOINT}" \
  --access-key="${KOPIA_B2_KEY_ID}" \
  --secret-access-key="${KOPIA_B2_KEY}" \
  --delete \
  --parallel=8 \
  ${must_exist}

kopia repository disconnect

# Prove the copy is usable. sync-to lists source blobs first and skips one that
# disappears before it is copied (maintenance compaction), still exiting 0. The
# schedule keeps it clear of maintenance; this catches anything that slips
# through: connect to the B2 copy read-only and check that every snapshot's
# contents are indexed and their pack blobs exist (no file data downloaded).
export KOPIA_CONFIG_PATH=/tmp/kopia/b2.config
export KOPIA_CACHE_DIRECTORY=/tmp/kopia/b2-cache
kopia repository connect s3 \
  --bucket="${KOPIA_B2_BUCKET}" \
  --endpoint="${KOPIA_B2_S3_ENDPOINT}" \
  --access-key="${KOPIA_B2_KEY_ID}" \
  --secret-access-key="${KOPIA_B2_KEY}" \
  --readonly
kopia snapshot verify --verify-files-percent=0 --parallel=8
kopia repository disconnect
