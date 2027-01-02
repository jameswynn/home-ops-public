## Get All Images Using Docker Hub

```sh
kubectl get pods --all-namespaces -o jsonpath="{.items[*].spec['initContainers', 'containers'][*].image}" | tr -s '[[:space:]]' '\n' | grep -v '^(registry.k8s.io|quay.io|mirror.gcr.io|ghcr.io|lscr.io|dock.mau.dev|codeberg.org|code.forgejo.org|gcr.io|forgejo.ellis.link|public.ecr.aws)/' | sort | uniq -c
```

## Mounting a new NFS share from Synology

- Create a user and group in Synology. I called them both "k8s".
- Change the UID in /etc/passwd for k8s to 1000
- Change the GID in /etc/groups for k8s to 1000
- Create the new shared directory
- Give k8s user and group full access via Synology permissions
- chown the directory to 1000:1000
- chmod the directory to 755
- Via Synology Control Panel -> Shared Folder, edit the folder and change the NFS Permissions
  - Add 192.168.1.0/24, Read/Write, Map root to admin, Security: sys, Enable asynchronous, Allow users to access mounted subfolders

Now mount the folder. Ex via app-template:
```yaml
    persistence:
      data:
        type: nfs
        server: ${SECRET_NAS_URL}
        path: /volume1/garage-k8s/data
        globalMounts:
          - path: /data
```

## Loki queries hang / all Grafana Loki panels spin forever

Loki (`core/monitoring/loki`) runs in SimpleScalable mode with **Garage** as its
S3 object store. Three independent failures produce the same symptom — every
Loki-backed panel spins and even `GET /loki/api/v1/labels` times out (`http=000`):

1. **Garage storage is unhealthy.** Check the ingester flush path:
   ```sh
   kubectl -n monitoring logs loki-write-0 --since=10m | grep -iE "failed to flush|malformed|quorum|50[23]"
   ```
   Errors like `S3 PutObject 503 ... Could not reach quorum of 1 ... Sqlite:
   database disk image is malformed` mean Garage's metadata DB is corrupt / a
   node is down. Fix Garage first (`garage status`, repair/replace the bad node).

2. **`loki-read` is wedged even though Garage is healthy.** After a Garage
   outage the query-frontend↔scheduler↔querier queue can get stuck: new queries
   enqueue and are never serviced, so reads hang with **no error logs**. Confirm
   the store itself is fine — the ruler on `loki-backend` keeps running store
   queries at `status=200`:
   ```sh
   kubectl -n monitoring logs loki-backend-0 -c backend --since=5m | grep "status=200"
   ```
   If the backend queries fine but `loki-read` hangs, bounce the read tier
   (stateless, no data loss):
   ```sh
   kubectl -n monitoring rollout restart deployment/loki-read
   # if still stuck, also reset the scheduler tier:
   kubectl -n monitoring rollout restart statefulset/loki-backend
   ```

