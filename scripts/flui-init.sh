#!/bin/bash
# flui-init.sh - System Monitoring installer for Ubuntu 22/24
# Version: 1.3.0
# Uses modular monitoring components from modules/ directory

set -euo pipefail

# Configuration
readonly FLUI_USER="flui"
readonly LOG_FILE="/var/log/flui-init.log"
readonly NODE_EXPORTER_VERSION="1.7.0"
readonly VECTOR_VERSION="0.34.1"

# Monitoring configuration (can be overridden by environment variables)
PROMETHEUS_ENDPOINT="${PROMETHEUS_ENDPOINT:-}"
LOKI_ENDPOINT="${LOKI_ENDPOINT:-}"
SERVER_TYPE="${SERVER_TYPE:-vps}"

# SERVER_ID is REQUIRED - must be explicitly provided
# For K3s nodes: database node UUID from infrastructure_cluster_nodes table
# For VPS servers: unique server identifier
SERVER_ID="${SERVER_ID:-}"
if [[ -z "$SERVER_ID" ]]; then
    echo "ERROR: SERVER_ID is required but was not provided" >&2
    echo "SERVER_ID must be a unique identifier for this server in the monitoring system" >&2
    exit 1
fi

CLOUD_PROVIDER="${CLOUD_PROVIDER:-unknown}"
CLUSTER_ID="${CLUSTER_ID:-unknown}"
CLUSTER_NAME="${CLUSTER_NAME:-unknown}"

# Colors
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly NC='\033[0m'

log() {
    echo -e "${GREEN}[$(date +'%H:%M:%S')]${NC} $1" | tee -a "$LOG_FILE"
}

warn() {
    echo -e "${YELLOW}[$(date +'%H:%M:%S')]${NC} WARNING: $1" | tee -a "$LOG_FILE"
}

error() {
    echo -e "${RED}[$(date +'%H:%M:%S')]${NC} ERROR: $1" | tee -a "$LOG_FILE"
    exit 1
}

detect_system() {
    log "Detecting system..."

    if [[ ! -f /etc/os-release ]]; then
        error "/etc/os-release not found"
    fi

    source /etc/os-release

    if [[ "$ID" != "ubuntu" ]]; then
        error "Unsupported OS: $ID (only Ubuntu supported)"
    fi

    case "$VERSION_ID" in
        "22.04"|"24.04")
            log "Ubuntu $VERSION_ID detected"
            ;;
        *)
            error "Unsupported Ubuntu version: $VERSION_ID"
            ;;
    esac

    case "$(uname -m)" in
        x86_64 | aarch64 | arm64) ;;
        *) error "Unsupported architecture: $(uname -m)" ;;
    esac

    log "✅ System validation passed"
}

