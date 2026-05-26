# ANF CRR For Migration Performance Test Environment

Modular bash scripts to generate realistic VDI profile workloads on an **Azure NetApp Files (ANF)** NFS volume and measure **Cross-Region Replication (CRR)** performance.

---

## Directory structure

```
anf-crr-perf-test/
└── scripts/
    ├── 00_provision_infra.sh     # Provision all Azure resources (idempotent)
    ├── 01_setup.sh               # Mount NFS volume + create VDI folder scaffold
    ├── 02_generate_data.sh       # Generate ~1 TB of mixed-size VDI profile data
    ├── 03_fio_workload.fio       # FIO job file (mixed seq + random workload)
    ├── 03_run_fio.sh             # Wrapper to launch FIO workload
    ├── 04_monitor.sh             # Capture throughput, IOPS, CPU → CSV
    ├── 05_replication_timing.sh  # Measure CRR replication lag via marker file
    ├── 06_setup_replication.sh   # Create CRR DataProtection volume + suspend for testing
    └── 99_destroy.sh             # Tear down ALL Azure resources created by this test env
```

---

## Infrastructure overview

The diagram below shows all Azure resources created by `00_provision_infra.sh`.

```mermaid
flowchart TB
    subgraph SRC["Southeast Asia - Source"]
        SRC_ANF_SUB["anf-subnet 10.1.1.0/24<br>delegated: Netapp/volumes"]
        SRC_WL_SUB["workload-subnet 10.1.2.0/24"]
        SRC_POOL["Pool: anfcrr-src-pool<br>Flexible / Manual QoS / 1 TiB"]
        SRC_VOL["Volume: anfcrr-src-vol<br>NFSv4.1 / 1 TiB / 128 MiB/s"]
        SRC_NSG["NSG: anfcrr-src-nsg<br>Allow TCP 22 inbound"]
        SRC_VM["VM: anfcrr-src-vm<br>Standard_D2s_v3 / Ubuntu 22.04"]

        SRC_POOL --> SRC_VOL
        SRC_WL_SUB --> SRC_NSG
        SRC_NSG --> SRC_VM
        SRC_ANF_SUB -.-> SRC_VOL
        SRC_VOL -.->|NFS mount| SRC_VM
    end

    subgraph DST["Malaysia West - Destination"]
        DST_ANF_SUB["anf-subnet 10.2.1.0/24<br>delegated: Netapp/volumes"]
        DST_POOL["Pool: anfcrr-dst-pool<br>Flexible / Manual QoS / 1 TiB"]
        DST_VOL["anfcrr-dst-vol<br>DataProtection / NFSv4.1<br>(06_setup_replication.sh)"]

        DST_POOL --> DST_VOL
        DST_ANF_SUB -.-> DST_VOL
    end

    SRC_VOL -.->|06_setup_replication.sh| DST_VOL
```

### `00_provision_infra.sh` — Infrastructure Provisioner

Provisions all Azure resources needed for the CRR replication-timing test in a single run. Every step checks whether the resource already exists before creating it — **safe to re-run after any failure**.

```bash
bash scripts/00_provision_infra.sh [OPTIONS]

# Dry-run first to review all az commands without executing:
bash scripts/00_provision_infra.sh --dry-run

# Full run with a custom prefix and subscription:
bash scripts/00_provision_infra.sh \
    --prefix        mytest \
    --subscription  <subscription-id>
```

| Argument | Default | Description |
|---|---|---|
| `--prefix` | `anfcrr` | Short prefix applied to all resource names |
| `--subscription` | *(current)* | Azure subscription ID |
| `--src-rg` | `<prefix>-src-rg` | Source resource group name |
| `--dst-rg` | `<prefix>-dst-rg` | Destination resource group name |
| `--pool-size` | `1` | Capacity pool size in TiB |
| `--pool-throughput` | `128` | Pool throughput cap in MiB/s (manual QoS) |
| `--vol-size` | `1024` | Volume quota in GiB |
| `--vol-throughput` | `128` | Volume throughput in MiB/s (manual QoS) |
| `--admin-user` | `azureuser` | VM admin username |
| `--admin-password` | *(prompted)* | VM admin password (prompted securely if omitted) |
| `--dry-run` | *(off)* | Print `az` commands without executing |