3. **The `loki-chunks` bucket is at its quota.** Garage is healthy, but every write is
   rejected and new logs are dropped. The `loki-write` pods go unready and log
   `AccessDenied: Forbidden: Bucket size quota is reached`. See
   [Garage bucket at its quota](#garage-bucket-at-its-quota).

## Garage bucket at its quota

`GarageBucketQuotaNearlyFull` fires at 80% of a bucket's quota and
`GarageBucketQuotaCritical` at 95%. At 100%, writes fail with `AccessDenied: Forbidden:
Bucket size quota is reached`; reads still work. Without the alerts it showed up as Loki
dropping logs or as `CNPGBackupStale` / `LastFailedArchiveTime`, on `postgresql`
(2026-11-04 and 2026-11-19 to 12-02) and `loki-chunks` (2026-11-14, 28 hours of logs lost).

At 80% there is time: do step 3 first, and raise the quota only if the growth is
legitimate. From 95%, follow the steps in order.

1. List usage per bucket:

   ```sh
   kubectl get garagebucket -A -o json | jq -r '.items[] | select(.spec.quotas.maxSize)
     | "\(.status.quotaUsage.sizePercent // 0)% of \(.spec.quotas.maxSize) \(.metadata.namespace)/\(.metadata.name)"' \
     | sort -rn
   ```

2. **Raise the quota first; retention cannot dig the bucket out.** Loki's compactor must
   write new index tables before it may delete a chunk, and that write is what the quota
   rejects. Set `spec.quotas.maxSize` in the app's `garage.yaml` and merge it. For Loki
   (`core/monitoring/loki/app/garage.yaml`), the ingesters then replay their WAL and go
   Ready on their own.
3. Find out what grew before treating the new quota as the fix. For `postgresql`, look for
   base backups that failed after uploading their data: barman's retention only deletes
   successful ones, so failed ones stay forever (46 GB on 2026-12-02). From a pod or
   machine with rclone configured for the bucket (credentials: Secret
   `default/postgresql-garage`):

   ```sh
   rclone size s:postgresql/<cluster>/base
   rclone cat s:postgresql/<cluster>/base/<id>/backup.info | grep '^status='
   # only when it prints status=FAILED:
   rclone purge s:postgresql/<cluster>/base/<id>
   # abort abandoned multipart uploads:
   rclone backend cleanup s:postgresql -o max-age=24h
   ```

   Never purge a backup with any other status; it may be part of the restore window.

`GarageBucketQuotaMetricsMissing` means a quota is not being watched. If it names a bucket,
garage-operator reports no usage for it: check `kubectl -n <ns> describe garagebucket <name>`
and the operator's log. If it says any bucket, all the metrics are gone. kube-state-metrics
reads one version of the `GarageBucket` CRD, and the metrics disappear when an operator
upgrade stops serving it. List the served versions, then update `version` in the
`customResourceState` config in `core/monitoring/kube-prometheus-stack/app/helm-release.yaml`:

```sh
kubectl get crd garagebuckets.garage.rajsingh.info \
  -o jsonpath='{range .spec.versions[*]}{.name}{" served="}{.served}{"\n"}{end}'
```

## Flux health check says `NotFound` for an object that exists

A Kustomization with `wait: true` or `healthChecks` fails every retry with
`health check failed ... timeout waiting for: [<Kind>/<ns>/<name> status: 'NotFound']`,
and its dependents stay on `dependency ... is not ready`. The object exists, and
the workloads and HelmReleases are healthy.

**Cause.** kustomize-controller looks objects up for health checks by kind only and
caches the API version it finds until it restarts. When a CRD upgrade stops serving
that version, every lookup returns 404, whatever `apiVersion` the manifest uses.
Which version gets cached depends on lookup order, so not every upgrade that drops a
version triggers it. Upstream bug, open and without a fix as of 2026-12-28 (v1.10.3):
[kustomize-controller#1817](https://github.com/fluxcd/kustomize-controller/issues/1817).

Seen 2026-12-28: garage-operator 0.10.0 stopped serving `GarageBucket` `v1alpha1`.
`loki` and `tempo` failed for three hours, blocking `alloy` and `smartctl-exporter`.

1. Confirm the object exists and a CRD version is no longer served:

   ```sh
   kubectl -n <ns> get <plural>.<group> <name>
   kubectl get crd <plural>.<group> \
     -o jsonpath='{range .spec.versions[*]}{.name}{" served="}{.served}{"\n"}{end}'
   ```

   If the object really is missing, this is a different problem: stop here.
2. Replace the controller pod. It is stateless; workloads are not touched, and every
   Kustomization reconciles again (about a minute):

   ```sh
   kubectl -n flux-system delete pod -l app=kustomize-controller
   ```

3. Confirm nothing is left (prints only the header):

   ```sh
   kubectl get ks -A | grep -v ' True '
   ```

**Never delete the object or its Kustomization to clear the error.** The Garage buckets
have `deletionPolicy: Delete`, so that can destroy the stored data.

These do not help: `flux reconcile` or a Helm retry (same process, same cache),
`healthCheckExprs` and the `DisableStatusPollerCache` feature gate (same lookup).

**Prevention.** When an upgrade's notes say an API version is no longer served, plan
step 2 right after it rolls out. A Kustomization that only needs its HelmRelease to be
ready can use `wait: false` and list just that in `healthChecks`; other kinds are then
never looked up, but nothing waits for them either. With `wait: true`, `healthChecks`
is ignored.

## HelmRelease stuck on `Stalled` / `RetriesExceeded`

The HelmRelease is `Ready=False` with `UpgradeFailed: ... timeout waiting for:
[Deployment/... status: 'InProgress']` and `Stalled=True RetriesExceeded`. Kustomizations
that depend on it stay not ready. The app itself is usually fine: its pod became ready
after Helm stopped waiting (5 minutes by default), often because of a slow image pull or a
node drain. Flux does not retry until the release's spec or chart changes.

1. List every stalled release; they tend to come in groups:

   ```sh
   kubectl get hr -A -o json | jq -r '.items[]
     | select(any(.status.conditions[]?; .type=="Stalled" and .status=="True"))
     | "\(.metadata.namespace) \(.metadata.name)"'
   ```

2. Check that the workload is healthy now (`kubectl -n <ns> get pods`). If it is not, fix
   that first (for pulls, see the next section); forcing just times out again. After a
   rollback the pods are healthy but on the old version.
3. Force one upgrade (`flux reconcile hr --force`):

   ```sh
   task cluster:hr-retry -- -n <ns> <name>
   ```

4. Still stalled, with nothing about the release in the helm-controller log? Set the
   annotations directly. Both must have the same value:

   ```sh
   t=$(date -u +%Y-%m-%dT%H:%M:%SZ)
   kubectl -n <ns> annotate hr <name> --overwrite \
     reconcile.fluxcd.io/requestedAt="$t" reconcile.fluxcd.io/forceAt="$t"
   ```

Don't rely on suspend/resume here: on 2026-11-14 it cleared one of four stalled releases,
and step 4 cleared the other three.

**Prevention.** If a release times out on routine updates, raise `spec.timeout`. Every
release in this repository retries, in one of two ways:

- `strategy.name: RetryOnFailure` tries again every 5 minutes without rolling back, and
  never stalls. Prefer it for an app that migrates its database on upgrade: a rollback
  would start the old version on the new schema.
- `remediation.retries: 3` rolls back between attempts, and stalls after the last one.

## Image pull fails with `not found`, but the image exists

A pod sits in `ImagePullBackOff` on a new image, and the error is a 404 or `not found`.
Nodes try Spegel, then zot on the NAS, then the upstream registry. Spegel answers 404
straight away when no other node has the image. zot does not answer until it has copied
every layer, so a large new image makes containerd give up while waiting. It then reports
Spegel's 404 and never tries upstream. Common after merging many image updates at once
(2026-12-16).

1. Compare zot with upstream. zot hanging while upstream answers confirms it (example for
   a public ghcr.io image):

   ```sh
   I=esphome/esphome T=2026.12.2
   curl -s -m 60 -o /dev/null -w 'zot %{http_code} %{time_total}s\n' \
     "https://zot.core.wynning.tech/v2/ghcr.io/$I/manifests/$T"
   tok=$(curl -s "https://ghcr.io/token?scope=repository:$I:pull" | jq -r .token)
   curl -s -m 20 -o /dev/null -w 'ghcr %{http_code} %{time_total}s\n' \
     -H "Authorization: Bearer $tok" -H 'Accept: application/vnd.oci.image.index.v1+json' \
     "https://ghcr.io/v2/$I/manifests/$T"
   ```

   If upstream also returns 404, the tag really is missing: stop here.
2. Give it a few minutes. zot finishes the copy even after the client gives up, so a later
   retry often succeeds.
3. Need it now? Pull straight from upstream on the pod's node (`ssh ubuntu@<node>`). The
   empty hosts directory skips Spegel and zot:

   ```sh
   sudo mkdir -p /tmp/nohosts
   sudo k3s ctr -n k8s.io images pull --hosts-dir /tmp/nohosts \
     --platform linux/amd64 <image>
   sudo k3s crictl inspecti <image> >/dev/null && echo visible to kubelet
   ```

   The pod starts at its next retry; delete it to skip the back-off.
4. If zot keeps hanging on every image from one registry, read its log on the NAS
   (`ssh wynnj@192.168.1.3`). On 2026-12-28 GHCR images hung for over 15 minutes, cause
   unknown, and recovered without a restart:

   ```sh
   sudo /usr/local/bin/docker logs --since 45m zot-zot-1 2>&1 | grep '"level":"error"'
   ```

5. HelmReleases that timed out meanwhile need the previous section.

**Prevention.** The `Image Prefetch` check makes zot copy a PR's images before it merges.
If a PR that changes an image logs `0 changed image(s)`, nothing was warmed, even if the
check is green.

## Coraza WAF false positives (CRS rule exclusions)

The Coraza WAF (`core/networking/envoy-gateway/proxy/envoy-extension-policy-coraza-wasm.yaml`)
runs OWASP CRS on the **towonel** gateway in blocking mode (`SecRuleEngine On`,
`failOpen: false`). CRS uses anomaly scoring: each matched rule adds to a score
and a single critical rule (score 5) is enough to cross the blocking threshold, so
**one false positive = a 403** for otherwise-legitimate traffic. Self-hosted apps
trip these constantly because they carry machine payloads (XML, JSON-LD, git
packs) and federated/arbitrary user content that *looks* like attacks.

Because the WAF is **fail-closed**, a malformed exclusion that fails to parse takes
down *all* towonel ingress — so every change below is a single `SecRule` (no
chained rules), validated, and verified through the live edge before trusting it.

### The process

1. **Find what fired — from Loki, not the pod.** The envoy pod's log buffer
   rotates in minutes; Loki has the retention. Query the human-readable `Coraza:`
   line — its `[data ...]` field names the rule id, the matched token, and the
   **target variable**, which is what you scope against. Its `[uri ...]` gives the
   path; the JSON `AuditLog:` line's `server_id` gives the **vhost** (the
   `[hostname ...]` in the text line is the backend pod IP, not the domain).
   ```sh
   # loki-gateway has no external route → run curl from a throwaway in-cluster pod
   kubectl -n monitoring run q --rm -it --image=curlimages/curl -- sh -c \
    'curl -s -G http://loki-gateway.monitoring.svc.cluster.local/loki/api/v1/query_range \
      --data-urlencode "query={namespace=\"networking\",pod=~\"envoy-towonel-.*\"} |= \"Coraza:\" |~ \"id .930130\"" \
      --data-urlencode "start=$(($(date +%s)-259200))000000000" --data-urlencode "end=$(date +%s)000000000"'
   ```
2. **Read the actual CRS rule** before excluding. Fetch it from the pinned CRS
   version (`rules/REQUEST-NNN-*.conf` at `coreruleset` tag `v4.14.0`) to learn its
   **phase**, its target variables, and whether it *also* catches real attacks
   (e.g. 930130 blocks legit `/<user>/.profile` **and** `/.env` / `/.git/HEAD`
   scans). This decides how narrowly to scope.
3. **Reproduce and baseline through towonel** so you have a before/after signal
   (see verification below). Confirm it's currently a 403.
4. **Write the narrowest exclusion that fixes it** (host and/or path scoped),
   place it in the before-CRS block, deploy, and re-verify.

### Scoping: host vs path vs body-processor

Pick the tightest lever for the actual cause:

- **Path-scoped** (`SecRule REQUEST_URI "@rx ^/path/"`) when the path is
  app-unique — e.g. `/remote.php/dav` (Nextcloud), `/_matrix/` (Matrix). The path
  itself bounds the blast radius.
- **Host-scoped** (`SecRule REQUEST_HEADERS:Host "@streq host"`, or `@rx` for
  several) when the trigger is generic — e.g. `/rest/` (Navidrome Subsonic) or a
  cookie/method that any app could send. A path rule there would silently disable
  protection for other apps that share the path.
- **Fix the parser, don't remove the rule**, when the real cause is a mis-parsed
  body. Coraza only auto-selects the JSON body processor for bare
  `application/json`, so `application/activity+json` / XML bodies get parsed as
  **urlencoded form args** — the raw markup then trips XSS/SQLi/unicode rules
  (941/942/920540). Forcing the right processor inspects the payload correctly and
  kills the whole class at once:
  `SecRule REQUEST_HEADERS:Content-Type "@rx (?i)^application/(activity\+json|ld\+json)" "...,ctl:requestBodyProcessor=JSON"`.
- **Federation / arbitrary-content APIs** (Matrix `/_matrix/`, ActivityPub
  inboxes) carry content from the whole network that legitimately contains SQL/
  shell/HTML strings. These are FP factories with ~no benefit (the apps aren't
  content-injectable and return JSON, not browser HTML), so drop the injection
  families wholesale for that host — e.g. `ctl:ruleRemoveById=932000-944999`
  (RCE/PHP/Node/XSS/SQLi/session/Java) for `matrix.wynning.tech`.

### Gotchas that cost real debugging time

1. **Ordering (the big one).** Exclusions must be defined **before**
   `Include @owasp_crs/*.conf`. Coraza runs rules within a phase in *definition
   order*, and many CRS rules are **phase 1** (911100 methods, 920xxx protocol,
   930130). A phase-1 `ctl:ruleRemoveById` placed *after* the include runs after
   the target already fired and scored — silently ineffective, the app still 403s.
   Keep every exclusion in the before-CRS block so it works regardless of the
   target's phase.
2. **Never `setvar` the `tx.allowed_*` lists with a `%{...}` append.** Those
   variables (`tx.allowed_methods`, `tx.allowed_request_content_type`) expand to
   **empty** at exclusion time in this build, so `setvar:'...=%{...} extra'`
   *replaces* the whole list with just `extra` — e.g. it once wiped the allowed
   content-type list on the fediverse hosts, 403-ing all normal `json`/form traffic
   while AP still worked. Prefer `ctl:ruleRemoveById` on the enforcing rule
   (920420/920470/911100). The one safe append is when *you* set the base first in
   an unconditional global `SecAction` (as 900201 does for methods) and append in a
   later rule.
3. **Scope, don't nuke.** Require a leading path segment or host so real attacks
   still hit the rule — e.g. `^/[^/]+/\.profile(/|$)` exempts Forgejo profile repos
   but still blocks a root `/.profile` probe. When you *do* drop a rule host-wide,
   note the trade-off in a comment (e.g. forge no longer catches `/.env` via 930130).
4. **The app's own error ≠ a WAF block.** A signed federation endpoint returns
   401/403 for missing signatures *after* the WAF passes. Don't read a 403 as "still
   blocked" — confirm from the logs whether Coraza actually fired (no `Coraza:` line
   for the request = the WAF let it through; the status came from the app).