disable_unattended_upgrades() {
    log "Stopping unattended-upgrades for the duration of bootstrap..."

    # unattended-upgrades.service (unattended-upgrade-shutdown --wait-for-signal)
    # is the one that matters: KillMode=process means `stop` sends it a real
    # SIGTERM, which its own handler treats as "finish the current dpkg step,
    # then exit" — the same clean path Ubuntu uses at shutdown, never a raw
    # kill mid-transaction. It restarts on the next real boot on its own
    # (WantedBy=multi-user.target), so nothing here needs to restore it.
    #
    # apt-daily.service/apt-daily-upgrade.service are also KillMode=process,
    # but that only signals the `apt.systemd.daily` wrapper shell — a dpkg
    # child it already spawned keeps running regardless. Stopping them is
    # still worth doing (it cancels a run that hasn't started a child yet),
    # but the actual lock-holder is unattended-upgrades.service; don't treat
    # these three as equivalent.
    #
    # The timers are the part that must NOT just be `stop`ped: RandomizedDelaySec
    # means unattended-upgrades can start at any point in the first hour after
    # boot, so a plain `stop` only cancels a queued run for THIS timer period —
    # a plain `stop` also doesn't survive being re-triggered and, unlike the
    # service, has no self-restart to rely on, so silently leaves automatic
    # security updates off for the node's entire uptime unless something
    # explicitly restores it. `--runtime` mask makes it unstartable for the
    # rest of THIS boot only — it reverts on its own at the next real reboot,
    # same "no restore needed" property as the service above, but for the
    # right reason.
    systemctl mask --runtime apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
    systemctl stop apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
    systemctl stop unattended-upgrades.service apt-daily.service apt-daily-upgrade.service 2>/dev/null || true

    # Stopping the service signals its process but doesn't guarantee the
    # dpkg lock is free the instant this call returns — apt itself waits on
    # both lock-frontend (held for the whole run) and the plain dpkg lock
    # (held per-package), so check both. Worth waiting for patiently: a wait
    # here costs nothing but time, where giving up early just reproduces the
    # apt-get failure this exists to prevent, further downstream where it's
    # harder to diagnose.
    if ! command -v fuser &>/dev/null; then
        warn "fuser not installed — cannot confirm the dpkg lock is free, proceeding immediately"
        return
    fi
    local waited=0
    local max_wait=600
    while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock &>/dev/null; do
        if [ "$waited" -ge "$max_wait" ]; then
            warn "dpkg lock still held after ${max_wait}s — proceeding anyway"
            break
        fi
        if [ $((waited % 30)) -eq 0 ]; then
            log "Still waiting for dpkg lock (${waited}s elapsed, held by: $(fuser -v /var/lib/dpkg/lock-frontend 2>&1 | tail -n +2))"
        fi
        sleep 5
        waited=$((waited + 5))
    done
}

update_system() {
    log "Updating system packages..."

    export DEBIAN_FRONTEND=noninteractive
    disable_unattended_upgrades

    # One broken server behind the archive's name refuses files, or takes the
    # connection and never answers. On its own apt gives up on the first after
    # seven seconds, and waits half a minute per file on the second.
    cat > /etc/apt/apt.conf.d/99flui-archive << 'EOF'
Acquire::Retries "8";
Acquire::http::Timeout "5";
EOF

    # Retry rather than pre-check: waiting for the lock only proves it was free
    # at that instant, and cloud-init's own package stage can take it a moment
    # later. disable_unattended_upgrades does not cover that stage, and
    # DPkg::Lock::Timeout does not cover the dpkg *frontend* lock.
    apt_with_retry() {
        local what="$1"; shift
        local attempt=1
        local out
        while [ "$attempt" -le 30 ]; do
            if out=$(apt-get -o DPkg::Lock::Timeout=180 "$@" 2>&1); then
                return 0
            fi
            if echo "$out" | grep -qiE "could not get lock|unable to acquire|dpkg frontend"; then
                if [ $((attempt % 6)) -eq 0 ]; then
                    log "Waiting for another apt to finish before ${what} (attempt ${attempt})"
                fi
                attempt=$((attempt + 1))
                sleep 5
                continue
            fi
            echo "$out" | tail -5
            return 1
        done
        log "Gave up waiting for the dpkg lock after ${attempt} attempts"
        echo "$out" | tail -5
        return 1
    }

    if ! apt_with_retry "updating package lists" update -qq; then
        error "Failed to update package lists"
    fi

    if ! apt_with_retry "installing essential packages" install -qq -y curl wget ca-certificates gnupg software-properties-common apt-transport-https tar gzip systemd gettext-base; then
        error "Failed to install essential packages"
    fi

    log "✅ System packages updated"
}

# Source monitoring modules
# These modules are now shared across all server types (VPS, K3s nodes, Build Agents)
MODULES_DIR="$(dirname "$0")/modules"

# Check if modules directory exists, if not try alternate path
if [ ! -d "$MODULES_DIR" ]; then
    # When embedded in cloud-init, modules might be in different location
    MODULES_DIR="/tmp/flui-modules"
fi

# Try to load monitoring modules, but don't fail if they're not available
# This makes the script more resilient - monitoring is optional, CA installation is critical
if [ -f "${MODULES_DIR}/monitoring.sh" ]; then
    if source "${MODULES_DIR}/node-exporter.sh" && \
       source "${MODULES_DIR}/vector.sh" && \
       source "${MODULES_DIR}/monitoring.sh"; then
        log "✅ Monitoring modules loaded from ${MODULES_DIR}"
    else
        warn "Failed to load some monitoring modules from ${MODULES_DIR}"
        warn "Continuing without monitoring - this is non-critical"
    fi
