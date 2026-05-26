#!/usr/bin/env bash
# =============================================================================
# 00_provision_infra.sh  –  ANF CRR replication-timing test infrastructure
# =============================================================================
# Provisions the complete Azure infrastructure needed to measure ANF
# Cross-Region Replication (CRR) timing between Southeast Asia (source)
# and Malaysia West (destination).
#
# What gets created
# -----------------
#   SOURCE  (Southeast Asia)
#     • Resource group
#     • VNet  10.1.0.0/16
#       ├── anf-subnet      10.1.1.0/24   (delegated to Microsoft.Netapp/volumes)
#       └── workload-subnet 10.1.2.0/24   (for the source Linux VM)
#     • ANF account + capacity pool (Flexible / manual QoS, 1 TiB)
#     • ANF source volume (NFS v4.1, 1 TiB, 128 MiB/s)
#     • Linux VM (Standard_D2s_v3) with public IP + password auth
#
#   DESTINATION  (Malaysia West)
#     • Resource group
#     • VNet  10.2.0.0/16
#       └── anf-subnet      10.2.1.0/24   (delegated to Microsoft.Netapp/volumes)
#     • ANF account + capacity pool (Flexible / manual QoS, 1 TiB)
#     NOTE: The DataProtection (CRR) volume is created separately by
#           06_setup_replication.sh — run that BEFORE data generation.
#
# Idempotency
# -----------
#   Every provisioning step checks whether the resource already exists before
#   calling az ... create.  Re-running the script after a partial failure is
#   safe – completed steps are skipped, and provisioning resumes from where
#   it left off.
#
# Usage
# -----
#   bash 00_provision_infra.sh [OPTIONS]
#
# OPTIONS
#   --prefix        <str>   Short resource-name prefix           (default: anfcrr)
#   --subscription  <id>    Azure subscription ID                (default: current)
#   --src-rg        <name>  Source resource group                (default: <prefix>-src-rg)
#   --dst-rg        <name>  Destination resource group           (default: <prefix>-dst-rg)
#   --pool-size     <TiB>   Capacity pool size in TiB            (default: 1)
#   --pool-throughput <MiB/s> Pool throughput cap (manual QoS)  (default: 128)
#   --vol-size      <GiB>   Volume quota in GiB                  (default: 1024)
#   --vol-throughput <MiB/s>  Volume throughput (manual QoS)    (default: 128)
#   --admin-user    <str>   VM admin username                    (default: azureuser)
#   --admin-password <str>  VM admin password (prompted if omitted)
#   --dry-run               Print commands without executing
#   -h|--help               Show this help and exit
#
# Notes
# -----
#   • Requires Azure CLI >= 2.50.  Run: az version
#   • Caller must be logged in:  az login
#   • CRR requires BOTH ANF accounts to be in the same subscription.
#   • Malaysia West region identifier: malaysiawest
#   • Flexible service level requires manual QoS (--qos-type Manual on pool).
# =============================================================================

set -euo pipefail
IFS=$'\n\t'