5. **The `Host` header can include the port.** Server-to-server clients (Matrix/
   ActivityPub federation, some API clients) send `Host: matrix.wynning.tech:443`,
   so `@streq matrix.wynning.tech` silently never matches and the exclusion doesn't
   fire on real federation traffic. Match hosts with an anchored, port-tolerant
   regex: `@rx (?i)^matrix\.wynning\.tech(:[0-9]+)?$`. A `curl --resolve` test sends
   `Host` *without* the port, so it passes and hides this — pin the port explicitly
   with `-H "Host: host:443"` when verifying a host-scoped federation rule.

### Verify through towonel — internal DNS bypasses the WAF

App hostnames resolve (split-horizon) to the `envoy-internal` gateway, which has
**no WAF** — so `curl https://cloud.wynning.tech/...` from the LAN tests nothing.
Drive the request through the towonel edge instead:

- **Path-scoped** rules match on any host → just use the echo pilot:
  `curl https://echo.wynning.tech/<the/path>`.
- **Host-scoped** rules → force the real host through the edge with `--resolve`
  (the public IP of heimdall, the towonel VPS — same for every app hostname):
  `curl --resolve social.wynning.tech:443:<vps-ip> https://social.wynning.tech/...`.
  Get the IP with `dig +short @1.1.1.1 echo.wynning.tech`.