**Provisioning phases:**

| Phase | Resources created |
|---|---|
| 1 | Resource groups (Southeast Asia + Malaysia West) |
| 2 | VNets, ANF-delegated subnets, workload subnet |
| 3 | NSG with SSH inbound rule → attached to workload subnet |
| 4 | ANF accounts + Flexible/manual-QoS capacity pools |
| 5 | Source NFS volume (NFSv4.1, Standard network features) |
| 6 | Source VM (Standard_D2s_v3, Ubuntu 22.04, password auth) |
| 7 | Summary printout with IP addresses and next-step commands |

> **Idempotency:** each phase uses `az ... show` to check existence before calling `az ... create`.  
> Re-running the script after a partial failure resumes from the first missing resource.

---

### `06_setup_replication.sh` — CRR Replication Setup

Creates the destination DataProtection volume, authorizes replication, waits for the baseline to complete (fast on an empty source), then suspends replication.  Run this **after** `00_provision_infra.sh` and **before** `02_generate_data.sh`.

```bash
bash scripts/06_setup_replication.sh [OPTIONS]
```

| Argument | Default | Description |
|---|---|---|
| `--prefix` | `anfcrr` | Short prefix applied to all resource names |
| `--subscription` | *(current)* | Azure subscription ID |
| `--src-rg` | `<prefix>-src-rg` | Source resource group |
| `--dst-rg` | `<prefix>-dst-rg` | Destination resource group |
| `--vol-size` | `1024` | Volume quota in GiB |
| `--vol-throughput` | `128` | Volume throughput in MiB/s (manual QoS) |
| `--replication-schedule` | `_10minutely` | CRR schedule: `_10minutely` \| `hourly` \| `daily` |
| `--dry-run` | *(off)* | Print `az` commands without executing |

**Replication setup steps:**

| Step | Action |
|---|---|
| 1 | Pre-flight: verify destination pool exists |
| 2 | Create destination DataProtection volume |
| 3 | Authorize replication on source (`az netappfiles volume replication approve`) |
| 4 | Poll baseline completion (`mirrorState=Mirrored`, `relationshipStatus=Idle`) |
| 5 | Suspend replication — destination frozen, source ready for data generation |

> **Why suspend before generating data?**  Suspending after the empty-source baseline means the first resume captures exactly the data written by `02_generate_data.sh` — nothing more, nothing less.

---

### `99_destroy.sh` — Tear Down

Permanently deletes **all** Azure resources created by this test environment.  Run this when you are finished and want to avoid ongoing costs.

> **Irreversible.** This deletes both resource groups and everything inside them.

```bash
# Dry-run first to review what will be deleted (no changes made)
bash scripts/99_destroy.sh --prefix <prefix> --dry-run

# Destroy everything (prompts for confirmation)
bash scripts/99_destroy.sh --prefix <prefix>

# Skip confirmation prompt
bash scripts/99_destroy.sh --prefix <prefix> --yes
```

| Argument | Default | Description |
|---|---|---|
| `--prefix` | `anfcrr` | Short prefix applied to all resource names |
| `--subscription` | *(current)* | Azure subscription ID |
| `--src-rg` | `<prefix>-src-rg` | Source resource group |
| `--dst-rg` | `<prefix>-dst-rg` | Destination resource group |
| `--yes` | *(off)* | Skip the confirmation prompt |
| `--dry-run` | *(off)* | Print `az` commands without executing |

**Destruction phases:**

| Phase | Action |
|---|---|
| 1 | Suspend CRR replication, then force-delete destination volume (`?forceDelete=true`) to break the replication peer |
| 2 | Delete destination resource group (cascades ANF account, pool, VNet) |
| 3 | Delete source resource group (cascades ANF account, pool, volume, VM, NIC, NSG, VNet) |
| 4 | Wait for both deletions to complete (up to 30 min) |

> Both resource group deletions are initiated with `--no-wait` so they run in parallel, reducing total wall-clock time.

---

## Prerequisites

Run once on the source VM (or let `01_setup.sh` install them automatically):

```bash
sudo apt-get install -y nfs-common pv fio sysstat
```