# ---------- Helpers -----------------------------------------------------------
log()   { printf '[%s] %s\n'         "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
skip()  { printf '[%s] SKIP:  %s\n'  "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
warn()  { printf '[%s] WARN:  %s\n'  "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
die()   { printf '[%s] ERROR: %s\n'  "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; exit 1; }

# Execute or print-only in dry-run mode
run() {
    if [[ "${DRY_RUN}" == "true" ]]; then
        printf '[DRY-RUN] %s\n' "$*"
    else
        "$@"
    fi
}

# exists <az show command...>
# Returns 0 if the resource exists, 1 if not (suppresses all output/errors).
exists() { "$@" &>/dev/null; }

# create_if_missing <label> <exists-cmd-array> <create-cmd-array>
# Skips the create command when the resource already exists.
create_if_missing() {
    local label="$1"; shift
    local -a check_cmd=(); local -a create_cmd=()
    # Commands are separated by '---'
    local in_create=false
    for arg in "$@"; do
        if [[ "$arg" == "---" ]]; then in_create=true; continue; fi
        if $in_create; then create_cmd+=("$arg"); else check_cmd+=("$arg"); fi
    done
    if exists "${check_cmd[@]}"; then
        skip "${label} already exists — skipping."
    else
        log "Creating ${label}…"
        run "${create_cmd[@]}"
    fi
}

# ---------- Defaults ----------------------------------------------------------
PREFIX="anfcrr"
SUBSCRIPTION=""
SRC_RG=""
DST_RG=""
POOL_SIZE_TIB=1
POOL_THROUGHPUT_MIBPS=128
VOL_SIZE_GIB=1024
VOL_THROUGHPUT_MIBPS=128
ADMIN_USER="azureuser"
ADMIN_PASSWORD=""
DRY_RUN=false

# Fixed topology
SRC_REGION="southeastasia"
DST_REGION="malaysiawest"

SRC_VNET_PREFIX="10.1.0.0/16"
SRC_ANF_SUBNET="10.1.1.0/24"
SRC_WORKLOAD_SUBNET="10.1.2.0/24"

DST_VNET_PREFIX="10.2.0.0/16"
DST_ANF_SUBNET="10.2.1.0/24"

ANF_DELEGATION="Microsoft.Netapp/volumes"
POOL_SERVICE_LEVEL="Flexible"   # Flexible + manual QoS → per-volume throughput assignment
POOL_QOS_TYPE="Manual"
VOL_PROTOCOL="NFSv4.1"
VM_SIZE="Standard_D2s_v3"
VM_IMAGE="Canonical:0001-com-ubuntu-server-jammy:22_04-lts-gen2:latest"

# ---------- Argument parsing --------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --prefix)               PREFIX="$2";               shift 2 ;;
        --subscription)         SUBSCRIPTION="$2";         shift 2 ;;
        --src-rg)               SRC_RG="$2";               shift 2 ;;
        --dst-rg)               DST_RG="$2";               shift 2 ;;
        --pool-size)            POOL_SIZE_TIB="$2";        shift 2 ;;
        --pool-throughput)      POOL_THROUGHPUT_MIBPS="$2"; shift 2 ;;
        --vol-size)             VOL_SIZE_GIB="$2";         shift 2 ;;
        --vol-throughput)       VOL_THROUGHPUT_MIBPS="$2"; shift 2 ;;
        --admin-user)           ADMIN_USER="$2";           shift 2 ;;
        --admin-password)       ADMIN_PASSWORD="$2";       shift 2 ;;
        --dry-run)              DRY_RUN=true;              shift ;;
        -h|--help)              sed -n '2,65p' "$0";       exit 0 ;;
        *) die "Unknown argument: $1  (use --help for usage)" ;;
    esac
done

# Derive names from prefix
SRC_RG="${SRC_RG:-${PREFIX}-src-rg}"
DST_RG="${DST_RG:-${PREFIX}-dst-rg}"

SRC_VNET="${PREFIX}-src-vnet"
DST_VNET="${PREFIX}-dst-vnet"

SRC_ANF_SUBNET_NAME="anf-subnet"
SRC_WORKLOAD_SUBNET_NAME="workload-subnet"
DST_ANF_SUBNET_NAME="anf-subnet"

SRC_ANF_ACCOUNT="${PREFIX}-src-anf"
DST_ANF_ACCOUNT="${PREFIX}-dst-anf"

SRC_POOL="${PREFIX}-src-pool"
DST_POOL="${PREFIX}-dst-pool"

SRC_VOLUME="${PREFIX}-src-vol"
DST_VOLUME="${PREFIX}-dst-vol"

SRC_NSG="${PREFIX}-src-nsg"
VM_NAME="${PREFIX}-src-vm"
VM_NIC="${PREFIX}-src-nic"
VM_PIP="${PREFIX}-src-pip"

# ---------- Pre-flight checks -------------------------------------------------
log "=== ANF CRR Replication-Timing Test Infrastructure Provisioner ==="
log "Source region        : ${SRC_REGION}"
log "Destination region   : ${DST_REGION}"
log "Source RG            : ${SRC_RG}"
log "Destination RG       : ${DST_RG}"
log "Pool service level   : ${POOL_SERVICE_LEVEL} (QoS: ${POOL_QOS_TYPE})"
log "Pool size            : ${POOL_SIZE_TIB} TiB"
log "Pool throughput cap  : ${POOL_THROUGHPUT_MIBPS} MiB/s"
log "Volume size          : ${VOL_SIZE_GIB} GiB"
log "Volume throughput    : ${VOL_THROUGHPUT_MIBPS} MiB/s"
log "Dry-run              : ${DRY_RUN}"
echo ""

