# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

A FluxCD-driven GitOps repo for a k3s home cluster (5 nodes: mix of x86 mini-PCs and a Pi 4). Ansible handles node prep; everything in-cluster is reconciled by Flux from this repo. There is no application source code here — only Kubernetes manifests, Helm values, and operator config.

## Common commands

All multi-step operations go through `task` (go-task). `task --list` shows everything; the high-traffic ones:

- `task kubeconfig` — fetch fresh kubeconfig from the primary master and rewrite the server to the LB. Writes to `./kubeconfig`, which `.envrc` exports as `KUBECONFIG` via direnv.
- `task cluster:hr-retry -- -n <namespace> <name>` — force one upgrade of a single HelmRelease (the common "kick it" fix). `CLI_ARGS` is passed verbatim to `flux reconcile hr --force`, so the `-n` flag is required — omitting it silently targets `flux-system`.
- `task cluster:sync-secret namespace=<ns> secret=<name>` — force-sync one ExternalSecret. `task cluster:sync-secrets` does all of them.
- `task cluster:mount claim=<pvc> namespace=<ns>` — drop a temporary busybox pod with a PVC mounted, for debugging volume contents.
- `task sops:encrypt -- path/to/file.sops.yaml` / `task sops:decrypt -- ...` — SOPS in-place. `--` is required.

`kubectl` and `flux` are expected to be on PATH. Every CLI the repo needs is pinned in `mise.toml` — `mise trust && mise install` is the supported path, and mise also supplies `KUBECONFIG` (repo root) and `ANSIBLE_CONFIG` (`ansible/`) via its `[env]` blocks, replacing the old `.envrc` files. `Brewfile` (`brew bundle`) and `./setup.sh` (apt + arkade) are kept as fallbacks; `mise.toml` records which tool came from which.

## Repository layout and Flux model

Flux is bootstrapped via the `flux/` directory, which defines three top-level Kustomizations that own everything else:

- `flux/core.yaml` → reconciles `core/` (infra: cert-manager, longhorn, networking, monitoring, etc.)
- `flux/apps.yaml` → reconciles `apps/` (workloads, grouped by domain: `home/`, `office/`, `comms/`, `dev/`, …)
- `flux/private-apps.yaml` → private apps fetched from a separate source

Both `core.yaml` and `apps.yaml` apply two cluster-wide patches to every child Kustomization (unless opted out via labels `disable-global-decryption` / `disable-global-substitutions`):

1. SOPS decryption using the `sops-age` secret in `flux-system`.
2. `postBuild.substituteFrom` injecting `cluster-settings` ConfigMap + `cluster-secrets` Secret. These come from `components/cluster-vars/` and define service IPs (`SVC_*_ADDR`), `CLUSTER_TZ`, Postgres host, and secret values.

The `ks.yaml` + `app/` two-layer convention every app follows is in `apps/CLAUDE.md`.

`components/` holds reusable Kustomize `Component`s — anything used across multiple apps (forward-auth wiring, dragonfly cache template, NFS scaler, volume-claim pattern, cluster-vars ConfigMap/Secret).

## Secrets

SOPS + age. The age recipient is configured in `.sops.yaml`; the private key is held cluster-side as the `sops-age` secret in `flux-system`.

- Anything matching `*.sops.yaml` is encrypted. Standard YAML uses `encrypted_regex: ^(data|stringData)$` (only the secret payload, not metadata). Ansible vars under `ansible/**` use `unencrypted_regex: ^(kind)$` (everything else is encrypted).
- Never commit a decrypted `.sops.yaml`. Use `task sops:encrypt -- <file>` before staging if you decrypted to edit.
- ExternalSecrets pull from a Bitwarden Secret Manager backend (external-secrets operator). Most runtime secrets in the cluster come from there, not SOPS.

## Cluster facts worth knowing before editing