| Package | Purpose |
|---|---|
| `nfs-common` | NFS mount support |
| `pv` | Per-worker write rate cap in `02_generate_data.sh` |
| `fio` | Mixed I/O workload in `03_run_fio.sh` |
| `sysstat` | Optional: `iostat` / `sar` for supplemental monitoring |

---

## Workload scripts

### `01_setup.sh` — Mount & Scaffold

Mounts the ANF NFS volume, validates the mount with a write/read probe, and creates a realistic VDI user-profile folder tree under `<mount>/profiles/`.

**Run as root:**

```bash
sudo bash scripts/01_setup.sh \
    --nfs-server  10.1.1.4 \
    --nfs-export  /anfvol01 \
    --mount-point /mnt/anf \
    --user-count  50
```

| Argument | Default | Description |
|---|---|---|
| `--nfs-server` | *(required)* | ANF NFS server IP |
| `--nfs-export` | *(required)* | Export path (e.g. `/anfvol01`) |
| `--mount-point` | `/mnt/anf` | Local mount target |
| `--user-count` | `50` | Number of VDI user profile directories to create |

**Folder tree created per user:**

```
profiles/user001/
├── AppData/Local/Temp
├── AppData/Local/Microsoft/Windows/INetCache
├── AppData/Roaming/Microsoft
├── AppData/LocalLow
├── Documents
├── Desktop
├── Downloads
├── Pictures
├── Videos
├── Temp
└── Cache
```

---

### `02_generate_data.sh` — Data Generator

Generates ~1 TB of realistically sized VDI profile data at ~128 MB/s using N parallel workers, each rate-capped with `pv`.

```bash
bash scripts/02_generate_data.sh \
    --mount-point /mnt/anf \
    --target-gb   1024 \
    --rate-mbs    128 \
    --workers     8
```

| Argument | Default | Description |
|---|---|---|
| `--mount-point` | `/mnt/anf` | NFS mount root |
| `--target-gb` | `1024` | Total GB to generate |
| `--rate-mbs` | `128` | Total write throughput cap (MB/s) |
| `--workers` | `8` | Parallel writer threads |
| `--log-file` | auto-named | Log output file path |
| `--no-random` | *(off)* | Use `/dev/zero` instead of `/dev/urandom` — faster but compressible |

**File size distribution:**

| Category | Size range | Proportion | Simulates |
|---|---|---|---|
| Small | 1 KB – 1 MB | 70 % | Registry, config, session tokens |
| Medium | 1 MB – 100 MB | 25 % | Office docs, browser cache |
| Large | 1 GB | 5 % | FSLogix containers, VHDX |

**Expected runtime at 128 MB/s:** ~2.3 hours for 1 TB.

---

### `03_run_fio.sh` — FIO Workload

Runs the mixed FIO job file (`03_fio_workload.fio`) against the NFS volume, combining sequential write, random write, and random read in parallel.

```bash
bash scripts/03_run_fio.sh \
    --mount-point /mnt/anf \
    --runtime     300 \
    --rate-mbs    128 \
    --jobs        4
```

| Argument | Default | Description |
|---|---|---|
| `--mount-point` | `/mnt/anf` | NFS mount root |
| `--runtime` | `300` | Test duration in seconds |
| `--rate-mbs` | `128` | Total write MB/s cap |
| `--jobs` | `4` | Parallel jobs per write section |
| `--output` | auto-named | JSON results file |

**FIO workload profile (`03_fio_workload.fio`):**

| Section | Pattern | Block size | Jobs | Rate per job | Simulates |
|---|---|---|---|---|---|
| `seq-write` | Sequential write | 1 MB | 4 | 16 MB/s | VHDX copy, profile backup |
| `rand-write` | Random write | 4 KB | 4 | 16 MB/s | Active VDI session activity |
| `rand-read` | Random read | 4 KB | 4 | *(uncapped)* | VDI login / profile load |

Per-second bandwidth, IOPS, and latency logs are written to `fio_bw.1.log`, `fio_iops.1.log`, and `fio_lat.1.log`.

---

### `04_monitor.sh` — Metrics Collector