- **Prove content-gating** with a clean-vs-malicious pair on the same path: clean
  body → 200, injection body → 403 confirms the block is the WAF reacting to
  content (and that a host-scoped exemption really is off elsewhere).

### Exclusions on record (why each exists)

| App / host | Rule(s) dropped | Cause |
| --- | --- | --- |
| Nextcloud `cloud.wynning.tech` | 911100 (append WebDAV verbs, host-scoped) | WebDAV/CalDAV methods (PROPFIND, MKCOL, …) not in the method allowlist |
| Nextcloud `/remote.php/dav` | 941xxx | CalDAV XML body parsed as form args, markup trips XSS |
| Forgejo `forge.wynning.tech` | 930130, 920420 | repos legitimately contain dotfiles; git smart-HTTP content types |
| Navidrome `navidrome.wynning.tech` | 942100, 932160 | Subsonic hex tokens read as SQLi; RFC 2965 `$Path` cookie = shell var |
| GoToSocial + proxy `social*.wynning.tech` | 920420, 920470 + force JSON processor | ActivityPub content types + `profile` param + JSON-LD unicode escapes |
| Matrix `matrix.wynning.tech` | 932000-944999 (injection families) | federation carries arbitrary network content |
| Blog `blog.jameswynn.com` | 920420 | Plausible `/api/event` beacon uses `text/plain` |

**Recurring offenders.** 920420 (content-type allowlist) has false-positived
across four apps and is a weak control — apps reject unexpected content types
themselves. If it keeps recurring, prefer expanding the allowed list once (safely,
i.e. an explicit full list, not a macro append) or dropping 920420 broadly over
more per-host `ctl` rules.

## Kopiur backups stuck

Rules: `core/kopiur-system/kopiur/app/prometheusrule.yaml`. kopiur fails a run on its own
only when the mover pod is Unschedulable (`MoverPodWedged`). A mover that is scheduled
and never starts, or never exits, keeps its `Snapshot` Pending/Running forever, and the
policy's later scheduled runs queue behind it.

Find stuck runs (`Discovered` `nas-disc-*` entries are imported history, ignore them):

```sh
kubectl get snapshots.kopiur.home-operations.com -A \
  | grep -Ev 'Succeeded|Failed|Discovered'
```

`Restore` objects sitting `Pending` (`AwaitingPvcDataSourceRef`) are normal: one per app,
waiting for a PVC that only exists after `task kopiur:restore` deletes the live one
(`components/kopiur/restore.yaml`).

### KopiurMoverNotStarting

The mover pod has been `ContainerCreating` for 60m+. Almost always its staging PVC
(`<snapshot>-src`, a Longhorn clone of the app volume on `longhorn-kopiur-staging`)
cannot attach. A clone copied over the network legitimately takes a while (forgejo's
23G: 35-49m), which is why the threshold is an hour.

1. Confirm: `kubectl -n <ns> describe pod <pod>` shows `FailedAttachVolume … is not
   ready for workloads`.
2. Check the clone:

   ```sh
   kubectl -n longhorn-system get volumes.longhorn.io <pv-of-src-pvc> \
     -o jsonpath='{.status.state} {.status.cloneStatus.state}{"\n"}'
   ```

   `detached failed` means the clone is dead; it will not recover.
3. Fix the cause before retrying. A degraded source volume breaks clones, and so do
   rebuild slots held by phantom or given-up replicas (`concurrent-replica-rebuild-per-node-limit`
   is 2). Those replicas have never been healthy, have `rebuildRetryCount` ≥ 5, and
   are missing from every engine's `replicaModeMap`; deleting them never touches an RW
   replica:

   ```sh
   kubectl -n longhorn-system get engines.longhorn.io -o json \
     | jq '[.items[].status.replicaModeMap//{}|keys[]]' > /tmp/inengine.json
   kubectl -n longhorn-system get replicas.longhorn.io -o json \
     | jq -r --slurpfile e /tmp/inengine.json '.items[]
         | select((.spec.healthyAt//"")=="" and .spec.rebuildRetryCount>=5
                  and (.metadata.name as $n | $e[0] | index($n) | not))
         | .metadata.name'   # review, then: kubectl -n longhorn-system delete replicas.longhorn.io <names>
   ```

   They cluster on muspelheim (BX500); recurring means rebuilds there keep failing.
   The `longhorn-replica-reaper` CronJob (`core/longhorn-system/longhorn/app/replica-reaper.yaml`,
   every 15m) runs this exact selection and deletes the matches when the volume still has a
   healthy replica, posting each deletion to ntfy; `LonghornReplicaRebuildExhausted` fires if one
   survives two runs. Run the query by hand only when that alert is up.
