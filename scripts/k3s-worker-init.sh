#!/bin/bash
# K3s Worker Node Initialization Script
# This script installs and configures K3s as an agent (worker node)
set -euo pipefail

# Variables (replaced by K3sScriptService)
INSTANCE_ID="${INSTANCE_ID}"
SERVER_ID="${SERVER_ID:-}"
INSTANCE_NAME="${INSTANCE_NAME}"
CLOUD_PROVIDER="${CLOUD_PROVIDER}"
CLUSTER_ID="${CLUSTER_ID}"
CLUSTER_NAME="${CLUSTER_NAME}"
K3S_TOKEN="${K3S_TOKEN}"
K3S_URL="${K3S_URL}"
K3S_VERSION="${K3S_VERSION:?K3S_VERSION must be passed by the Flui installer}"
MASTER_IP="${MASTER_IP}"

# Multi-cluster observability configuration
OBSERVABILITY_CLUSTER_IP="${OBSERVABILITY_CLUSTER_IP:-}"

LOG_FILE="/var/log/k3s-worker-init.log"

# For every download of the install, the modules' included: a dropped or stalled
# transfer is tried again within seconds, and no download goes on for ever.
export FLUI_FETCH_OPTS="--connect-timeout 10 --speed-limit 1000 --speed-time 20 --max-time 900 --retry 6 --retry-delay 3 --retry-max-time 240 --retry-all-errors"

log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

warn() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] WARNING: $1" | tee -a "$LOG_FILE"
}

error() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] ERROR: $1" | tee -a "$LOG_FILE"
    exit 1
}

# Test connectivity to control cluster (for workload clusters)
test_control_cluster_connectivity() {
    local OBS_CLUSTER_IP="$1"

    if [ -z "$OBS_CLUSTER_IP" ]; then
        return 0  # No control cluster configured, skip test
    fi

    log "Testing connectivity to control cluster at $OBS_CLUSTER_IP..."

    # Test 1: Ping (may fail if ICMP blocked)
    if ping -c 2 -W 3 "$OBS_CLUSTER_IP" &>/dev/null; then
        log "  ✓ Control cluster host is reachable (ping)"
    else
        warn "  ⚠ Control cluster not responding to ping (may be blocked)"
    fi

    # Test 2: TCP connection to Loki NodePort via VNet (30100 not in public firewall)
    log "  Testing Loki port 30100 (VNet private)..."
    if timeout 5 bash -c "cat < /dev/null > /dev/tcp/$OBS_CLUSTER_IP/30100" 2>/dev/null; then
        log "  ✓ Loki port 30100 reachable via VNet"
    else
        warn "  ✗ Loki port 30100 NOT reachable - check VNet connectivity"
    fi

    # Measure network latency
    local START_TIME=$(date +%s%N 2>/dev/null || echo "0")
    if timeout 3 bash -c "cat < /dev/null > /dev/tcp/$OBS_CLUSTER_IP/30100" 2>/dev/null; then
        local END_TIME=$(date +%s%N 2>/dev/null || echo "$START_TIME")
        if [ "$START_TIME" != "0" ] && [ "$END_TIME" != "$START_TIME" ]; then
            local LATENCY_MS=$(( (END_TIME - START_TIME) / 1000000 ))
            log "  ℹ Network latency to control cluster: ${LATENCY_MS}ms"
        fi
    fi

    log "Connectivity test to control cluster completed"
}

log "=== K3s Worker Node Initialization ==="
log "Cluster: $CLUSTER_NAME (ID: $CLUSTER_ID)"
log "Instance: $INSTANCE_NAME (ID: $INSTANCE_ID)"
log "Provider: $CLOUD_PROVIDER"
log "Master: $MASTER_IP"
log "K3s Version: $K3S_VERSION"
if [ -n "$OBSERVABILITY_CLUSTER_IP" ]; then
    log "Control Cluster IP: $OBSERVABILITY_CLUSTER_IP (logs will be forwarded)"
fi

# ============================================================
# STEP 1: Run base Flui.cloud initialization
# This installs Podman, monitoring, logging, and SSH CA
# ============================================================
log "Running Flui.cloud base initialization..."

# Download flui-init.sh from GitHub
SCRIPTS_BASE_URL="${SCRIPTS_BASE_URL:-https://raw.githubusercontent.com/flui-cloud/bootstrap-scripts/master/scripts}"
log "Downloading flui-init.sh from $SCRIPTS_BASE_URL..."