Samples NFS I/O and CPU statistics every N seconds, writing each sample as a CSV row.  Run in a **separate terminal** while `02_generate_data.sh` or `03_run_fio.sh` is active.

```bash
bash scripts/04_monitor.sh \
    --mount-point /mnt/anf \
    --interval    5 \
    --output      metrics.csv
```

| Argument | Default | Description |
|---|---|---|
| `--mount-point` | `/mnt/anf` | NFS mount to monitor |
| `--interval` | `5` | Sample interval in seconds |
| `--duration` | `0` (∞) | Stop after N seconds; `0` = run until Ctrl+C |
| `--output` | auto-named | CSV output file |

**CSV columns:**

```
timestamp, elapsed_s,
cpu_user_pct, cpu_sys_pct, cpu_iowait_pct, cpu_idle_pct,
nfs_read_mbs, nfs_write_mbs,
nfs_read_iops, nfs_write_iops,
nfs_read_avg_rtt_ms, nfs_write_avg_rtt_ms
```

Metrics are read directly from `/proc/stat` (CPU) and `/proc/self/mountstats` (NFS) — no external tools required.

---

### `05_replication_timing.sh` — CRR Lag Measurement

Measures the replication lag between the source and destination ANF volumes using a JSON marker file.

**Phase 1 — Source VM** (after data generation completes):

```bash
bash scripts/05_replication_timing.sh source \
    --mount-point /mnt/anf-source \
    --batch-id    run001
```

This writes and syncs a marker file:
```
/mnt/anf-source/profiles/_crr_markers/crr_marker_run001.json
```

**Phase 2 — Destination VM** (start before or immediately after phase 1):

```bash
bash scripts/05_replication_timing.sh destination \
    --mount-point   /mnt/anf-dest \
    --batch-id      run001 \
    --timeout       7200 \
    --poll-interval 10
```

The script polls every 10 seconds until the marker file appears on the destination volume, then calculates and logs the lag.

| Argument | Default | Description |
|---|---|---|
| `--mount-point` | `/mnt/anf` | NFS mount root |
| `--marker-dir` | `<mount>/profiles/_crr_markers` | Marker file directory |
| `--marker-prefix` | `crr_marker` | File name prefix |
| `--batch-id` | timestamp | Unique run identifier |
| `--timeout` | `7200` | Max wait in seconds (destination mode) |
| `--poll-interval` | `10` | Poll interval in seconds (destination mode) |
| `--output` | auto-named | CSV results file (destination mode) |

**Output CSV (destination mode):**
```
batch_id, write_epoch_iso, detect_epoch_iso, lag_seconds, lag_minutes
```

**Effective throughput estimate:**
```
effective_MB_s = total_data_written_MB / lag_seconds
```

---

## Recommended test sequence

**Step 1 — Provision infrastructure** (local machine)

```bash
bash scripts/00_provision_infra.sh --prefix <prefix>
```

<details>
<summary>Expected output (re-run with existing resources; first run shows <code>Creating…</code> instead of <code>SKIP:</code>)</summary>