command -v az &>/dev/null || die "Azure CLI not found.  Install from https://aka.ms/install-azure-cli"

AZ_VER=$(az version --query '"azure-cli"' -o tsv 2>/dev/null || echo "0.0.0")
log "Azure CLI version: ${AZ_VER}"

# Prompt for VM admin password if not supplied via --admin-password
# (Never echo the password; never pass it as a CLI history-visible argument)
if [[ -z "${ADMIN_PASSWORD}" && "${DRY_RUN}" == "false" ]]; then
    while true; do
        read -r -s -p "Enter VM admin password (12+ chars, upper+lower+digit+special): " ADMIN_PASSWORD
        echo ""
        read -r -s -p "Confirm VM admin password: " ADMIN_PASSWORD_CONFIRM
        echo ""
        if [[ "${ADMIN_PASSWORD}" != "${ADMIN_PASSWORD_CONFIRM}" ]]; then
            warn "Passwords do not match — try again."
        elif [[ ${#ADMIN_PASSWORD} -lt 12 ]]; then
            warn "Password is too short (minimum 12 characters) — try again."
        else
            break
        fi
    done
elif [[ -z "${ADMIN_PASSWORD}" && "${DRY_RUN}" == "true" ]]; then
    ADMIN_PASSWORD="<DRY-RUN-PASSWORD>"
fi

# Set subscription if provided
if [[ -n "${SUBSCRIPTION}" ]]; then
    log "Setting active subscription to: ${SUBSCRIPTION}"
    run az account set --subscription "${SUBSCRIPTION}"
fi

CURRENT_SUB=$(az account show --query id -o tsv 2>/dev/null || echo "(unknown)")
log "Active subscription: ${CURRENT_SUB}"
echo ""

# =============================================================================
# PHASE 1 – Resource groups
# =============================================================================
log "--- Phase 1: Resource groups ---"

# az group create is naturally idempotent (updates tags if already exists),
# so no existence check is required here.
log "Ensuring source resource group: ${SRC_RG} (${SRC_REGION})"
run az group create \
    --name     "${SRC_RG}" \
    --location "${SRC_REGION}" \
    --output   none

log "Ensuring destination resource group: ${DST_RG} (${DST_REGION})"
run az group create \
    --name     "${DST_RG}" \
    --location "${DST_REGION}" \
    --output   none

# =============================================================================
# PHASE 2 – Virtual networks and subnets
# =============================================================================
log "--- Phase 2: Virtual networks and subnets ---"

# ---- Source VNet ----
create_if_missing "source VNet ${SRC_VNET}" \
    az network vnet show --resource-group "${SRC_RG}" --name "${SRC_VNET}" \
    --- \
    az network vnet create \
        --resource-group "${SRC_RG}" \
        --name           "${SRC_VNET}" \
        --location       "${SRC_REGION}" \
        --address-prefix "${SRC_VNET_PREFIX}" \
        --output         none

create_if_missing "source ANF-delegated subnet ${SRC_ANF_SUBNET_NAME}" \
    az network vnet subnet show --resource-group "${SRC_RG}" --vnet-name "${SRC_VNET}" --name "${SRC_ANF_SUBNET_NAME}" \
    --- \
    az network vnet subnet create \
        --resource-group   "${SRC_RG}" \
        --vnet-name        "${SRC_VNET}" \
        --name             "${SRC_ANF_SUBNET_NAME}" \
        --address-prefixes "${SRC_ANF_SUBNET}" \
        --delegations      "${ANF_DELEGATION}" \
        --output           none

create_if_missing "source workload subnet ${SRC_WORKLOAD_SUBNET_NAME}" \
    az network vnet subnet show --resource-group "${SRC_RG}" --vnet-name "${SRC_VNET}" --name "${SRC_WORKLOAD_SUBNET_NAME}" \
    --- \
    az network vnet subnet create \
        --resource-group   "${SRC_RG}" \
        --vnet-name        "${SRC_VNET}" \
        --name             "${SRC_WORKLOAD_SUBNET_NAME}" \
        --address-prefixes "${SRC_WORKLOAD_SUBNET}" \
        --output           none

# ---- Destination VNet ----
create_if_missing "destination VNet ${DST_VNET}" \
    az network vnet show --resource-group "${DST_RG}" --name "${DST_VNET}" \
    --- \
    az network vnet create \
        --resource-group "${DST_RG}" \
        --name           "${DST_VNET}" \
        --location       "${DST_REGION}" \
        --address-prefix "${DST_VNET_PREFIX}" \
        --output         none

create_if_missing "destination ANF-delegated subnet ${DST_ANF_SUBNET_NAME}" \
    az network vnet subnet show --resource-group "${DST_RG}" --vnet-name "${DST_VNET}" --name "${DST_ANF_SUBNET_NAME}" \
    --- \
    az network vnet subnet create \
        --resource-group   "${DST_RG}" \
        --vnet-name        "${DST_VNET}" \
        --name             "${DST_ANF_SUBNET_NAME}" \
        --address-prefixes "${DST_ANF_SUBNET}" \
        --delegations      "${ANF_DELEGATION}" \
        --output           none

# =============================================================================
# PHASE 3 – NSG for source workload subnet (SSH + RDP disabled; SSH only)
# =============================================================================
log "--- Phase 3: Network security group ---"

create_if_missing "NSG ${SRC_NSG}" \
    az network nsg show --resource-group "${SRC_RG}" --name "${SRC_NSG}" \
    --- \
    az network nsg create \
        --resource-group "${SRC_RG}" \
        --name           "${SRC_NSG}" \
        --location       "${SRC_REGION}" \
        --output         none

create_if_missing "NSG rule Allow-SSH" \
    az network nsg rule show --resource-group "${SRC_RG}" --nsg-name "${SRC_NSG}" --name "Allow-SSH" \
    --- \
    az network nsg rule create \
        --resource-group          "${SRC_RG}" \
        --nsg-name                "${SRC_NSG}" \
        --name                    "Allow-SSH" \
        --priority                1000 \
        --protocol                Tcp \
        --direction               Inbound \
        --source-address-prefixes "*" \
        --destination-port-ranges 22 \
        --access                  Allow \
        --output                  none

# Associate NSG with workload subnet (idempotent update)
log "Associating NSG ${SRC_NSG} with workload subnet (idempotent)"
run az network vnet subnet update \
    --resource-group         "${SRC_RG}" \
    --vnet-name              "${SRC_VNET}" \
    --name                   "${SRC_WORKLOAD_SUBNET_NAME}" \
    --network-security-group "${SRC_NSG}" \
    --output                 none

# =============================================================================
# PHASE 4 – ANF accounts and capacity pools
# =============================================================================
log "--- Phase 4: ANF accounts and capacity pools ---"

create_if_missing "source ANF account ${SRC_ANF_ACCOUNT}" \
    az netappfiles account show --resource-group "${SRC_RG}" --account-name "${SRC_ANF_ACCOUNT}" \
    --- \
    az netappfiles account create \
        --resource-group "${SRC_RG}" \
        --account-name   "${SRC_ANF_ACCOUNT}" \
        --location       "${SRC_REGION}" \
        --output         none

create_if_missing "source capacity pool ${SRC_POOL} (${POOL_SIZE_TIB} TiB, ${POOL_SERVICE_LEVEL}, ${POOL_QOS_TYPE} QoS)" \
    az netappfiles pool show --resource-group "${SRC_RG}" --account-name "${SRC_ANF_ACCOUNT}" --pool-name "${SRC_POOL}" \
    --- \
    az netappfiles pool create \
        --resource-group             "${SRC_RG}" \
        --account-name               "${SRC_ANF_ACCOUNT}" \
        --pool-name                  "${SRC_POOL}" \
        --location                   "${SRC_REGION}" \
        --size                       "${POOL_SIZE_TIB}" \
        --service-level              "${POOL_SERVICE_LEVEL}" \
        --qos-type                   "${POOL_QOS_TYPE}" \
        --custom-throughput-mibps    "${POOL_THROUGHPUT_MIBPS}" \
        --output                     none

create_if_missing "destination ANF account ${DST_ANF_ACCOUNT}" \
    az netappfiles account show --resource-group "${DST_RG}" --account-name "${DST_ANF_ACCOUNT}" \
    --- \
    az netappfiles account create \
        --resource-group "${DST_RG}" \
        --account-name   "${DST_ANF_ACCOUNT}" \
        --location       "${DST_REGION}" \
        --output         none

create_if_missing "destination capacity pool ${DST_POOL} (${POOL_SIZE_TIB} TiB, ${POOL_SERVICE_LEVEL}, ${POOL_QOS_TYPE} QoS)" \
    az netappfiles pool show --resource-group "${DST_RG}" --account-name "${DST_ANF_ACCOUNT}" --pool-name "${DST_POOL}" \
    --- \
    az netappfiles pool create \
        --resource-group             "${DST_RG}" \
        --account-name               "${DST_ANF_ACCOUNT}" \
        --pool-name                  "${DST_POOL}" \
        --location                   "${DST_REGION}" \
        --size                       "${POOL_SIZE_TIB}" \
        --service-level              "${POOL_SERVICE_LEVEL}" \
        --qos-type                   "${POOL_QOS_TYPE}" \
        --custom-throughput-mibps    "${POOL_THROUGHPUT_MIBPS}" \
        --output                     none

# =============================================================================
# PHASE 5 – Source volume
# =============================================================================
log "--- Phase 5: ANF volumes ---"

create_if_missing "source volume ${SRC_VOLUME} (${VOL_SIZE_GIB} GiB, ${VOL_THROUGHPUT_MIBPS} MiB/s)" \
    az netappfiles volume show --resource-group "${SRC_RG}" --account-name "${SRC_ANF_ACCOUNT}" --pool-name "${SRC_POOL}" --volume-name "${SRC_VOLUME}" \
    --- \
    az netappfiles volume create \
        --resource-group  "${SRC_RG}" \
        --account-name    "${SRC_ANF_ACCOUNT}" \
        --pool-name       "${SRC_POOL}" \
        --volume-name     "${SRC_VOLUME}" \
        --location        "${SRC_REGION}" \
        --vnet            "${SRC_VNET}" \
        --subnet          "${SRC_ANF_SUBNET_NAME}" \
        --file-path       "${SRC_VOLUME}" \
        --usage-threshold "${VOL_SIZE_GIB}" \
        --service-level   "${POOL_SERVICE_LEVEL}" \
        --network-features Standard \
        --protocol-types  "${VOL_PROTOCOL}" \
        --allowed-clients "0.0.0.0/0" \
        --throughput-mibps "${VOL_THROUGHPUT_MIBPS}" \
        --output          none

# =============================================================================
# PHASE 6 – Source VM (for NFS mount and workload generation)
# =============================================================================
log "--- Phase 6: Source VM ---"

create_if_missing "public IP ${VM_PIP}" \
    az network public-ip show --resource-group "${SRC_RG}" --name "${VM_PIP}" \
    --- \
    az network public-ip create \
        --resource-group    "${SRC_RG}" \
        --name              "${VM_PIP}" \
        --location          "${SRC_REGION}" \
        --sku               Standard \
        --allocation-method Static \
        --output            none

create_if_missing "NIC ${VM_NIC}" \
    az network nic show --resource-group "${SRC_RG}" --name "${VM_NIC}" \
    --- \
    az network nic create \
        --resource-group         "${SRC_RG}" \
        --name                   "${VM_NIC}" \
        --location               "${SRC_REGION}" \
        --vnet-name              "${SRC_VNET}" \
        --subnet                 "${SRC_WORKLOAD_SUBNET_NAME}" \
        --public-ip-address      "${VM_PIP}" \
        --network-security-group "${SRC_NSG}" \
        --output                 none

if exists az vm show --resource-group "${SRC_RG}" --name "${VM_NAME}"; then
    skip "VM ${VM_NAME} already exists — skipping."
else
    log "Creating VM ${VM_NAME} (${VM_SIZE}, Ubuntu 22.04, password auth)…"
    run az vm create \
        --resource-group     "${SRC_RG}" \
        --name               "${VM_NAME}" \
        --location           "${SRC_REGION}" \
        --size               "${VM_SIZE}" \
        --image              "${VM_IMAGE}" \
        --admin-username     "${ADMIN_USER}" \
        --admin-password     "${ADMIN_PASSWORD}" \
        --authentication-type password \
        --nics               "${VM_NIC}" \
        --no-wait \
        --output             none

    log "VM creation started (--no-wait).  Waiting for provisioning…"
    run az vm wait \
        --resource-group "${SRC_RG}" \
        --name           "${VM_NAME}" \
        --created \
        --output         none
fi

# =============================================================================
# PHASE 7 – Output summary
# =============================================================================
echo ""
log "=========================================================="
log "  Infrastructure provisioning complete"
log "=========================================================="
echo ""

if [[ "${DRY_RUN}" == "false" ]]; then
    VM_IP=$(az network public-ip show \
        --resource-group "${SRC_RG}" \
        --name           "${VM_PIP}" \
        --query          ipAddress -o tsv 2>/dev/null || echo "(pending)")

    SRC_VOL_IP=$(az netappfiles volume show \
        --resource-group "${SRC_RG}" \
        --account-name   "${SRC_ANF_ACCOUNT}" \
        --pool-name      "${SRC_POOL}" \
        --volume-name    "${SRC_VOLUME}" \
        --query          "mountTargets[0].ipAddress" -o tsv 2>/dev/null || echo "(pending)")
else
    VM_IP="<vm-public-ip>"
    SRC_VOL_IP="<anf-mount-ip>"
fi

cat <<EOF

  Source region  : ${SRC_REGION}
  Source RG      : ${SRC_RG}
  Source VNet    : ${SRC_VNET}  (${SRC_VNET_PREFIX})
    anf-subnet   : ${SRC_ANF_SUBNET}  [delegated: Microsoft.Netapp/volumes]
    workload     : ${SRC_WORKLOAD_SUBNET}
  Source ANF     : pool=${SRC_POOL}  vol=${SRC_VOLUME}  (${POOL_SERVICE_LEVEL}/${POOL_QOS_TYPE}, ${VOL_THROUGHPUT_MIBPS} MiB/s)
    mount IP     : ${SRC_VOL_IP}
  Source VM      : ${VM_NAME}  (${VM_SIZE})
    Public IP    : ${VM_IP}
    Login        : ssh ${ADMIN_USER}@${VM_IP}   (password auth)

  Destination region  : ${DST_REGION}
  Destination RG      : ${DST_RG}
  Destination VNet    : ${DST_VNET}  (${DST_VNET_PREFIX})
    anf-subnet        : ${DST_ANF_SUBNET}  [delegated: Microsoft.Netapp/volumes]
  Destination ANF     : pool=${DST_POOL}  (ready — CRR volume not yet created)
  CRR setup           : run bash 06_setup_replication.sh --prefix ${PREFIX}

  ── Re-run safety ────────────────────────────────────────────
  Each phase checks resource existence before creating.
  Re-run this script after any failure to resume safely.
  Use --dry-run first to verify what will actually execute.

  ── Next steps ───────────────────────────────────────────────
  1. SSH to source VM:
       ssh ${ADMIN_USER}@${VM_IP}

  2. Mount source ANF volume and scaffold test data:
       sudo bash 01_setup.sh --nfs-server ${SRC_VOL_IP} --nfs-export /${SRC_VOLUME}

  3. Generate data on source:
       bash 02_generate_data.sh --mount-point /mnt/anf

  4. Set up CRR replication pair (AFTER data generation completes):
       bash 06_setup_replication.sh --prefix ${PREFIX}

  5. Measure replication timing (run concurrently on source and destination):
       bash 05_replication_timing.sh source      --mount-point /mnt/anf-source --batch-id run001
       bash 05_replication_timing.sh destination --mount-point /mnt/anf-dest   --batch-id run001

EOF
