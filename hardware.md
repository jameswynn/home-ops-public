# Hardware

## K8S Servers

| Role | Name         | Specs               | OS           | CPU                    | RAM  | Storage   | Purpose                    |
| ---- | ------------ | ------------------- | ------------ | ---------------------- | ---- | --------- | -------------------------- |
| K8S  | helheim      | HP EliteDesk 800 G5 | Ubuntu 24.04 | i5-9500T CPU @ 2.20GHz | 32GB | 256GB NVMe (OS/etcd) + 1TB NVMe (Longhorn) | k3s master node            |
| K8S  | svartalfheim | HP 600 G2 Micro     | Ubuntu 24.04 | i5-6500T CPU @ 2.50Ghz | 32GB | 512GB NVMe (OS/etcd) + 1TB SATA (Longhorn) | k3s master node, conbee    |
| K8S  | muspelheim   | HP 600 G2 Micro     | Ubuntu 24.04 | i5-6500T CPU @ 2.50Ghz | 32GB | 500GB NVMe + 1TB SSD | k3s master node, ZBT-2     |
| K8S  | nidavellir   | HP ProDesk 600 G2 DM | Ubuntu 24.04 | i7-6700T CPU @ 2.80Ghz | 32GB | 512GB SATA SSD (OS + Longhorn) | k3s worker node, coral tpu |
| —    | niflheim     | Raspberry Pi 4      | Ubuntu 22.04 | ARM64 1.5GHz Quad Core | 8GB  | 1TB SSD   | Retired 2026-12-22 (kernel lacks BTF, which Cilium 1.20 needs) |
| K8S  | jotunheim    | Dell OptiPlex 7010 USFF | Ubuntu 26.04 | i5-3470S CPU @ 2.90GHz | 16GB | 1TB SATA SSD (OS + Longhorn) | k3s worker node (joining) |

### Node disk layout

Control-plane nodes run etcd (`/var/lib/rancher/k3s/server/db`, on `/`) and a
Longhorn replica store (`/storage`, Longhorn `defaultDataPath`). Whether those
two share a physical disk is the thing that matters — see the muspelheim disk
history in `CLAUDE.md`. On every node `/storage` also holds local-path PVs
(`/storage/local-path`); a new node needs its own `nodePathMap` entry in the
local-path-provisioner HelmRelease, or its PVs land on `/`.

| Node         | Disk                                        | Holds                                   | Notes |
| ------------ | ------------------------------------------- | --------------------------------------- | ----- |
| muspelheim   | SanDisk Optimus GX 7100 500GB, M.2 NVMe     | `/boot/efi`, `/boot`, `ubuntu-vg/ubuntu-lv` (`/`, 300G) | Added 2026-11-09; OS + etcd moved here via `pvmove`. |
| muspelheim   | Crucial BX500 1TB, 2.5" SATA (DRAM-less)    | `ubuntu-vg/storage` (`/storage`, 828G)  | Longhorn only since 2026-11-09. 100G of freed extents + stale `sda1`/`sda2` boot partitions pending cleanup (#2501). |
| helheim      | Intel SSDPEKKW256G7 (600p) 256GB, M.2 NVMe  | `/boot/efi`, `/boot`, `vg0/ubuntu` (`/`, 200G); 38G free | Added 2026-11-17; OS + etcd moved here via `pvmove`. 2016-era TLC, 72 TBW rating, 25% used, runs 55–72 °C and has a static `media_errors` count of 16111 (unchanged through a full read scan). Fine for now; replace with a current 1TB TLC drive before trusting it long-term. |
| helheim      | "F8N DM" 1TB, M.2 NVMe                      | `vg0/storage` (`/storage`, 600G, Longhorn + local-path PVs under `/storage/local-path`); stale `nvme1n1p1`/`p2` boot partitions | Longhorn and local-path only since 2026-11-17. 61% worn, thermal-throttles under sustained load (1593 T1 transitions). **Enumerates as `nvme1n1` since the reboot; the 600p is `nvme0n1`** — the order swapped. |
| svartalfheim | Intel SSDPEKKF512G8L (Pro 7600p) 512GB, M.2 NVMe | `/boot/efi`, `/boot`, `ubuntu-vg/ubuntu-lv` (`/`, 100G); 374G free | Added 2026-11-17 (moved from helheim, where it held an unused Windows install); OS + etcd moved here via `pvmove`. 1% used. Secure Boot is enabled on this host; the ESP boots via the signed shim. |
| svartalfheim | Samsung 870 EVO 1TB, 2.5" SATA              | `ubuntu-vg/storage` (`/storage`, 700G, Longhorn + local-path); `ubuntu-vg/local-path` (128G, unmounted, rollback copy); 100G free; stale `sda1`/`sda2` boot partitions | Longhorn + local-path only since 2026-11-17. 175 TB written, 0 reallocated. local-path moved from its own LV to `/storage/local-path` on 2026-12-28, after kopiur's daily verify caches filled the LV and crash-looped `default/postgres-1`. `/etc/fstab` bind-mounts it at `/var/lib/rancher/k3s/storage`, the path older PVs still use. Longhorn reserves 206GiB of `/storage` for it (`storageReserved` on `nodes.longhorn.io`, set by hand). The old LV can be removed once the move has proved itself (#2659). |
| nidavellir   | Timetec 30TT253X2-512G 512GB, 2.5" SATA      | `/boot/efi`, `/boot`, `ubuntu-vg/ubuntu-lv` (`/`, 100G, 78% used), `ubuntu-vg/storage` (`/storage`, 374G, Longhorn + local-path); VG fully allocated (0 free) | Surveyed 2026-11-30. Budget drive (cache size not reported; DRAM-less is likely but unconfirmed). FW U0706A0, 6 Gb/s link, SMART PASSED: 0 reallocated/pending/uncorrectable/CRC, 31,093 power-on hours, 40 °C, 23% endurance used (device statistics; attributes 167/168 read as average erase count 1168 of 5050 rated, assuming the usual Silicon Motion layout). Healthy but slow, and the only node with OS and Longhorn on one disk: 7-day average write latency 4.6 ms and 24% busy vs 0.6–1.8 ms and 2–6% on the other nodes. During a 23G kopiur staging clone it sustained only 17–35 MB/s writes at 85–89% busy (forgejo's clone: 35–49 min here vs 6–7 min on helheim's NVMe). Longhorn has 550G scheduled against 394G max. The M.2 slot is empty (no NVMe device); fitting an NVMe and moving `/` or Longhorn onto it, as was done on muspelheim and svartalfheim, would separate OS and replica I/O. |
| jotunheim    | 1TB SATA SSD                                | `/boot/efi` (1G), `/boot` (2G), `ubuntu-vg/ubuntu-lv` (`/`, 150G), `ubuntu-vg/storage` (`/storage`, 700G); ~78G free in the VG | Installed 2026-12-21. 192.168.1.16 via the `lease65` static DHCP lease. Swap file `/swap.img` (4G) from the installer; prepare.yaml disables it. |