```
[2026-05-26 20:57:33] === ANF CRR Replication-Timing Test Infrastructure Provisioner ===
[2026-05-26 20:57:33] Source region        : southeastasia
[2026-05-26 20:57:33] Destination region   : malaysiawest
[2026-05-26 20:57:33] Source RG            : anfcrr-src-rg
[2026-05-26 20:57:33] Destination RG       : anfcrr-dst-rg
[2026-05-26 20:57:33] Pool service level   : Flexible (QoS: Manual)
[2026-05-26 20:57:33] Pool size            : 1 TiB
[2026-05-26 20:57:33] Pool throughput cap  : 128 MiB/s
[2026-05-26 20:57:33] Volume size          : 1024 GiB
[2026-05-26 20:57:33] Volume throughput    : 128 MiB/s
[2026-05-26 20:57:33] Replication sched.   : _10minutely
[2026-05-26 20:57:33] Dry-run              : false

[2026-05-26 20:57:34] Azure CLI version: 2.83.0
Enter VM admin password (12+ chars, upper+lower+digit+special):
Confirm VM admin password:
[2026-05-26 20:57:45] Active subscription: <subscription-id>

[2026-05-26 20:57:45] --- Phase 1: Resource groups ---
[2026-05-26 20:57:45] Ensuring source resource group: anfcrr-src-rg (southeastasia)
[2026-05-26 20:57:48] Ensuring destination resource group: anfcrr-dst-rg (malaysiawest)
[2026-05-26 20:57:50] --- Phase 2: Virtual networks and subnets ---
[2026-05-26 20:57:54] SKIP:  source VNet anfcrr-src-vnet already exists — skipping.
[2026-05-26 20:57:56] SKIP:  source ANF-delegated subnet anf-subnet already exists — skipping.
[2026-05-26 20:57:58] SKIP:  source workload subnet workload-subnet already exists — skipping.
[2026-05-26 20:58:00] SKIP:  destination VNet anfcrr-dst-vnet already exists — skipping.
[2026-05-26 20:58:02] SKIP:  destination ANF-delegated subnet anf-subnet already exists — skipping.
[2026-05-26 20:58:02] --- Phase 3: Network security group ---
[2026-05-26 20:58:04] SKIP:  NSG anfcrr-src-nsg already exists — skipping.
[2026-05-26 20:58:05] SKIP:  NSG rule Allow-SSH already exists — skipping.
[2026-05-26 20:58:05] Associating NSG anfcrr-src-nsg with workload subnet (idempotent)
[2026-05-26 20:58:09] --- Phase 4: ANF accounts and capacity pools ---
[2026-05-26 20:58:11] SKIP:  source ANF account anfcrr-src-anf already exists — skipping.
[2026-05-26 20:58:12] SKIP:  source capacity pool anfcrr-src-pool (1 TiB, Flexible, Manual QoS) already exists — skipping.
[2026-05-26 20:58:13] SKIP:  destination ANF account anfcrr-dst-anf already exists — skipping.
[2026-05-26 20:58:14] SKIP:  destination capacity pool anfcrr-dst-pool (1 TiB, Flexible, Manual QoS) already exists — skipping.
[2026-05-26 20:58:14] --- Phase 5: ANF volumes ---
[2026-05-26 20:58:15] SKIP:  source volume anfcrr-src-vol (1024 GiB, 128 MiB/s) already exists — skipping.
[2026-05-26 20:58:15] --- Phase 6: Source VM ---
[2026-05-26 20:58:17] Creating public IP anfcrr-src-pip…
[2026-05-26 20:58:23] Creating NIC anfcrr-src-nic…
[2026-05-26 20:58:30] Creating VM anfcrr-src-vm (Standard_D2s_v3, Ubuntu 22.04, password auth)…
[2026-05-26 20:58:40] VM creation started (--no-wait).  Waiting for provisioning…

[2026-05-26 20:59:11] ==========================================================
[2026-05-26 20:59:11]   Infrastructure provisioning complete
[2026-05-26 20:59:11] ==========================================================


  Source region  : southeastasia
  Source RG      : anfcrr-src-rg
  Source VNet    : anfcrr-src-vnet  (10.1.0.0/16)
    anf-subnet   : 10.1.1.0/24  [delegated: Microsoft.Netapp/volumes]
    workload     : 10.1.2.0/24
  Source ANF     : pool=anfcrr-src-pool  vol=anfcrr-src-vol  (Flexible/Manual, 128 MiB/s)
    mount IP     : 10.1.1.4
  Source VM      : anfcrr-src-vm  (Standard_D2s_v3)
    Public IP    : <public-ip>
    Login        : ssh azureuser@<public-ip>   (password auth)

  Destination region  : malaysiawest
  Destination RG      : anfcrr-dst-rg
  Destination VNet    : anfcrr-dst-vnet  (10.2.0.0/16)
    anf-subnet        : 10.2.1.0/24  [delegated: Microsoft.Netapp/volumes]
  Destination ANF     : pool=anfcrr-dst-pool  (ready — CRR volume not yet created)
  CRR setup           : run bash 06_setup_replication.sh --prefix anfcrr

  ── Re-run safety ────────────────────────────────────────────
  Each phase checks resource existence before creating.
  Re-run this script after any failure to resume safely.
  Use --dry-run first to verify what will actually execute.

  ── Next steps ───────────────────────────────────────────────
  1. SSH to source VM:
       ssh azureuser@<public-ip>

  2. Mount source ANF volume and scaffold test data:
       sudo bash 01_setup.sh --nfs-server 10.1.1.4 --nfs-export /anfcrr-src-vol

  3. Generate data on source:
       bash 02_generate_data.sh --mount-point /mnt/anf

  4. Set up CRR replication pair (AFTER data generation completes):
       bash 06_setup_replication.sh --prefix anfcrr

  5. Measure replication timing (run concurrently on source and destination):
       bash 05_replication_timing.sh source      --mount-point /mnt/anf-source --batch-id run001
       bash 05_replication_timing.sh destination --mount-point /mnt/anf-dest   --batch-id run001
```