else
    warn "Monitoring modules not found in ${MODULES_DIR}"
    warn "Continuing without monitoring - CA installation and security are still enforced"
fi

# Loaded separately from the monitoring set on purpose: the overlay is how the
# control cluster reaches this node when the two share no private network, so it
# must not disappear because an unrelated module is missing.
if [ -f "${MODULES_DIR}/wireguard.sh" ]; then
    if source "${MODULES_DIR}/wireguard.sh"; then
        log "✅ Management overlay module loaded from ${MODULES_DIR}"
    else
        warn "Failed to load the management overlay module from ${MODULES_DIR}"
    fi
else
    warn "Management overlay module not found in ${MODULES_DIR}"
fi

configure_logging() {
    log "Configuring system logging..."

    mkdir -p /etc/systemd/journald.conf.d
    cat > /etc/systemd/journald.conf.d/flui.conf << 'EOF'
[Journal]
Storage=persistent
Compress=yes
MaxRetentionSec=7days
MaxFileSec=100M
SystemMaxUse=1G
ForwardToSyslog=yes
EOF

    systemctl restart systemd-journald
    log "✅ System logging configured"
}

setup_flui_user() {
    log "Setting up flui user..."

    if ! id "$FLUI_USER" &>/dev/null; then
        if ! useradd -m -s /bin/bash "$FLUI_USER"; then
            error "Failed to create user: $FLUI_USER"
        fi
        log "Created user: $FLUI_USER"
    else
        log "User $FLUI_USER already exists"
    fi

    local subuid_entry="${FLUI_USER}:100000:65536"

    if ! grep -q "^${FLUI_USER}:" /etc/subuid; then
        echo "$subuid_entry" >> /etc/subuid
    fi

    if ! grep -q "^${FLUI_USER}:" /etc/subgid; then
        echo "$subuid_entry" >> /etc/subgid
    fi

    if ! loginctl enable-linger "$FLUI_USER"; then
        warn "Failed to enable lingering for $FLUI_USER"
    fi

    sudo -u "$FLUI_USER" mkdir -p \
        "/home/$FLUI_USER/.config/containers" \
        "/home/$FLUI_USER/.local/share/containers" \
        "/home/$FLUI_USER/.config/systemd/user" \
        "/home/$FLUI_USER/logs" \
        "/home/$FLUI_USER/data"

    sudo -u "$FLUI_USER" cat > "/home/$FLUI_USER/.config/containers/storage.conf" << 'EOF'
[storage]
driver = "overlay"
runroot = "/run/user/1000/containers"
graphroot = "/home/flui/.local/share/containers/storage"

[storage.options]
additionalimagestores = []

[storage.options.overlay]
mountopt = "nodev"
EOF

    chown -R "$FLUI_USER:$FLUI_USER" "/home/$FLUI_USER"
    log "✅ Flui user configured"
}

install_ca_public_key() {
    log "Installing SSH Certificate Authority..."

    # Check if CA public key is provided via environment variable
    if [[ -z "${FLUI_CA_PUBLIC_KEY:-}" ]]; then
        warn "FLUI_CA_PUBLIC_KEY not set, skipping CA installation"
        return 0
    fi

    # Backup existing sshd_config
    if [[ -f /etc/ssh/sshd_config ]]; then
        cp /etc/ssh/sshd_config "/etc/ssh/sshd_config.bak.$(date +%s)"
    fi

    # Install CA public key
    echo "$FLUI_CA_PUBLIC_KEY" > /etc/ssh/trusted_user_ca_keys
    chmod 644 /etc/ssh/trusted_user_ca_keys
    log "✅ CA public key installed to /etc/ssh/trusted_user_ca_keys"

    # Configure sshd to trust CA
    if ! grep -q "^TrustedUserCAKeys" /etc/ssh/sshd_config; then
        echo "TrustedUserCAKeys /etc/ssh/trusted_user_ca_keys" >> /etc/ssh/sshd_config
        log "✅ TrustedUserCAKeys configured in sshd_config"
    else
        log "⊙ TrustedUserCAKeys already configured"
    fi

    # Disable password authentication (security hardening)
    sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
    log "✅ Password authentication disabled"

    # Reload SSH daemon
    if systemctl reload sshd 2>/dev/null; then
        log "✅ SSH daemon reloaded (sshd)"
    elif systemctl reload ssh 2>/dev/null; then
        log "✅ SSH daemon reloaded (ssh)"
    else
        warn "Could not reload SSH daemon. Manual restart may be required."
        warn "SSH will use new configuration after next connection."
        # Don't fail - SSH reload is non-critical since we're already connected
    fi

    log "✅ SSH CA installation completed"
}