if ! curl -fsSL $FLUI_FETCH_OPTS "$SCRIPTS_BASE_URL/flui-init.sh" -o /tmp/flui-init.sh; then
    error "Failed to download flui-init.sh from $SCRIPTS_BASE_URL"
fi

chmod +x /tmp/flui-init.sh

# Download monitoring modules from GitHub
log "Downloading monitoring modules..."
rm -rf /tmp/flui-modules
mkdir -p /tmp/flui-modules

# Construct modules URL by replacing the last 'scripts' with 'modules'
MODULES_BASE_URL="${SCRIPTS_BASE_URL%/scripts}/modules"
log "Downloading from $MODULES_BASE_URL..."

if ! curl -fsSL $FLUI_FETCH_OPTS "$MODULES_BASE_URL/node-exporter.sh" -o /tmp/flui-modules/node-exporter.sh; then
    warn "Failed to download node-exporter.sh - monitoring may be disabled"
fi

if ! curl -fsSL $FLUI_FETCH_OPTS "$MODULES_BASE_URL/vector.sh" -o /tmp/flui-modules/vector.sh; then
    warn "Failed to download vector.sh - monitoring may be disabled"
fi

if ! curl -fsSL $FLUI_FETCH_OPTS "$MODULES_BASE_URL/monitoring.sh" -o /tmp/flui-modules/monitoring.sh; then
    warn "Failed to download monitoring.sh - monitoring may be disabled"
fi

# Fetched even when no overlay is configured: the module decides for itself
# whether there is anything to do, and a node that silently lacks the file
# would look identical to one where the overlay was deliberately off.
if ! curl -fsSL $FLUI_FETCH_OPTS "$MODULES_BASE_URL/wireguard.sh" -o /tmp/flui-modules/wireguard.sh; then
    if [ "${FLUI_WG_MODE:-overlay}" = "mesh" ]; then
        # This node's private network is the tunnel. Without the module there
        # is no network to install onto.
        error "Failed to download wireguard.sh, which this node's private network depends on"
    fi
    warn "Failed to download wireguard.sh - this node will stay on the public path"
fi