</details>

**Step 2 — Set up CRR replication** (local machine, BEFORE data generation)

```bash
# Creates the DataProtection volume, waits for empty-source baseline, then suspends.
bash scripts/06_setup_replication.sh --prefix <prefix>
```

<details>
<summary>Expected output (empty source volume — baseline completes in ~3 minutes)</summary>

```
[2026-05-26 21:30:28] === ANF CRR Replication Setup ===
[2026-05-26 21:30:28] Source region        : southeastasia
[2026-05-26 21:30:28] Destination region   : malaysiawest
[2026-05-26 21:30:28] Source RG            : anfcrr-src-rg
[2026-05-26 21:30:28] Destination RG       : anfcrr-dst-rg
[2026-05-26 21:30:28] Replication schedule : _10minutely
[2026-05-26 21:30:28] Dry-run              : false

[2026-05-26 21:30:32] Pre-flight: destination pool anfcrr-dst-pool confirmed.
[2026-05-26 21:30:32] Retrieving source volume resource ID…
[2026-05-26 21:30:33] Source volume ID: /subscriptions/<subscription-id>/...volumes/anfcrr-src-vol
[2026-05-26 21:30:35] Creating destination DataProtection volume anfcrr-dst-vol (_10minutely)…
[2026-05-26 21:35:40] Authorizing CRR replication on source volume (safe to re-run)…
[2026-05-26 21:36:13] Replication authorization complete (or was already authorized).
[2026-05-26 21:36:13] Waiting for baseline replication to reach Mirrored/Idle…
[2026-05-26 21:36:13] (Should be fast — source volume is empty or nearly empty at this point.)
[2026-05-26 21:36:16]   mirrorState=Uninitialized  relationshipStatus=Idle
[2026-05-26 21:36:48]   mirrorState=Uninitialized  relationshipStatus=Idle
[2026-05-26 21:37:21]   mirrorState=Uninitialized  relationshipStatus=Idle
[2026-05-26 21:37:53]   mirrorState=Uninitialized  relationshipStatus=Idle
[2026-05-26 21:38:25]   mirrorState=Uninitialized  relationshipStatus=Idle
[2026-05-26 21:38:57]   mirrorState=Uninitialized  relationshipStatus=Idle
[2026-05-26 21:39:29]   mirrorState=Mirrored  relationshipStatus=Idle
[2026-05-26 21:39:29] Baseline complete. Suspending replication…
[2026-05-26 21:40:02] Replication suspended. Destination is frozen — safe to generate data on source.
[2026-05-26 21:40:02] ==========================================================
[2026-05-26 21:40:02]   CRR replication pair ready (replication SUSPENDED)
[2026-05-26 21:40:02] ==========================================================

  Source volume  : anfcrr-src-vol  (southeastasia)
  Dest volume    : anfcrr-dst-vol  (malaysiawest)  [DataProtection — SUSPENDED]
  Schedule       : _10minutely

  Replication is now SUSPENDED.

  ── Next steps ────────────────────────────────────────────────────────────────

  1. Generate test data on the source VM:
       bash 02_generate_data.sh --mount-point /mnt/anf --target-gb 1024

  2. When data generation finishes, resume replication and write a timing marker:

     [Terminal A]  Resume replication:
       az netappfiles volume replication resume \
           --resource-group anfcrr-dst-rg \
           --account-name   anfcrr-dst-anf \
           --pool-name      anfcrr-dst-pool \
           --volume-name    anfcrr-dst-vol

     [Terminal B — source VM]  Write timing marker immediately after resume:
       bash 05_replication_timing.sh source \
           --mount-point /mnt/anf --batch-id run001

     [Terminal C — destination VM]  Poll for marker arrival:
       bash 05_replication_timing.sh destination \
           --mount-point /mnt/anf-dest --batch-id run001 --timeout 7200
```