configure_security() {
    log "Configuring security..."

    if ! apt-get -o DPkg::Lock::Timeout=180 install -qq -y fail2ban; then
        warn "Failed to install security packages"
        return
    fi

    local ssh_port=$(ss -tlnp | grep sshd | awk '{print $4}' | cut -d: -f2 | head -1)
    ssh_port=${ssh_port:-22}

    cat > /etc/fail2ban/jail.local << EOF
[DEFAULT]
bantime = 3600
findtime = 600
maxretry = 3

[sshd]
enabled = true
port = $ssh_port
filter = sshd
logpath = /var/log/auth.log
EOF

    systemctl enable --now fail2ban &>/dev/null
    log "✅ Security configured"
}

test_installations() {
    log "Testing installations..."

    if curl -f -s http://localhost:9100/metrics >/dev/null 2>&1; then
        log "✅ Node Exporter responding"
    else
        warn "Node Exporter not responding"
    fi

    if curl -s http://localhost:8686/health &>/dev/null; then
        log "✅ Vector API responding"
    else
        warn "Vector API not responding"
    fi

    log "✅ Installation testing completed"
}

cleanup() {
    log "Cleaning up..."
    apt-get -o DPkg::Lock::Timeout=180 autoremove -qq -y &>/dev/null || true
    apt-get -o DPkg::Lock::Timeout=180 autoclean -qq &>/dev/null || true
    # The K3s script that called this one still has modules to run.
    find /tmp /var/tmp -maxdepth 1 -name 'flui-*' ! -name flui-modules -exec rm -rf {} + || true
    rm -rf /tmp/node_exporter-* || true
    log "✅ Cleanup completed"
}

main() {
    local start_time=$(date +%s)

    touch "$LOG_FILE"
    chmod 644 "$LOG_FILE"

    log "🚀 Starting Flui.cloud installation"

    if [[ $EUID -ne 0 ]]; then
        error "This script must be run as root"
    fi

    detect_system

    # CRITICAL: Install CA public key FIRST, before any operations that might fail
    # This ensures SSH access is always available for debugging
    install_ca_public_key

    update_system

    # Before monitoring, deliberately: when the two clusters share no private
    # network, the overlay is the address the telemetry will be told to push to.
    # Raising it first means the endpoint is reachable by the time Vector is
    # pointed at it, instead of failing its first sends.
    if type setup_flui_overlay &>/dev/null; then
        setup_flui_overlay
    fi

    # Use modular monitoring installation (Node Exporter + Vector)
    # Note: Monitoring modules are optional and loaded conditionally above
    if type install_monitoring &>/dev/null; then
        install_monitoring "$PROMETHEUS_ENDPOINT" "$LOKI_ENDPOINT" "$SERVER_TYPE" "$SERVER_ID" "$CLOUD_PROVIDER" "$CLUSTER_ID" "$CLUSTER_NAME"
    else
        log "⚠️  Monitoring installation skipped (modules not available)"
    fi
    configure_logging
    setup_flui_user
    configure_security
    test_installations
    cleanup

    local end_time=$(date +%s)
    local duration=$((end_time - start_time))

    log ""
    log "🎉 Flui.cloud installation completed!"
    log "⏱️  Duration: ${duration} seconds"
    log "✅ Instance ready for deployment!"
}

trap 'error "Script failed at line $LINENO"' ERR
main "$@"