Other nidavellir hardware (surveyed 2026-11-30): BIOS N22 Ver. 02.58 (2022-07-29),
2× 16GB DDR4-2133 SO-DIMM (Samsung M471A2K43BB1-CPB) in DIMM1/DIMM3, Intel Q170-family
AHCI SATA. The Coral USB Accelerator enumerates as `1a6e:089a` (Global Unichip), its
pre-firmware ID: no runtime has initialised it. Frigate's `edgetpu` detector is commented
out in `apps/home/frigate/app/config.yaml`, so Frigate's `coral-tpu` node pin is commented
out too (2026-12-01); it now schedules on any node with an Intel GPU.

## Other Servers

| Role    | Name      | Specs                | OS           | CPU                    | RAM   | Storage | Purpose |
| ------- | --------- | -------------------- | ------------ | ---------------------- | ----- | ------- | ------- |
| Utility | midgard   | Raspbery Pi 3B+ r1.2 | Ubuntu 20.04 | ARM64 1.4GHz Quad Core | 1GB   | 32GB SD | cups, nut |
| VPS     | heimdall  | OVH VPS              | —            | —                      | —     | —       | Public ingress edge — towonel tunnel hub, Caddy L4 edge, CrowdSec, forge runner |

**heimdall** is the off-site VPS (OVH, public IP `15.204.118.232` — the target of
`towonel.wynning.tech`). It is not a k3s node; it runs Docker Compose stacks deployed by
doco-cd from `docker/vps/`, and joins the tailnet so the cluster is reachable privately.
See [`docker/vps/README.md`](docker/vps/README.md) and the towonel section of
[`operations.md`](operations.md).

## Network

| Type   | Description                                            | Purpose                     |
| ------ | ------------------------------------------------------ | --------------------------- |
| Modem  | AT&T BGW320-500                                        | Internet                    |
| Router | Mikrotik hEX S                                         | WAN Router                  |
| Switch | TP-Link TL-SG1428PE 24 Port Gigabit PoE Managed Switch | Primary Infra Switch        |
| Switch | TP-Link TL-SG108 Unmanaged 8 Port Switch               | Workstation Switch          |
| Switch | TP-Link TL-SG105E EasySmart 5 Port Switch              | Entertainment Center Switch |
| AP     | Ubiquiti UAP-AC-PRO-US                                 | Wifi                        |
| NAS    | Synology DS220+ /w 10GB RAM, 2x 14TB IronWolf          | NAS (+ Compose stacks: `docker/nas`) |

## Cameras

| Type                             | Location    | Notes |
| -------------------------------- | ----------- | ----- |
| Amcrest 1080p Outdoor PoE Camera | Front Porch |       |
| Amcrest 1080p Outdoor PoE Camera | Driveway    |       |

## Miscellaneous

| Type       | Description                     | Purpose                                 |
| ---------- | ------------------------------- | --------------------------------------- |
| UPS        | CyberPower CP1500PFCRM2U 1500VA | Infrastructure UPS                      |
| Zigbee     | ZBT-2                           | Zigbee USB Gateway                      |
| Zigbee     | Conbee II                       | Zigbee USB Gateway for janky Aqara      |
| Smart Plug | Sengled E1C-NB7                 | Monitoring overall power usage of infra |

## Power Statistics

Under nominal load, all infrastructure runs on **~135W**. According To the UPS it should keep the infrastructure running for about **60 minutes**. But as soon as the power is cut it goes down to about 20 minutes pretty immediately. Need to investigate that further.


## Network Topology

AT&T Modem: BGW320-500

Router: MikroTik hEXs

### VLAN Config

VLAN10 for Servers
- Expose to all:
  - cluster port 443 for internal gateway
  - cluster port 443 for external gateway

VLAN20 for IoT (and Cameras)
- Limit communication between all devices.
- Expose to Servers:
  - What does HA need to access?

VLAN30 for Workstations.
- Expose none