</details>

**Step 3 — Mount NFS and scaffold VDI folders** (source VM)

```bash
sudo bash scripts/01_setup.sh \
    --nfs-server <nfs-ip> \
    --nfs-export /<prefix>-src-vol
```

<details>
<summary>Expected output</summary>

```
[2026-05-26 11:46:32] Checking prerequisites…
[2026-05-26 11:46:32] All prerequisites already installed.
[2026-05-26 11:46:32] Creating mount point: /mnt/anf
[2026-05-26 11:46:32] Mounting 10.1.1.4:/anfcrr-src-vol  →  /mnt/anf
[2026-05-26 11:46:32]   Options: nfsvers=4.1,rsize=262144,wsize=262144,hard,timeo=600,retrans=2,noresvport
[2026-05-26 11:46:32] Mount succeeded.
[2026-05-26 11:46:32] Validating mount…
Filesystem              Type  Size  Used Avail Use% Mounted on
10.1.1.4:/anfcrr-src-vol nfs4  1.0T  512K  1.0T   1% /mnt/anf
10.1.1.4:/anfcrr-src-vol on /mnt/anf type nfs4 (rw,relatime,vers=4.1,rsize=262144,wsize=262144,
  namlen=255,hard,noresvport,proto=tcp,timeo=600,retrans=2,sec=sys,clientaddr=10.1.2.4,
  local_lock=none,addr=10.1.1.4)
[2026-05-26 11:46:32] Write probe: writing 1 MB to /mnt/anf/.mount_probe_5585
[2026-05-26 11:46:32] Read probe: reading back /mnt/anf/.mount_probe_5585
[2026-05-26 11:46:32] Mount I/O validation passed.
[2026-05-26 11:46:32] Creating VDI profile folder structure for 50 users…
[2026-05-26 11:46:37] Folder scaffold complete: 851 directories created.
[2026-05-26 11:46:37]
[2026-05-26 11:46:37] ==================================================
[2026-05-26 11:46:37]   Setup complete
[2026-05-26 11:46:37]   Mount point  : /mnt/anf
[2026-05-26 11:46:37]   Profiles dir : /mnt/anf/profiles
[2026-05-26 11:46:37]   Users        : 50
[2026-05-26 11:46:37] ==================================================
[2026-05-26 11:46:37]
[2026-05-26 11:46:37] Next step:
[2026-05-26 11:46:37]   bash 02_generate_data.sh --mount-point /mnt/anf
```

</details>

**Step 4 — Generate test data** (source VM)

```bash
bash scripts/02_generate_data.sh \
    --target-gb 1024 \
    --rate-mbs  128 \
    --workers   8
```

<details>
<summary>Expected output (in-progress — each worker logs files written; a <code>[progress]</code> summary prints every 30 s)</summary>

```
[2026-05-26 12:14:07] [progress]  151785/1048576 MB  |  avg 107 MB/s  |  1411s elapsed
[2026-05-26 12:14:05] [worker-5]  w5_1779797643158062481.dat  31744 KB  |  total 151659/1048576 MB
[2026-05-26 12:14:06] [worker-6]  w6_1779797640540555165.dat  79872 KB  |  total 151739/1048576 MB
[2026-05-26 12:14:06] [worker-3]  w3_1779797643063962068.dat  47104 KB  |  total 151785/1048576 MB
[2026-05-26 12:14:28] [worker-1]  w1_1779797593182062030.dat  1048576 KB  |  total 152926/1048576 MB
[2026-05-26 12:14:37] [progress]  154070/1048576 MB  |  avg 106 MB/s  |  1441s elapsed
...
^C[2026-05-26 12:14:45] Interrupted — waiting for workers to finish…
```

> The test in the Results section used ~100 GB of data (the 1 TB generation above was stopped early
> and data trimmed to ~100 GB with `rm -rf` + a `dd if=/dev/urandom` top-up file).