- k3s with embedded registry (Spegel) enabled on control-plane nodes — image pulls are mirrored peer-to-peer. See `EmbeddedRegistry.md` for the per-node registry mirror config.
- CNI: Cilium (kube-proxy and flannel are disabled in k3s install args). Multus is used for IoT devices that need a second NIC on the home VLAN — e.g. home-assistant pins a MAC and IP via the `multus-iot` NetworkAttachmentDefinition annotation. Every `multus-iot` workload carries `nodeSelector: multus: "true"`; that node label is set by hand (`kubectl label node <n> multus=true`, not in git) only on nodes whose Multus pod is Ready and which have `vlan300` — every amd64 node (helheim, jotunheim, muspelheim, nidavellir, svartalfheim). The image's stock `rsync` init never exits on Ubuntu 26.04 / kernel 7.0 (jotunheim, 2026-12-21), so the HelmRelease overrides it with a `cp` + `mv` loop. A pod without Multus on its node silently starts with only the Cilium interface. A server in such a pod also listens on the IoT VLAN, which no NetworkPolicy covers and forward-auth doesn't protect: if it has no login of its own, bind it to `$(POD_IP)` (esphome, the home-assistant code-server).
- `vlan300` on the nodes is an L2-only parent for the Multus macvlan: up, no IP, no routes (`ansible/playbooks/prepare.yaml`). Never give a node an address on the IoT VLAN: replies to IoT clients then bypass the router and its conntrack drops every new IoT → LoadBalancer connection for 5 s (issue 2065). It only works because Cilium has `bpf.vlanBypass: [300]`; without that, Cilium drops VLAN 300 on `eno1` as soon as `vlan300` has no IP, every `multus-iot` pod goes dark on its IoT leg, and the node cannot even get a DHCP lease back on `vlan300` (recover with `ip addr add <ip>/24 dev vlan300`).
- `netplan apply` on a node reconfigures `eno1` too: systemd-networkd drops some of Cilium's direct node routes (`10.42.x.0/24 via <node>`; pods lose reach to those nodes until the agent restarts) and, on the kube-vip leader, the `10.1.0.10` VIP for a few seconds. After any `netplan apply`, delete that node's `cilium` pod and check `ip route | grep -c '^10\.42\..*via'` equals the number of other nodes.
- Any restart of `systemd-networkd` cuts a node's pod network the same way, and Longhorn volumes can take I/O errors. `prepare.yaml` stops automatic upgrades from causing one through `needrestart`, and holds `open-iscsi` and `systemd` back from them, so their security updates are manual (`HeldSecurityUpdatePending` says when one is waiting). Upgrade both only on a drained node; `task ansible:upgrade` upgrades every node at once, undrained.
- Pull `main` before running any Ansible playbook, and check that no other session is running one. A run from an old checkout silently writes old files back: on 2026-12-28 one undid a change on jotunheim one second after it was applied.
- Sandboxing: `runtimeClassName: gvisor` (gVisor `runsc`) runs untrusted pods in a user-space kernel. Installed by `task ansible:gvisor` on the `gvisor` inventory group only (every amd64 node; never niflheim), and the RuntimeClass's nodeSelector pins pods there. Inside gVisor `/tmp` is RAM-backed and file I/O is ~2–4× slower. Works with Cilium only because `socketLB.hostNamespaceOnly` is on; don't turn that off.
- Kernel 7.0 nodes (jotunheim, Ubuntu 26.04) need two workarounds, both in `prepare.yaml` (run it on any node moved to a 7.x kernel):
  - Longhorn RWX: the NFSv4.1 client's directory delegations hit the share-manager's nfs-ganesha (`NFS4ERR_OP_ILLEGAL`), so `readdir` returns "Remote I/O error" (failing container start and kopiur movers). `options nfsv4 directory_delegations=N`. With delegations back on, an RWX test pod on jotunheim failed 10/20 directory operations against v1.11.3 and v1.12.2 share-managers (2026-12-21/22), but 0/100 against v1.13.1 with a second node writing to the same directory (2026-12-22). The workaround stays until it is deliberately removed and kopiur movers on jotunheim are watched afterwards.
  - AppArmor: Ubuntu kernels ≥ 7.0.0-42 stack containers as `cri-containerd.apparmor.d//&unconfined`, and containerd < 2.3.8 / 2.4.3 then denies every signal between a container's own processes (Go, .NET, PostgreSQL 18 hang or crash; `journalctl -k | grep 'apparmor="DENIED" operation="signal"'`). `/etc/apparmor.d/cri-containerd.apparmor.d` adds the upstream stacked-peer rules (k3s#15079). k3s 1.35 (containerd 2.2.x) never gets the fix; v1.36.8+/v1.37.4+ do. Remove the file once every node runs one of those.
- Control plane is HA via kube-vip; LB address is `k8s.core.wynning.tech`.
- Gateway: envoy-gateway, with three Gateway IPs (external/internal/tailscale, see `SVC_ENVOY_GATEWAY_*` in `components/cluster-vars`).
- Storage: longhorn for distributed in-cluster volumes; Synology NFS for bulk (the gotchas for mounting a new NFS share are in `operations.md` / `troubleshooting.md` — UID/GID 1000 alignment is the load-bearing detail).
- Postgres: cloudnative-pg cluster at `postgres-rw.default.svc.cluster.local:5432` (`SVC_POSTGRES_HOST`).
- New node bootstrap (master or worker `curl ... | sh` commands with the exact k3s flags) lives in `operations.md`.

