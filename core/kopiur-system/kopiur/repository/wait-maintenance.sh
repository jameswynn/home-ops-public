#!/bin/sh
# Init container for kopia-b2-sync: block until no kopiur maintenance Job for
# ClusterRepository nas is active, so `sync-to --delete` never runs while
# maintenance compacts or deletes blobs. The schedules keep them apart
# (maintenance in UTC, sync 19:30); this covers a maintenance run that started
# on time but is still going. Jobs are named nas-q-<epoch> (quick) and
# nas-f-<epoch> (full). Gives up after 60 min: a failed run alerts
# (KubeJobFailed) and the next day's run catches up.
set -eu

# kubectl in this image ignores the projected service-account token and falls
# back to localhost:8080 (see longhorn replica-reaper); pass it explicitly.
SA=/var/run/secrets/kubernetes.io/serviceaccount
k() {
  kubectl --server="https://${KUBERNETES_SERVICE_HOST}:${KUBERNETES_SERVICE_PORT}" \
    --certificate-authority="${SA}/ca.crt" --token="$(cat "${SA}/token")" \
    --request-timeout=20s -n kopiur-system "$@"
}

i=0
while :; do
  # Fail closed: a failed or malformed listing must stop the run, never read as
  # "nothing running". Kept out of a pipeline because sh has no pipefail.
  if ! jobs="$(k get jobs -o json)"; then
    echo "cannot list jobs in kopiur-system; not syncing" >&2
    exit 1
  fi
  if ! active="$(printf '%s' "${jobs}" | jq -er '[.items[]
    | select(.metadata.name | test("^nas-[qf]-"))
    | select((.status.active // 0) > 0) | .metadata.name] | join(",")')"; then
    echo "unexpected job list; not syncing" >&2
    exit 1
  fi
  [ -z "${active}" ] && { echo "no kopiur maintenance running"; exit 0; }
  i=$((i + 1))
  [ "${i}" -gt 60 ] && { echo "maintenance still running after 60m: ${active}" >&2; exit 1; }
  echo "waiting for kopiur maintenance: ${active}"
  sleep 60
done