chmod +x /tmp/flui-modules/*.sh 2>/dev/null || true

if ! curl -fsSL $FLUI_FETCH_OPTS "$MODULES_BASE_URL/os-updates.sh" -o /tmp/flui-modules/os-updates.sh; then
    warn "Failed to download os-updates.sh - security updates stay off until Flui turns them on"
fi

if ! curl -fsSL $FLUI_FETCH_OPTS "$MODULES_BASE_URL/verified-download.sh" -o /tmp/flui-modules/verified-download.sh; then
    error "Failed to download verified-download.sh, which checks what this node installs"
fi
# shellcheck source=../modules/verified-download.sh
source /tmp/flui-modules/verified-download.sh

if curl -fsSL $FLUI_FETCH_OPTS "$MODULES_BASE_URL/memory-protection.sh" -o /tmp/flui-modules/memory-protection.sh; then
    # shellcheck source=../modules/memory-protection.sh
    source /tmp/flui-modules/memory-protection.sh
else
    warn "Failed to download memory-protection.sh - K3s starts without memory kept for it, until Flui writes it"
fi

if [ "${FLUI_SERVER_ISOLATION:-}" = "on" ]; then
    if curl -fsSL $FLUI_FETCH_OPTS "$MODULES_BASE_URL/server-isolation.sh" -o /tmp/flui-modules/server-isolation.sh; then
        # shellcheck source=../modules/server-isolation.sh
        source /tmp/flui-modules/server-isolation.sh
    else
        warn "Failed to download server-isolation.sh - the pods of this server reach each other over IPv6 until Flui writes the rule"
    fi
fi

# Download diagnostic scripts and install to /usr/local/bin/
log "Downloading diagnostic scripts..."
if curl -fsSL $FLUI_FETCH_OPTS "$SCRIPTS_BASE_URL/diagnose-monitoring.sh" -o /usr/local/bin/diagnose-monitoring.sh; then
    chmod +x /usr/local/bin/diagnose-monitoring.sh
    log "✓ Installed diagnose-monitoring.sh to /usr/local/bin/"
else
    warn "Failed to download diagnose-monitoring.sh - diagnostic tools may be limited"
fi

if curl -fsSL $FLUI_FETCH_OPTS "$SCRIPTS_BASE_URL/check-control-cluster.sh" -o /usr/local/bin/check-control-cluster.sh; then
    chmod +x /usr/local/bin/check-control-cluster.sh
    log "✓ Installed check-control-cluster.sh to /usr/local/bin/"
else
    warn "Failed to download check-control-cluster.sh - diagnostic tools may be limited"
fi

# Test connectivity to control cluster BEFORE configuring monitoring
if [ -n "$OBSERVABILITY_CLUSTER_IP" ]; then
    test_control_cluster_connectivity "$OBSERVABILITY_CLUSTER_IP"
fi

# Export monitoring endpoints for log forwarding
# For workload clusters, send logs to remote control cluster
if [ -n "$OBSERVABILITY_CLUSTER_IP" ]; then
    export LOKI_ENDPOINT="${OBSERVABILITY_CLUSTER_IP}:30100"
    log "Loki endpoint (VNet): ${LOKI_ENDPOINT}"
else
    export LOKI_ENDPOINT="localhost:3100"
    warn "No control cluster configured - logs will be sent to localhost (no Loki available)"
fi

export PROMETHEUS_ENDPOINT="localhost:9090"
# Validate SERVER_ID
if [[ -z "$SERVER_ID" ]]; then
    error "SERVER_ID not provided - this should be the database node ID from infrastructure_cluster_nodes table"
fi
log "Using database node ID as SERVER_ID: $SERVER_ID"
export SERVER_TYPE="k3s-worker"
export SERVER_ID

# Export CA public key for SSH certificate authentication (if provided)
if [[ -n "${FLUI_CA_PUBLIC_KEY:-}" ]]; then
    log "Exporting SSH CA public key for flui-init.sh..."
    export FLUI_CA_PUBLIC_KEY
else
    warn "FLUI_CA_PUBLIC_KEY not set - SSH certificate authentication will be skipped"
fi

if ! /tmp/flui-init.sh; then
    error "Flui.cloud base initialization failed"
fi
rm -f /tmp/flui-init.sh

log "Flui.cloud base initialization completed successfully"

# Verify Vector is configured correctly for remote Loki (if control cluster is configured)
if [ -n "$OBSERVABILITY_CLUSTER_IP" ]; then
    log "Verifying Vector configuration for remote Loki..."
    if [ -f /etc/vector/vector.toml ]; then
        if grep -q "$OBSERVABILITY_CLUSTER_IP" /etc/vector/vector.toml; then
            log "✅ Vector configured to send logs to control cluster at $OBSERVABILITY_CLUSTER_IP"
        else
            warn "Vector configuration may not have been updated with control cluster IP"
        fi
    else
        warn "Vector configuration file not found at /etc/vector/vector.toml"
    fi
fi


# ============================================================
# Node-local storage for the flui-local StorageClass
# ============================================================
# A filesystem of its own rather than a folder on the root disk, for two
# reasons measured on a live cluster. local-path does not enforce a volume's
# declared size — a claim of 1Mi accepted 50MiB without complaint — and these
# volumes sit on `/`, so an application that keeps writing takes down k3s,
# etcd and the logs with it rather than only itself.
#
# XFS with project quotas: mkfs.xfs, xfs_quota and xfs_growfs are already on
# the image while the ext4 quota tools are not, a project id can be pinned to
# a directory tree (which is how a tenancy gets a ceiling), and xfs_growfs
# means the filesystem follows the Volume when that Volume grows.
#
# Three shapes, most preferred first:
#   FLUI_LOCAL_STORAGE_DEVICE  a block device of its own (a provider Volume)
#   FLUI_LOCAL_STORAGE_SIZE_GB a file on the root disk, loop-mounted — nothing
#                              extra to buy, and still a real ceiling
#   neither                    the previous behaviour: a plain directory, no quota
prepare_flui_local_storage() {
    # Overridable only so this function can be exercised against a scratch
    # directory on a real machine; nothing in the product sets them.
    FLUI_LOCAL_PATH="${FLUI_LOCAL_PATH:-/var/lib/flui/local}"
    FLUI_LOCAL_IMG="${FLUI_LOCAL_IMG:-/var/lib/flui/local.img}"
    FLUI_LOCAL_LABEL="flui-local"

    mkdir -p "$FLUI_LOCAL_PATH"

    if mountpoint -q "$FLUI_LOCAL_PATH" 2>/dev/null; then
        log "flui-local: $FLUI_LOCAL_PATH is already its own filesystem — leaving it alone"
        return 0
    fi

    local device="${FLUI_LOCAL_STORAGE_DEVICE:-}"
    local size_gb="${FLUI_LOCAL_STORAGE_SIZE_GB:-0}"

    if [ -z "$device" ] && echo "$size_gb" | grep -Eq '^[0-9]+$' && [ "$size_gb" -gt 0 ]; then
        if [ ! -f "$FLUI_LOCAL_IMG" ]; then
            log "flui-local: creating a ${size_gb}G backing file at $FLUI_LOCAL_IMG"
            if ! truncate -s "${size_gb}G" "$FLUI_LOCAL_IMG"; then
                warn "flui-local: could not create $FLUI_LOCAL_IMG — continuing without a quota"
                return 0
            fi
        fi
        device="$FLUI_LOCAL_IMG"
    fi

    if [ -z "$device" ]; then
        log "flui-local: no dedicated storage configured — $FLUI_LOCAL_PATH stays on the root disk, without a quota"
        return 0
    fi

    # Mounting over a directory that already holds volumes would hide somebody's
    # data rather than move it, and the pods using it would silently start from
    # an empty disk. Refusing is the only safe answer; migrating is a separate,
    # deliberate operation.
    if [ -n "$(ls -A "$FLUI_LOCAL_PATH" 2>/dev/null)" ]; then
        warn "flui-local: $FLUI_LOCAL_PATH already holds data — refusing to mount over it. Move the volumes first."
        return 0
    fi

    if ! command -v mkfs.xfs >/dev/null 2>&1; then
        log "flui-local: installing xfsprogs"
        apt-get install -y -qq xfsprogs >>"$LOG_FILE" 2>&1 || {
            warn "flui-local: xfsprogs unavailable — continuing without a quota"
            return 0
        }
    fi

    local fstype
    fstype="$(blkid -o value -s TYPE "$device" 2>/dev/null || true)"
    if [ -z "$fstype" ]; then
        log "flui-local: formatting $device as XFS"
        if ! mkfs.xfs -q -L "$FLUI_LOCAL_LABEL" "$device" >>"$LOG_FILE" 2>&1; then
            warn "flui-local: mkfs.xfs failed on $device — continuing without a quota"
            return 0
        fi
    elif [ "$fstype" != "xfs" ]; then
        warn "flui-local: $device already holds a $fstype filesystem — leaving it untouched, no quota"
        return 0
    fi

    if ! mount -o prjquota "$device" "$FLUI_LOCAL_PATH" >>"$LOG_FILE" 2>&1; then
        warn "flui-local: could not mount $device at $FLUI_LOCAL_PATH — continuing without a quota"
        return 0
    fi

    # Survive a reboot. The loop-backed shape needs the `loop` option; a real
    # device is written by UUID so a changing device name cannot strand it.
    local entry
    if [ "$device" = "$FLUI_LOCAL_IMG" ]; then
        entry="$FLUI_LOCAL_IMG $FLUI_LOCAL_PATH xfs loop,prjquota,nofail 0 0"
    else
        local uuid
        uuid="$(blkid -o value -s UUID "$device" 2>/dev/null || true)"
        if [ -n "$uuid" ]; then
            entry="UUID=$uuid $FLUI_LOCAL_PATH xfs prjquota,nofail 0 0"
        else
            entry="$device $FLUI_LOCAL_PATH xfs prjquota,nofail 0 0"
        fi
    fi
    sed -i "\| $FLUI_LOCAL_PATH |d" /etc/fstab
    echo "$entry" >> /etc/fstab

    log "✅ flui-local: $FLUI_LOCAL_PATH is now XFS with project quotas ($device)"
}

# A loop device without direct I/O sends every write through the host's page
# cache a second time, and sequential writes stall for over a second while it
# drains. The fstab `loop` option cannot ask for direct I/O, so a unit turns it
# on at every boot; on a mounted loop it takes effect at once.
enable_flui_local_direct_io() {
    local path="${FLUI_LOCAL_PATH:-/var/lib/flui/local}"
    local helper=/usr/local/sbin/flui-local-direct-io
    cat > "$helper" <<EOF
#!/bin/sh
dev=\$(findmnt -n -o SOURCE "$path" 2>/dev/null)
case "\$dev" in /dev/loop*) exec losetup --direct-io=on "\$dev" ;; esac
EOF
    chmod 755 "$helper"
    cat > /etc/systemd/system/flui-local-direct-io.service <<EOF
[Unit]
Description=Direct I/O for the flui-local loop device
RequiresMountsFor=$path

[Service]
Type=oneshot
ExecStart=$helper
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload >>"$LOG_FILE" 2>&1 || true
    systemctl enable flui-local-direct-io.service >>"$LOG_FILE" 2>&1 || true
    if "$helper" >>"$LOG_FILE" 2>&1; then
        log "flui-local: direct I/O $(losetup -l -n -O NAME,DIO "$(findmnt -n -o SOURCE "$path" 2>/dev/null)" 2>/dev/null || echo 'not needed, no loop device')"
    else
        warn "flui-local: could not turn on direct I/O; writes keep going through the page cache"
    fi
}

prepare_flui_local_storage
enable_flui_local_direct_io

# ============================================================
# STEP 2.4: Wait for the join details (servers bought with the cluster)
# ============================================================
# A server bought together with its cluster boots before the first server
# exists, and etcd takes one new member at a time. It prepares everything
# that does not need the cluster, then waits for Flui to write where to join.

if [ "${FLUI_K3S_JOIN:-now}" = "later" ]; then
    JOIN_FILE="/var/lib/flui/k3s-join.env"
    JOIN_WAIT_SECONDS="${FLUI_K3S_JOIN_WAIT_SECONDS:-3600}"
    mkdir -p /var/lib/flui
    touch /var/lib/flui/k3s-join.waiting
    log "Prepared; waiting up to ${JOIN_WAIT_SECONDS}s for Flui to say where to join..."
    ELAPSED=0
    until [ -s "$JOIN_FILE" ]; do
        if [ "$ELAPSED" -ge "$JOIN_WAIT_SECONDS" ]; then
            error "Flui did not hand over the join details within ${JOIN_WAIT_SECONDS} seconds"
        fi
        sleep 5
        ELAPSED=$((ELAPSED + 5))
    done
    # shellcheck disable=SC1090
    . "$JOIN_FILE"
    rm -f "$JOIN_FILE" /var/lib/flui/k3s-join.waiting
    for required in K3S_URL K3S_TOKEN MASTER_IP; do
        [ -n "${!required:-}" ] || error "The join details lack $required"
    done
    log "Joining $K3S_URL after ${ELAPSED}s of waiting"
fi

# ============================================================
# STEP 2.5: Configure Flui shared storage (NFS client + fscache)
# ============================================================
# When FLUI_SHARED_STORAGE_ENABLED=true, install nfs-common + cachefilesd,
# create the local cache, and mount the master's NFS export at the conventional
# path. local-path-provisioner on the master is already pointing at this path,
# so PVCs created by apps land on the shared NFS share visible from this worker.
# See APPLICATION_SCALING_AND_RESOURCE_MANAGEMENT.md §14.

if [ "${FLUI_SHARED_STORAGE_ENABLED:-false}" = "true" ]; then
    log "=========================================="
    log "Flui shared storage: configuring worker"
    log "=========================================="

    SHARED_STORAGE_PATH="/var/lib/flui/storage"
    FSCACHE_PATH="/var/cache/fscache"
    NFS_MASTER_IP="${FLUI_SHARED_STORAGE_MASTER_IP:-${MASTER_IP}}"
    NFS_OPTS="vers=4.2,bg,fsc,async,hard,_netdev"

    if [ -z "$NFS_MASTER_IP" ]; then
        log "❌ FLUI_SHARED_STORAGE_MASTER_IP and MASTER_IP both empty — cannot mount NFS"
        error "Missing master IP for NFS mount"
    fi

    log "Installing nfs-common + cachefilesd..."
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=180 install -yq \
        nfs-common cachefilesd 2>&1 | tail -5 | tee -a "$LOG_FILE" \
        || error "Failed to install nfs-common / cachefilesd"

    # Configure cachefilesd
    mkdir -p "$FSCACHE_PATH"
    sed -i 's|^#\?RUN=.*|RUN=yes|' /etc/default/cachefilesd 2>/dev/null || true
    if ! grep -q "^dir $FSCACHE_PATH" /etc/cachefilesd.conf 2>/dev/null; then
        sed -i 's|^dir .*|dir '"$FSCACHE_PATH"'|' /etc/cachefilesd.conf 2>/dev/null \
            || echo "dir $FSCACHE_PATH" >> /etc/cachefilesd.conf
    fi
    systemctl enable --now cachefilesd 2>&1 | tee -a "$LOG_FILE" \
        || log "⚠️  cachefilesd failed to start (non-fatal — NFS will still work without cache)"

    mkdir -p "$SHARED_STORAGE_PATH"

    # Add fstab entry (idempotent)
    sed -i "\|${SHARED_STORAGE_PATH}|d" /etc/fstab
    echo "${NFS_MASTER_IP}:${SHARED_STORAGE_PATH} ${SHARED_STORAGE_PATH} nfs4 ${NFS_OPTS} 0 0" >> /etc/fstab
    log "Added fstab entry: ${NFS_MASTER_IP}:${SHARED_STORAGE_PATH}"

    # Wait for master NFS to be reachable then mount
    log "Waiting for master NFS at ${NFS_MASTER_IP}:2049 to be reachable..."
    MAX_NFS_WAIT=180
    NFS_ELAPSED=0
    until timeout 3 bash -c ">/dev/tcp/${NFS_MASTER_IP}/2049" 2>/dev/null; do
        if [ $NFS_ELAPSED -ge $MAX_NFS_WAIT ]; then
            log "⚠️  Master NFS not reachable after ${MAX_NFS_WAIT}s — continuing anyway, mount will be retried by fstab on boot"
            break
        fi
        sleep 5
        NFS_ELAPSED=$((NFS_ELAPSED + 5))
    done

    if mount "$SHARED_STORAGE_PATH" 2>&1 | tee -a "$LOG_FILE"; then
        log "✅ NFS mount succeeded at $SHARED_STORAGE_PATH"
        df -h "$SHARED_STORAGE_PATH" | tee -a "$LOG_FILE" || true
    else
        log "⚠️  NFS mount failed — will retry on boot via fstab. K3s agent will start anyway"
        log "   Manual debug: mount -t nfs4 -o $NFS_OPTS ${NFS_MASTER_IP}:${SHARED_STORAGE_PATH} ${SHARED_STORAGE_PATH}"
    fi
else
    log "Flui shared storage: disabled (FLUI_SHARED_STORAGE_ENABLED=false)"
fi

# ============================================================
# STEP 3: Install K3s Worker
# ============================================================

# Get primary IP address
PRIMARY_IP=$(hostname -I | awk '{print $1}')
log "Primary IP address: $PRIMARY_IP"

# Wait for master to be reachable
log "Waiting for master at $MASTER_IP:6443 to be reachable..."
MAX_WAIT=300
ELAPSED=0
until curl -k -s "https://$MASTER_IP:6443" > /dev/null 2>&1; do
  if [ $ELAPSED -ge $MAX_WAIT ]; then
    error "Master at $MASTER_IP:6443 did not become reachable within ${MAX_WAIT} seconds"
  fi
  log "Master not yet reachable, waiting... (${ELAPSED}s elapsed)"
  sleep 10
  ELAPSED=$((ELAPSED + 10))
done

log "Master is reachable at $MASTER_IP:6443"

if [ -z "${PRIVATE_IP:-}" ]; then
  # Never the management overlay, never an interface K3s itself will create,
  # and never a container bridge. The overlay reaches the control cluster and
  # nothing else, so binding K3s to it would give this node a --node-ip its
  # siblings cannot route to: a cluster that forms and then cannot schedule
  # across nodes. A container bridge is worse than useless — every host that
  # runs containers has one on the same default range, so two unrelated hosts
  # would both report it and look like they shared a network. A Flui-built
  # private network is not detected here either — it arrives as PRIVATE_IP
  # from the API, which is explicit and therefore safe.
  PRIVATE_IP=$(ip -4 -o addr show 2>/dev/null \
    | awk -v skip="${FLUI_WG_IFACE:-flui0}" \
        '$2 != skip && $2 !~ /^(lo|cni|flannel|cali|tunl|docker|podman|kube|veth|br-|virbr|vmbr|wg|tailscale|zt|tun|tap)/ {print $4}' \
    | cut -d/ -f1 \
    | grep -E '^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)' | head -1 || true)
fi

PRIVATE_IFACE=""
if [ -n "${PRIVATE_IP:-}" ]; then
  PRIVATE_IFACE=$(ip -4 -o addr show 2>/dev/null \
    | awk -v ip="$PRIVATE_IP" '$4 ~ "^"ip"/" {print $2; exit}' || true)
fi
log "VNet private IP: ${PRIVATE_IP:-(not detected)} on iface ${PRIVATE_IFACE:-(none)}"

# A server joins the cluster's control plane and etcd; an agent only runs work.
FLUI_K3S_ROLE="${FLUI_K3S_ROLE:-agent}"
case "$FLUI_K3S_ROLE" in agent|server) ;; *) error "Unknown FLUI_K3S_ROLE: $FLUI_K3S_ROLE" ;; esac

K3S_NODE_IP_FLAGS=""
if [ -n "${PRIVATE_IP:-}" ] && [ -n "${PRIVATE_IFACE:-}" ]; then
  K3S_NODE_IP_FLAGS="--node-ip=$PRIVATE_IP --flannel-iface=$PRIVATE_IFACE"
  if [ "$FLUI_K3S_ROLE" = server ]; then
    K3S_NODE_IP_FLAGS="$K3S_NODE_IP_FLAGS --advertise-address=$PRIVATE_IP"
  fi
  log "K3s $FLUI_K3S_ROLE will bind to private IP $PRIVATE_IP via $PRIVATE_IFACE"
fi

# The zone and region the provider declares for this node; nothing when it declares none.
K3S_NODE_LABEL_FLAGS=""
for pair in "topology.kubernetes.io/zone=${FLUI_NODE_ZONE:-}" "topology.kubernetes.io/region=${FLUI_NODE_REGION:-}"; do
  value="${pair#*=}"
  [ -n "$value" ] || continue
  if printf '%s' "$value" | grep -Eq '^[a-z0-9]([a-z0-9._-]{0,61}[a-z0-9])?$'; then
    K3S_NODE_LABEL_FLAGS="$K3S_NODE_LABEL_FLAGS --node-label=$pair"
  else
    warn "Ignoring a topology label that is not a valid label value: $value"
  fi
done
if [ -n "$K3S_NODE_LABEL_FLAGS" ]; then
  log "K3s node labels:$K3S_NODE_LABEL_FLAGS"
fi

# Pin DNS resolvers (host + kubelet) — same rationale as the master's
# STEP 2.7: hosting-provider recursors cache stale/negative answers for the
# full TTL, breaking ACME self-checks and fresh-record lookups on pods
# scheduled here. Opt out with PIN_HOST_DNS=false.
PIN_HOST_DNS="${PIN_HOST_DNS:-true}"
HOST_DNS_SERVERS="${HOST_DNS_SERVERS:-1.1.1.1 8.8.8.8}"
K3S_RESOLV_CONF_FLAG=""
if [ "$PIN_HOST_DNS" = "true" ]; then
    FIRST_DNS=$(echo "$HOST_DNS_SERVERS" | awk '{print $1}')
    if timeout 3 bash -c "</dev/tcp/$FIRST_DNS/53" 2>/dev/null; then
        mkdir -p /etc/rancher
        : > /etc/rancher/flui-resolv.conf
        for ns in $HOST_DNS_SERVERS; do
            echo "nameserver $ns" >> /etc/rancher/flui-resolv.conf
        done
        K3S_RESOLV_CONF_FLAG="--resolv-conf=/etc/rancher/flui-resolv.conf"

        if command -v resolvectl &>/dev/null && systemctl is-active -q systemd-resolved; then
            mkdir -p /etc/systemd/resolved.conf.d
            {
                echo "[Resolve]"
                echo "DNS=$HOST_DNS_SERVERS"
                echo "FallbackDNS=9.9.9.9"
                echo "Domains=~."
            } > /etc/systemd/resolved.conf.d/99-flui-dns.conf
            systemctl restart systemd-resolved
        fi
        log "✅ DNS resolvers pinned to $HOST_DNS_SERVERS (host drop-in + kubelet resolv-conf)"
    else
        warn "Public DNS $FIRST_DNS unreachable on port 53 — keeping the host's existing resolvers"
    fi
else
    log "DNS resolver pinning skipped (PIN_HOST_DNS=false)"
fi

log "Downloading and verifying K3s $K3S_VERSION..."
prepare_k3s_install || error "K3s $K3S_VERSION could not be downloaded and verified"

# Every server of a cluster must agree on secret encryption at rest; Flui reads
# it from a server already in the cluster.
K3S_SECRETS_FLAG=""
[ "${FLUI_SECRETS_ENCRYPTION:-false}" = "true" ] && K3S_SECRETS_FLAG="--secrets-encryption"

if declare -F flui_install_server_isolation >/dev/null; then
  flui_install_server_isolation
fi

if declare -F flui_write_memory_protection >/dev/null; then
  flui_write_memory_protection "$FLUI_K3S_ROLE"
fi

if [ "$FLUI_K3S_ROLE" = server ]; then
  # The same server flags as the first server (k3s-master-init.sh), which K3s
  # requires to match, joining it instead of starting a new cluster. The
  # overlay address is a SAN from the first boot so Flui can reach this
  # server if the first one is lost.
  log "Installing K3s server, joining $K3S_URL..."
  INSTALL_K3S_SKIP_DOWNLOAD=true \
    INSTALL_K3S_VERSION="$K3S_VERSION" \
    sh /tmp/k3s-install.sh server \
    --server "$K3S_URL" \
    --token "$K3S_TOKEN" \
    $K3S_SECRETS_FLAG \
    --disable servicelb \
    --node-name="$INSTANCE_NAME" \
    --flannel-backend=vxlan \
    --tls-san="$PRIMARY_IP" \
    ${PRIVATE_IP:+--tls-san="$PRIVATE_IP"} \
    ${FLUI_WG_ADDRESS:+--tls-san="$FLUI_WG_ADDRESS"} \
    $K3S_NODE_IP_FLAGS \
    $K3S_NODE_LABEL_FLAGS \
    $K3S_RESOLV_CONF_FLAG \
    --write-kubeconfig-mode=600 || error "Failed to install K3s server"
  K3S_SERVICE=k3s
else
  log "Installing K3s agent..."
  INSTALL_K3S_SKIP_DOWNLOAD=true \
    INSTALL_K3S_VERSION="$K3S_VERSION" \
    sh /tmp/k3s-install.sh agent \
    --server "$K3S_URL" \
    --token "$K3S_TOKEN" \
    --node-name="$INSTANCE_NAME" \
    $K3S_NODE_IP_FLAGS \
    $K3S_NODE_LABEL_FLAGS \
    $K3S_RESOLV_CONF_FLAG || error "Failed to install K3s agent"
  K3S_SERVICE=k3s-agent
fi

# A server first syncs etcd from the cluster, so it can take longer to start.
log "Waiting for the $K3S_SERVICE service to be active..."
MAX_WAIT=120
[ "$FLUI_K3S_ROLE" = server ] && MAX_WAIT=300
ELAPSED=0
until systemctl is-active --quiet "$K3S_SERVICE"; do
  if [ $ELAPSED -ge $MAX_WAIT ]; then
    error "The $K3S_SERVICE service did not become active within ${MAX_WAIT} seconds"
  fi
  log "$K3S_SERVICE not yet active, waiting..."
  sleep 5
  ELAPSED=$((ELAPSED + 5))
done

log "✅ K3s $FLUI_K3S_ROLE node is ready!"
if declare -F flui_protect_k3s_memory >/dev/null; then
  flui_protect_k3s_memory "$FLUI_K3S_ROLE" "$K3S_SERVICE"
fi
log "Node IP: $PRIMARY_IP"
log "Joined to cluster at: $K3S_URL"

if [ -f /tmp/flui-modules/os-updates.sh ]; then
    # shellcheck source=../modules/os-updates.sh
    source /tmp/flui-modules/os-updates.sh
    restore_os_updates || true
    install_metadata_guard || true
fi
rm -rf /tmp/flui-modules

# ============================================================
# STEP 4: Configure kubectl for cluster access
# ============================================================
if [ "$FLUI_K3S_ROLE" = server ]; then
  # A server carries its own admin kubeconfig; `k3s kubectl` uses it.
  touch /var/log/k3s-worker-ready
  log "=== Server Node Initialization Complete ==="
  exit 0
fi
log "Configuring kubectl to access the cluster..."

# Create kubeconfig directory
mkdir -p /root/.kube

# Create kubeconfig that points to the master node
cat > /root/.kube/config <<EOF
apiVersion: v1
kind: Config
clusters:
- cluster:
    server: https://${MASTER_IP}:6443
    insecure-skip-tls-verify: true
  name: k3s
contexts:
- context:
    cluster: k3s
    user: k3s
  name: k3s
current-context: k3s
users:
- name: k3s
  user:
    token: ${K3S_TOKEN}
EOF

chmod 600 /root/.kube/config

# Export KUBECONFIG for this shell session (CRITICAL: must be set before kubectl commands)
export KUBECONFIG=/root/.kube/config

# Set KUBECONFIG environment variable in bash profile for future sessions
if ! grep -q "KUBECONFIG" /root/.bashrc; then
    echo 'export KUBECONFIG=/root/.kube/config' >> /root/.bashrc
    log "✅ Added KUBECONFIG to /root/.bashrc"
fi

log "✅ kubectl configured to access cluster at ${MASTER_IP}:6443"

# Test kubectl connection
log "Testing kubectl connection..."
if kubectl get nodes &>/dev/null; then
    log "✅ kubectl successfully connected to cluster"
    kubectl get nodes | tee -a "$LOG_FILE"
else
    warn "kubectl connection test failed - you may need to manually configure kubeconfig"
fi

# Create marker file for success
touch /var/log/k3s-worker-ready

log "=== Worker Node Initialization Complete ==="