## Conventions

- `# yaml-language-server: $schema=...` headers at the top of manifests are intentional — they point editors at the right schema (often `k8s-schemas.wynning.tech` for Flux CRDs, JSON Schema Store for Kustomize, bjw-s repo for app-template). Keep them on new files.
- Renovate watches all `*.yaml` for Flux/Helm/Kubernetes image tags via `.renovaterc.json5` + the rules in `.renovate/`. Image tags are managed by Renovate — don't manually bump unless intentional. Quote a tag that reads as a number (`tag: "18.7"`): YAML turns an unquoted `19.0` into `19`, so Renovate rejects its own edit ("Error updating branch: update failure") and never opens the PR.
- Pre-commit is yamllint + whitespace/EOL fixes + smartquote removal. Run `task precommit:run` if a hook fails on commit.
- Group-level `kustomization.yaml` lists apps explicitly (with commented-out entries to disable an app). Disabling an app is a one-line comment in that file, not a directory delete.
- Issues/PRs live on Forgejo (`forge.wynning.tech/james/home-ops`), not GitHub. Always use the `fjo` CLI to talk to Forgejo (e.g. `fjo issue view 650`) — not `gh`, `tea`, or raw API calls.
- Every PR gets an automated review from **Kritika**: one bot comment (`<!-- kritika:pr-N -->`, Findings list, footer `Last reviewed commit: <sha>`) that is edited in place on each push. Opening a PR is not the end of the task: wait until that footer names the PR's current head, read every finding, fix or rebut each one in the PR, and repeat after every push. Disagree with a finding? Say so in the PR and escalate to the user; never silently ignore it. Findings often catch repo-specific traps (Flux `envsubst` eating `$VAR` in scripts, Forgejo-vs-GitHub Actions semantics) that local checks cannot. Full procedure in `AGENTS.md`.

## Operations notes

Operational knowledge that isn't derivable from the manifests — read before sizing resources, judging an image pin, or placing a disk-heavy workload.