4. Save the spec for a manual retry, then delete the Snapshot. kopiur removes the pod,
   staging PVC and VolumeSnapshot:

   ```sh
   kubectl -n <ns> get snapshots.kopiur.home-operations.com <snapshot> -o json \
     | jq '{apiVersion,kind,metadata:{name:"<app>-manual-<HHMM>",namespace:"<ns>"},spec}' \
     > /tmp/snap.json
   kubectl -n <ns> delete snapshots.kopiur.home-operations.com <snapshot>
   ```

5. Wait for the next scheduled run, or start one now: `kubectl create -f /tmp/snap.json`.

6. Confirm `Succeeded`, and that no other volume is in the same state:

   ```sh
   kubectl -n longhorn-system get volumes.longhorn.io -o json \
     | jq -r '.items[]|select(.status.cloneStatus.state=="failed")|.metadata.name'
   ```

   Failed clones whose Snapshot is already gone are orphans; delete the Longhorn volume
   if no PV references it.

### KopiurMoverStuck

A scheduled backup Job has been active for over an hour. Normal runs take under 4m;
the record is ~15m (forgejo's first full backup).

1. Pod not started → same as `KopiurMoverNotStarting`.
2. Pod running: `kubectl -n <ns> logs <pod>`. kopia stuck on the repository (NAS
   unreachable, NFS stall, repository lock) usually means other apps are failing too;
   check `KopiurRepositoryNotReady` and the NAS first.
3. Once the cause is fixed, delete the Snapshot and retry as above.

### KopiurMoverMemoryHigh

Also covers `KopiurMoverOOMKilled`. kopia loads the shared `nas` repository's index, so
a mover's memory grows with the whole repository, not with the app's own data (authentik
backs up 1 GiB and needed ~480 MiB).

1. Find the policy's limit: its own `spec.mover.resources`, else `moverDefaults.resources`
   on the `nas` ClusterRepository (`core/kopiur-system/kopiur/repository/clusterrepository.yaml`).
   Maintenance (`nas-f-*`, `nas-q-*`) uses `maintenance.mover.resources` there.
2. One app near its limit: raise that policy's limit. Many movers near the default: raise
   `moverDefaults`, then plan a split of the repository (per app, or the large apps on
   their own), which is the only fix for the growth itself.
3. Check maintenance is still running (`kubectl -n kopiur-system get maintenance nas -o yaml`,
   `status.full.lastRunAt`): uncompacted index blobs also raise every mover's memory.

## KopiurVerificationStale

Also covers `KopiurVerificationNeverSucceeded`. Every kopiur SnapshotPolicy runs a daily
quick verification at 14:H UTC (`components/kopiur/snapshotpolicy.yaml`): `kopia snapshot
verify` checks that every referenced blob exists and reads back a random 10% of files. A
success stamps `status.lastVerified`; a failure leaves it frozen, which is what the alert
watches.

1. Check the policy: `kubectl -n <ns> get snapshotpolicy <app> -o yaml`; look at
   `status.lastVerified` and the conditions.
2. Find the latest verify run's pod in `<ns>` (a kopiur mover pod started around 14:xx UTC)
   and read its log. Missing blobs or a checksum error mean the repository itself is
   damaged. Compare with the B2 copy (`operations.md` "Off-site kopia copy (B2)"), which
   verifies separately every night, before touching anything.
3. If the run never started (scheduling, NFS, cache PVC), treat it like
   `KopiurMoverNotStarting` above.
4. `NeverSucceeded` on a brand-new app is expected for its first day; the alert waits 48h.

## Forgejo repository unreadable: zero-byte git objects

`git fetch` fails with `object file ... is empty`, or the PR list API returns `null`
entries, while Forgejo's health check passes. Some object and ref files on its volume are
empty because the Longhorn volume was cut off before recent writes reached the disk.

Seen 2026-12-08 on nidavellir, found three days later: `home-ops` ended up with 120 empty
objects and 6 empty refs, including the commit `main` pointed at.

The cause was a `systemd-networkd` restart during an automatic library upgrade. It took the
address off `eno1` for about three seconds, and Cilium's routes to the other nodes go with it.
From nidavellir's journal and the Longhorn logs (UTC):

- 12:07:10: `systemd-networkd` and `iscsid` restart.
- 12:07:13: `eno1` gets its address again from DHCP.
- 12:07:22: Longhorn loses all three replicas of `pvc-data-forgejo`, and Forgejo's DNS lookups
  fail.
- 12:07:31: writes to the volume fail with I/O errors.

The same happened to volumes on helheim on 2026-12-25, after a `libc6` upgrade. To check
another case, look for the restart on the node that ran the pod:

```sh
sudo journalctl -u systemd-networkd -u iscsid --since <time> | grep -E 'Stopp|Start|DHCPv4'
```

Since 2026-12-28 `ansible/playbooks/prepare.yaml` prevents this. It holds `open-iscsi` and
`systemd` back from automatic upgrades, because their install scripts restart these services
([installing them by hand](#heldsecurityupdatepending)), and stops `needrestart` from
restarting either one.

1. Find affected repositories, then check each one:

   ```sh
   kubectl -n dev exec deploy/forgejo -c forgejo -- sh -c '
     cd /data/git/gitea-repositories
     for r in */*.git; do
       n=$(find $r/objects $r/refs -type f -size 0 | wc -l)
       if [ $n -gt 0 ]; then echo "$n $r"; fi
     done'
   kubectl -n dev exec deploy/forgejo -c forgejo -- \
     git -C /data/git/gitea-repositories/<owner>/<repo>.git fsck --no-dangling --connectivity-only
   ```

   `james/flux-cluster-template` has 162 empty objects from March 2025 and a clean `fsck`:
   harmless, leave it.
2. Take a Longhorn snapshot before changing anything, and wait for `readyToUse: true`:

   ```sh
   kubectl apply -f - <<'YAML'
   apiVersion: longhorn.io/v1beta2
   kind: Snapshot
   metadata: {name: forgejo-pre-repair, namespace: longhorn-system}
   spec: {volume: pvc-data-forgejo, createSnapshot: true}
   YAML
   kubectl -n longhorn-system get snapshots.longhorn.io forgejo-pre-repair \
     -o jsonpath='{.status.readyToUse}{"\n"}'
   ```

3. In the pod, in the repository's directory, record the empty files and the object each
   empty ref last pointed at. Do this before deleting anything; the ref files themselves no
   longer say:

   ```sh
   mkdir -p /data/git/repair
   find objects refs -type f -size 0 > /data/git/repair/<repo>-empty.txt
   find refs -type f -size 0 | while read -r ref; do
     echo "$(tail -n 1 "logs/$ref" 2>/dev/null | cut -d' ' -f2) $ref"
   done | tee /data/git/repair/<repo>-refs.txt
   ```

   Edit `<repo>-refs.txt` so that every line is `<sha> <ref>`. Fill in the missing ones from
   a clone: `git rev-parse origin/<branch>` or `git rev-parse refs/tags/<tag>`. For an
   annotated tag that is the tag object, not its commit; keep it, or the tag loses its
   message and signature. `refs/pull/<n>/head` comes from `fjo api
   repos/<owner>/<repo>/pulls/<n> --jq .head.sha`. Remove only the refs you mean to abandon,
   such as Renovate branches, which Renovate recreates.
4. Look for each of those objects in the clones (`git cat-file -t <sha>`). If no clone has
   one, rebuild it or put the ref's last good commit in the file instead. Then, from a clone
   that has them, pack their full history. Don't leave out history that looks fine: older
   objects can be damaged too.

   ```sh
   printf '%s\n' <sha> <sha> ... | git pack-objects --revs --stdout > /tmp/repair.pack
   POD=$(kubectl -n dev get pod -l app.kubernetes.io/name=forgejo -o jsonpath='{.items[0].metadata.name}')
   kubectl -n dev exec -i "$POD" -c forgejo -- sh -c 'cat > /tmp/repair.pack' < /tmp/repair.pack
   ```

   If only objects are empty and no ref is, pack the current tips of all branches and tags.
5. Back in the pod, delete the empty files, load the pack, restore every ref in the file,
   rebuild the commit graph and check everything:

   ```sh
   find objects refs -type f -size 0 -delete
   git index-pack --stdin < /tmp/repair.pack
   while read -r sha ref; do git update-ref "$ref" "$sha"; done < /data/git/repair/<repo>-refs.txt
   rm -rf objects/info/commit-graph objects/info/commit-graphs
   git commit-graph write --reachable
   git fsck --no-dangling
   ```

   `missing` or `broken link` in the output: an object the pack did not contain; repeat step
   4 with a commit that includes it. `invalid reflog entry` for an abandoned branch: remove
   that branch's file under `logs/refs/heads/`.
6. Other volumes attached at that moment may have lost their last writes too. Find when it
   happened and which disks were hit on each node, then check the apps that use them:

   ```sh
   sudo journalctl -k --since <time> | grep -E 'I/O error|lost sync page write'
   ```

7. Delete the snapshot once the repository has been healthy for a few days.

## KubeClientCertificateExpiration

Some client is authenticating with a certificate that is about to expire or already has.
It is **not** the API server's own certificate. A client that keeps retrying with an
expired certificate keeps the alert firing, because the API server counts the certificate
before it rejects it. Seen 2026-12-14 to 12-16, about 1.5 rejected requests a second.

1. Rule out the server certificates; each should be months away:

   ```sh
   for h in 192.168.1.12 192.168.1.13 192.168.1.15; do
     echo | openssl s_client -connect $h:6443 2>/dev/null | openssl x509 -noout -enddate
   done
   ```

2. Get the rejected certificate's serial and expiry from Loki (Grafana, Explore):

   ```logql
   {job="systemd-journal", unit="k3s.service"} |= "certificate has expired"
   ```

   No lines means the certificate is still valid but expires soon. Check the kubeconfigs
   people and tools use:

   ```sh
   kubectl config view --minify --raw -o jsonpath='{.users[0].user.client-certificate-data}' \
     | base64 -d | openssl x509 -noout -enddate -serial
   ```

3. On the node named in the alert's `instance`, list who connects to the API server. Look
   for an address that is neither a node nor a pod (`10.42.x.x`). Run it several times,
   since a failing client's connections are short:

   ```sh
   sudo ss -Htn state all '( sport = :6443 )' | awk '{print $5}' \
     | sed -E 's/:[0-9]+$//' | sort | uniq -c | sort -rn
   ```

4. On that machine, find the process (`sudo ss -tnp | grep :6443`) and give it a fresh
   kubeconfig (`task kubeconfig`), or stop it. The serial in its kubeconfig should match
   step 2; the log prints it in decimal and `openssl` in hex (`printf '%X\n' <serial>`).

In December the suspect was flywheel (`10.10.2.22`), never confirmed; the alert stopped with no
recorded fix.

## Longhorn-aware planned node maintenance

Alerts from `core/kube-system/kured/app/prometheus-rules.yaml`. kured reboots a node only
after that node's `node-maintenance-gate` pod opens, and the gate opens only when Longhorn
is healthy and the node's replicas have been moved off. How it works:
`node-maintenance-gate.md`. Start every alert below with the same three checks:

```sh
# Who holds the maintenance slot, and in which phase (empty = nobody)
kubectl -n kube-system get lease node-maintenance-gate \
  -o jsonpath='{.spec.holderIdentity} {.metadata.annotations}{"\n"}'
# Why a gate is shut: "not safe (N reason(s))", "waiting for Longhorn eviction", ...
kubectl -n kube-system logs -l app.kubernetes.io/name=node-maintenance-gate --tail=20 --prefix
# Settings left behind; expect true / false on every node outside a cycle
kubectl -n longhorn-system get nodes.longhorn.io \
  -o custom-columns=NODE:.metadata.name,SCHEDULING:.spec.allowScheduling,EVICTION:.spec.evictionRequested
```

To stop any new reboot while you work, take kured's lock, and release it afterwards:

```sh
kubectl -n kube-system annotate ds kured weave.works/kured-node-lock='{"nodeID":"manual"}' --overwrite
kubectl -n kube-system annotate ds kured weave.works/kured-node-lock-
```

Check first that no node already holds that lock; never overwrite one mid-reboot.

### NodeMaintenanceDrainStalled

A node has been cordoned for 30m and still runs its Longhorn instance-manager. If the node
is back and healthy, `kubectl uncordon <node>` is enough. If a drain is hanging on the
instance-manager, Longhorn is protecting volumes whose last healthy replica is on that
node (`block-for-eviction-if-contains-last-replica`). **Do not delete the PodDisruptionBudget
or force the drain: that takes the last copy offline.**

1. List those volumes:

   ```sh
   kubectl -n longhorn-system get replicas.longhorn.io -o json | jq -r --arg n <node> '
     [.items[] | select((.spec.healthyAt//"")!="" and (.spec.failedAt//"")=="")]
     | group_by(.spec.volumeName)[] | select(length==1) | .[0]
     | select(.spec.nodeID==$n) | .spec.volumeName'
   ```

2. Compare with volumes nothing uses any more:

   ```sh
   kubectl get pv -o json | jq -r '.items[]
     | select(.status.phase=="Released" and .spec.csi.driver=="driver.longhorn.io")
     | "\(.spec.csi.volumeHandle) \(.spec.claimRef.namespace)/\(.spec.claimRef.name)"'
   ```

3. **Orphans** (in both lists): the drain itself wakes them and their rebuild fails again,
   so it never finishes (six of them on 2026-11-17). Confirm that the PVC is gone, that you
   don't need the data, and that a backup exists (`kubectl -n longhorn-system get
   backupvolumes.longhorn.io`). Then delete the PV and the Longhorn volume. This destroys
   the live copy:

   ```sh
   kubectl delete pv <pv>
   kubectl -n longhorn-system delete volumes.longhorn.io <volume>
   ```

4. **Volumes in use:** wait for them to rebuild on another node. If their pods are down
   meanwhile, uncordon the node so they can start, and drain again once every volume is
   healthy. During a k3s upgrade, first stop the Plan from cordoning it again:
   `flux -n system-upgrade suspend ks system-upgrade-controller-plans`, then exclude the
   node in the live Plan's `nodeSelector`. This was the 2026-12-22 outage (`CLAUDE.md`,
   "k3s upgrade outage").
5. Rebuilds not moving: [KopiurMoverNotStarting](#kopiurmovernotstarting) step 3.

### LonghornNodeSchedulingDisabledTooLong

Longhorn has not been allowed to place replicas on the node for 2h. The gate turns
scheduling off and requests eviction during a cycle and undoes both at the end, so this is
either a slow cycle or a leftover. A leftover keeps every gate shut and can leave volumes
degraded (helheim, 2026-11-13 to 11-15).

If the lease holder is this node, read its gate log and let the cycle finish or time out
(2h). If it is not, put the settings back:

```sh
kubectl -n longhorn-system patch nodes.longhorn.io <node> --type=merge \
  -p '{"spec":{"allowScheduling":true,"evictionRequested":false}}'
```

### LonghornMaintenanceRecoveryStalled

Volumes are still degraded 40m after a reboot; 25m is normal. The gate should keep other
nodes from starting, but take the lock above if you are unsure. Usually the rebuild slots
are held by replicas that will never finish: check with
[KopiurMoverNotStarting](#kopiurmovernotstarting) step 3. `longhorn-replica-reaper` clears
those every 15m, so look at its last Job first. Otherwise look for a node that Longhorn
calls unhealthy, or one with a saturated disk.

### NodeMaintenanceRebootOverlappedRecovery

Two nodes rebooted within an hour while volumes were degraded, which the gate exists to
prevent. Take the lock, then find out why: a manual reboot or drain, a k3s upgrade Plan
(Plans don't consult the gate), or a crash. If the nodes were never cordoned, read
`journalctl -b -1 -e` on each: a manual reboot ends with an orderly shutdown, a crash just
stops. Release the lock when every volume is healthy.

### LonghornNodeUnhealthyWhileNodeReady

Kubernetes says the node is Ready and Longhorn says it is not, so every replica on it counts
as lost. Get the reason, then look at Longhorn's pods on that node:

```sh
kubectl -n longhorn-system get nodes.longhorn.io <node> -o json \
  | jq -r '.status.conditions[] | "\(.type)=\(.status) \(.reason) \(.message)"'
kubectl -n longhorn-system get pods -o wide --field-selector spec.nodeName=<node>
```

An instance-manager in `OutOfcpu` means the node has no CPU requests left for it. During a
Longhorn upgrade the old and new ones run side by side and both need room (2026-12-22).

### KuredRebootPendingTooLong

The node has needed a reboot for 36h, and no node has rebooted in that time, although one
should every night (02:00-05:00). Nodes that are only waiting for their turn don't fire this:
after an update that flags every node, the last one can take most of a week.

Something is holding the gate shut, usually for every node. Don't reboot by hand before you
know what. In order of likelihood:

1. Eviction or scheduling settings left on a node: `LonghornNodeSchedulingDisabledTooLong`
   above.
2. Degraded volumes, a cordoned node, or a pod on a `local-path` volume that is not Ready.
   The gate log names the reason.
3. kured itself: `kubectl -n kube-system logs -l app.kubernetes.io/name=kured --tail=50`,
   and check that its lock is not held by a node that finished long ago.

## StatefulSet churn alerts

Rules: `core/monitoring/kube-prometheus-stack/app/helm-release.yaml`. **Several of these at
once, across namespaces, are one event, not several broken apps.** Check for that before
looking at any single pod:

- **A node rebooted or was drained:** `kubectl get nodes`, and the gate log in the section
  above.
- **A node's disk stalled.** Longhorn then marks every replica of a volume failed, salvages
  it, and restarts the pods using it (nidavellir, 2026-12-04). Load is high while CPU is
  low; in Prometheus, compare nodes at the time of the alert:

  ```promql
  rate(node_pressure_io_stalled_seconds_total{job="node-exporter"}[5m])
  ```

  Longhorn's events (kept about an hour) show the salvage:
  `kubectl -n longhorn-system get events | grep -iE 'salvag|faulted'`.
- **A database restarted.** Apps that exit when Postgres is unreachable crash-loop until it
  is back (mautrix-meta, 2026-11-19): `kubectl get clusters.postgresql.cnpg.io -A`.

These clear on their own once the cause has passed. For a single pod, continue below.

### StatefulSetPodRecreatedWithoutRollout

The pod was replaced without a deploy, and no node was cordoned or rebooted by kured in the
last 90 minutes (a node cordoned for over 3 hours no longer counts). If every StatefulSet pod
on one node fires, that node crashed or lost its network.
`kubectl -n <ns> get events --sort-by=.lastTimestamp` shows the reason while it is recent:
eviction, preemption by a higher-priority pod, or the descheduler. For an eviction, see
[PodEphemeralStorageEviction](#podephemeralstorageeviction).

### StatefulSetContainerRestarting

The container keeps dying in the same pod, so look at the container, not at events:

```sh
kubectl -n <ns> logs <pod> -c <container> --previous --tail=50
kubectl -n <ns> get pod <pod> -o json \
  | jq '.status.containerStatuses[] | {name, restartCount, last: .lastState.terminated}'
```

`OOMKilled`: raise the memory limit. A refused connection to a dependency: fix that instead.

### StatefulSetRevisionChurn

The StatefulSet's spec changed more than three times in 24h. One update that times out and
is retried already makes three.

1. `helm -n <ns> history <release>`: repeated `failed` revisions mean the HelmRelease
   timeout is too short for the app. Raise it.
2. Only successful revisions, or none: something rewrites a field. Compare the last two:

   ```sh
   kubectl -n <ns> get controllerrevisions --sort-by=.revision | grep <statefulset>
   diff <(kubectl -n <ns> get controllerrevision <older> -o yaml) \
        <(kubectl -n <ns> get controllerrevision <newer> -o yaml)
   ```

   An operator or webhook that sets the field differently from the chart is the usual cause.

### StatefulSetReadinessFlapping

The readiness probe keeps failing and recovering while the container stays up.
`kubectl -n <ns> describe pod <pod>` shows the probe error. A timeout on a busy node (a
rebuild, a backup) clears by itself. Otherwise compare the probe's timeout with how long
the endpoint takes under load before loosening it.

## HeldSecurityUpdatePending

A node is missing a `systemd` or `open-iscsi` security update. Automatic upgrades skip both,
because upgrading them restarts `systemd-networkd` or `iscsid` and can cut off every Longhorn
volume attached to the node. Install the update on one drained node at a time. **Never run
`task ansible:upgrade` without `--limit`: it upgrades every node at once.**

1. Take kured's lock, after checking that nobody holds the maintenance slot
   ([commands](#longhorn-aware-planned-node-maintenance)). Every attached volume must be healthy;
   this prints the ones that are not:

   ```sh
   kubectl -n longhorn-system get volumes.longhorn.io -o json | jq -r '.items[]
     | select(.status.state=="attached" and .status.robustness!="healthy") | .metadata.name'
   ```

2. Drain the node. This waits until Longhorn has rebuilt any last healthy replica elsewhere;
   if it hangs, see [NodeMaintenanceDrainStalled](#nodemaintenancedrainstalled):

   ```sh
   kubectl drain <node> --ignore-daemonsets --delete-emptydir-data --force \
     --grace-period=60 --timeout=1800s
   ```

3. Upgrade it and reboot. The reboot also puts Cilium's routes back:

   ```sh
   task ansible:upgrade -- --limit <node>
   ssh <node> sudo reboot
   ```

4. When the node is Ready, `kubectl uncordon <node>`. Repeat step 1's volume check until it
   prints nothing, then do the next node.
5. Release kured's lock. The alert clears within about an hour.

**HeldSecurityUpdateCheckStale:** the hourly check stopped or no longer trusts its data. On the
node, read `journalctl -u held-security-updates-metric.service`. `index is over 7 days old`
means the node can't download package lists, so it gets no automatic security updates either:
run `sudo apt-get update` and read its warnings, because it exits 0 even when a download
fails. `no ... index` means the security source is gone.

**HeldSecurityUpdateMetricMissing:** the node was never prepared, or node-exporter lost its
`--collector.textfile.directory` flag. `task ansible:prepare -- --limit <node> --tags
unattended` installs the check.

## PodEphemeralStorageEviction

A pod wrote more to its own filesystem or an `emptyDir` than its `ephemeral-storage` limit
allows. The node's disk is not full.

1. Find the pod; the message names the container and the limit:

   ```sh
   kubectl get pods -A -o json | jq -r '.items[] | select(.status.reason=="Evicted")
     | "\(.metadata.namespace)/\(.metadata.name): \(.status.message)"'
   ```

2. Many evictions of one app are a loop: a startup or scheduled task hits the limit, never
   records success, and runs again after the restart. Sonarr did this about 25 times an hour
   on 2026-12-05, because its backup copies a database larger than the 100Mi limit. The
   extra disk load also set off disk and SMART temperature alerts.
3. Raise the limit in the app's HelmRelease, or mount a volume where it writes. The
   *arr apps are in the `flux-private-apps` repository.
4. Delete the leftover pods:
   `kubectl -n <ns> delete pods --field-selector=status.phase=Failed`. This also removes
   failed Job pods in that namespace, and their logs.

## RenovateRunAborted

The repository's last Renovate run stopped with `external-host-error`: a registry or API it
looks versions up in returned a 5xx or a rate limit. One such host stops the run for the whole
repository, so none of its dependencies get updates. The Job still shows `Complete`.

1. Find the host. In Grafana, query Loki; `err` has the URL and status:

   ```logql
   {namespace="renovate", container="renovate"} |= `Host error` | json msg="msg" | msg="Host error"
   ```

2. For a rate limit (429) or a short outage, do nothing: the next run clears the alert. Runs
   start daily at 06:00 and whenever a PR merges or closes.
3. For a longer outage, disable that datasource in the repository's Renovate config until the
   host is back, with a comment that says when to remove the rule. On 2026-12-28
   `galaxy.ansible.com` returned 503 and aborted 17 home-ops runs; #3339 paused `galaxy` and
   `galaxy-collection` in `.renovaterc.json5`.

## PrometheusRetentionBelowTarget

Prometheus is deleting blocks to stay under `retentionSize` before they are 14 days old.
Usually something started producing many more series:

```promql
topk(10, count by (job) ({__name__=~".+"}))
```

Drop what isn't needed. If the growth is legitimate, raise `retentionSize` and the volume
size in `core/monitoring/kube-prometheus-stack/app/helm-release.yaml` together. The volume
is `local-path`, which **enforces no size**, so check the node's free disk first: on
2026-12-28 that shared disk filled up and crash-looped a Postgres replica.