</details>

**Step 5 — Monitor while generating data** (source VM, separate terminal)

```bash
bash scripts/04_monitor.sh \
    --interval 5 \
    --output   metrics.csv
```

**Step 6 — Resume replication and measure** (start all three terminals simultaneously)

```
SOURCE VM                                   DESTINATION VM
─────────────────────────────────────────   ──────────────────────────────────
                                            # Terminal 1 – Start polling FIRST
                                            bash scripts/05_replication_timing.sh \
                                                destination \
                                                --mount-point /mnt/anf-dest \
                                                --batch-id    run001 \
                                                --timeout     7200

# Terminal 4 – Resume replication (T₀)
az netappfiles volume replication resume \
    --account-name   <prefix>-dst-anf \
    --pool-name      <prefix>-dst-pool \
    --name           <prefix>-dst-vol \
    --resource-group <prefix>-dst-rg

# Terminal 5 – Immediately write timing marker
bash scripts/05_replication_timing.sh \
    source \
    --mount-point /mnt/anf \
    --batch-id    run001
```

---

## Notes

- **Rate limiting** in `02_generate_data.sh` requires `pv` (`sudo apt-get install pv`).
- **NFS version**: scripts default to **NFSv4.1** with `rsize/wsize=262144` (256 KB), which is the ANF-recommended setting for maximising throughput.
- **`/dev/urandom` vs `/dev/zero`**: Random data avoids false-positive gains from storage efficiency features (deduplication, compression) if they are enabled on the ANF pool. Use `--no-random` for faster data generation when efficiency features are disabled.
- **ANF CRR schedule**: Replication runs on a schedule (hourly or every 10 minutes depending on your configuration). The marker approach measures the lag to the *next* replication cycle, not continuous streaming lag.
- The FIO workload and data generator can run concurrently; ensure their combined write rates stay within the provisioned ANF throughput limit.

---

## Results

### Test environment

| Parameter | Value |
|---|---|
| Source region | Southeast Asia |
| Destination region | Malaysia West |
| ANF service level | Flexible |
| Replication schedule | `_10minutely` |
| Source data size | ~100 GB (VDI profile data — mixed small/medium/large files) |
| Volume throughput (manual QoS) | 128 MiB/s |
| Test method | `06_setup_replication.sh --clean-dst` — full destination delete + recreate each run, measuring fresh baseline transfer time |

### Raw measurements (7 runs)

| Run | Transfer time (s) | Transfer time (min) |
|---|---|---|
| 1 | 280 | 4.7 |
| 2 | 162 | 2.7 |
| 3 | 116 | 1.9 |
| 4 | 384 | 6.4 |
| 5 | 162 | 2.7 |
| 6 | 454 | 7.6 |
| 7 | 202 | 3.4 |
| **Min** | **116** | **1.9** |
| **Average** | **251** | **4.2** |
| **Max** | **454** | **7.6** |

**Effective CRR throughput:**

| | MB/s |
|---|---|
| Best (shortest run) | ~862 MB/s |
| Average | ~398 MB/s |
| Worst (longest run) | ~220 MB/s |

### Projected transfer time by data volume

Projections use linear scaling from the 100 GB measurement (`time = 251s × target_GB / 100`).  
Actual results at larger scales may vary due to ANF scheduling, queue depth, and network conditions.

| Data size | Minimum (best case) | Average | Maximum (worst case) |
|---|---|---|---|
| 100 GB *(measured)* | 1.9 min | 4.2 min | 7.6 min |
| 10 TB | ~3.2 h | ~7.0 h | ~12.6 h |
| 100 TB | ~1.3 days | ~2.9 days | ~5.3 days |
| 500 TB | ~6.7 days | ~14.5 days | ~26.3 days |

> **Key finding:** For a CRR-as-migration scenario (Southeast Asia → Malaysia West, Flexible tier, 10-minutely schedule), ANF CRR can transfer ~100 GB in under 8 minutes at worst (~4 min average). At average throughput, a 10 TB migration completes within a single business day (~7 h). For 100 TB+ workloads, plan for a multi-day initial transfer window.