- **CPU resources (2026-08)** — requests are sized from observed p95 (Prometheus), floored at `25m` and rounded onto a coarse ladder up to `1000m`. **No CPU limits anywhere**. Never add a CPU limit to a new workload.
- **Memory resources (2026-11)** — Burstable, not Guaranteed: `requests.memory` = 14d p95 working set × 1.25 rounded up onto the ladder (64/128/192/256/384/512/768/1024/1536/2048…Mi, floor 64Mi); `limits.memory` = 2× the request, or higher with an in-manifest comment where real bursts exist (transcodes, ML models, library scans). The old request == limit rule was only ever followed by a quarter of the manifests and left three amd64 nodes at 96–99 % requested while using half that, so the cluster could not absorb one drained node. Workloads with no history start at 128Mi/256Mi and get resized after a week. Nodes must stay below ~75 % requested so any one amd64 node can drain. Watch for LimitRanges — a namespace `default.cpu` silently re-injects a ceiling on every pod; the `comms` LimitRange was deleted for that reason (2026-08), others may still exist. Deliberate exceptions are commented in-manifest (e.g. trivy scan jobs keep a 1-core limit by design).
- **charts-mirror trap** — `ghcr.io/home-operations/charts-mirror` dropped cilium in Jan 2026 (upstream ships its own OCI chart), so cilium now comes from `oci://quay.io/cilium/charts/cilium`. Other mirror-pinned charts can lag or be dropped the same way — check the upstream OCI/Helm repo before assuming a mirror pin is current. The mirror is still the only practical OCI source for longhorn, tailscale-operator, alloy, keda, descheduler, external-dns.
- **Renovate blind spots** — OCIRepository `ref.tag` pins (the split `url:` + `ref.tag` form, e.g. cilium) and CNPG `Cluster.spec.imageName` pins (postgresql, vectorchord) get no PRs from any built-in manager; postgres silently sat on `16.1-13` for ~2 years. Custom managers covering both were added in `.renovate/customManagers.json5` (2026-08). Before calling an image current or stale, check whether Renovate can actually see it. An image repo upstream stops publishing looks the same as an up-to-date one: `ghcr.io/berriai/litellm-non_root` ended at 1.110.4 when LiteLLM folded its variants into `ghcr.io/berriai/litellm` (2026-11), and nothing flagged it for a month. When a pin's newest tag is weeks older than the project's releases, check the upstream changelog for a renamed or discontinued image.
- **Changed upstream defaults (2026-12)** — an update can break things with no manifest diff. external-dns 0.21 → 0.24 (#2954) moved the default annotation prefix to `external-dns.kubernetes.io/`; `cloudflare-dns-towonel` then ignored the gateway's `target` and published a ClusterIP for every public hostname for four days. That instance now pins `--annotation-prefix=external-dns.alpha.kubernetes.io/`. For a jump over several versions, read the application's release notes for each one, not just the chart's. Guards added after it: Gatus `public` group (resolves at 1.1.1.1, expects the VPS address), the `Risk label` workflow, and Renovate minor/major reviews on the default Kritika model.
- **muspelheim disk history** — until 2026-11-09 its etcd WAL shared a DRAM-less Crucial BX500 with Longhorn; I/O bursts stalled etcd commits 2-4s → k3s leader-lease expiry → restart → defrag cascade. OS + etcd were moved to a 500GB NVMe (`muspelheim-nvme-swap.md`); the restrictions that came from it (anti-muspelheim affinities, gVisor exclusion, "no new disk-heavy workloads") were lifted 2026-11-11 once etcd fsync on muspelheim matched the other members. What remains: `/storage` (Longhorn **and** local-path on this node) is still the BX500, so it is a slow replica/PV target, not an etcd hazard; the `kopiur-staging` Longhorn tag stays off it for that reason. `concurrent-replica-rebuild-per-node-limit` went back from `1` to `2` on 2026-11-23 after a load test showed no etcd impact (`helm-release.yaml`).
- **k3s upgrade outage (2026-12-22)** — the system-upgrade Plans drain one node at a time but never wait for Longhorn to rebuild before moving to the next. After svartalfheim and muspelheim, 30 volumes had their only healthy replica on helheim; `block-for-eviction-if-contains-last-replica` then held those volumes attached to cordoned helheim while their pods sat `Pending` elsewhere (Forgejo, Home Assistant, the *arr apps: ~20 min). Rebuilds could not catch up because Longhorn's snapshot-purge limiter (`snapshot-heavy-task-concurrent-limit`) polls every engine before each rebuild and hung on niflheim's unreachable engines, leaving phantom "rebuild already in flight" replicas that filled each node's two rebuild slots. Before the next node upgrade: every volume `healthy`, no node with broken pod networking, and upgrade one node at a time by hand (Plan `nodeSelector`), checking Longhorn between nodes.
- **Cilium 1.20 needs kernel BTF** — it loads its socket-LB programs with CO-RE relocations, which fail on kernels without `/sys/kernel/btf/vmlinux` (`failed loading eBPF collection … apply CO-RE relocation`). niflheim (Ubuntu 22.04, `5.15.0-*-raspi`) has none: its agent starts, but new pods there get no network (`Cilium API client timeout exceeded`) and its Longhorn engines become unreachable. Check BTF on every node before a Cilium minor upgrade.
- **Infra inventory** — nodes are helheim, jotunheim (amd64 OptiPlex worker, joining 2026-12), muspelheim, nidavellir (coral-tpu, idle; i915) and svartalfheim (niflheim, the arm64 Pi 4, retired 2026-12-22), plus **heimdall**, the off-cluster OVH VPS that is the public ingress edge and towonel hub (not Flux-managed; Compose stacks in `docker/vps`). Bulk storage is a Synology DS220+ on spinning enterprise disks — NAS disk I/O alerts are expected noise, not worth chasing unless egregious. The NAS also runs Compose stacks (garage S3, zot registry) from `docker/nas`, deployed by doco-cd like the VPS. Full inventory in `hardware.md`.

## Reference docs in repo

`README.md` (high-level), `operations.md` (cluster bring-up + new NFS share recipe), `EmbeddedRegistry.md` (Spegel setup), `dns.md` (Mikrotik + AdGuard DNS topology), `tailscale.md` (tailnet devices, tags, grants and why — the policy itself lives only in the Tailscale console), `hardware.md` (node inventory), `troubleshooting.md` (one-liners for common queries).

## Other Reference Repositories

ondr0p's repository is a good general reference:
https://github.com/onedr0p/home-ops

erwan has some great ideas:
https://github.com/eleboucher/homelab/

haraldkoch is good and also uses longhorn with volsync:
https://github.com/haraldkoch/kochhaus-home

gabe565 has some good stuff:
https://github.com/gabe565/home-ops

Tanguille's cluster is another useful reference:
https://github.com/Tanguille/cluster
