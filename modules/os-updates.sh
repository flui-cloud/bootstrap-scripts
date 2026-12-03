#!/bin/bash
# Turns the operating system's security updates back on once the node is up.
#
# flui-init.sh masks the apt timers for the length of the bootstrap, so that an
# unattended upgrade does not hold the dpkg lock while packages are installed.
# The mask is runtime-only and would lift at the next reboot, but nothing
# reboots a node on its own: without this, a node that is never rebooted never
# gets a security update. Reboots after a kernel update are Flui's to schedule,
# inside the cluster's maintenance window, so automatic reboots stay off here.

if ! type log &>/dev/null; then
    log() { echo "[$(date +'%H:%M:%S')] $1"; }
fi
if ! type warn &>/dev/null; then
    warn() { echo "[$(date +'%H:%M:%S')] WARNING: $1"; }
fi

restore_os_updates() {
    if ! command -v apt-get &>/dev/null; then
        log "No apt on this host; operating system updates are left as they are"
        return 0
    fi
    cat > /etc/apt/apt.conf.d/20auto-upgrades <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
CONF
    cat > /etc/apt/apt.conf.d/52flui-unattended-upgrades <<'CONF'
// Flui reboots nodes one at a time inside the maintenance window.
Unattended-Upgrade::Automatic-Reboot "false";
CONF
    systemctl unmask --runtime apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
    systemctl unmask apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
    systemctl enable --now apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || {
        warn "Could not re-enable the apt timers; security updates stay off on this node"
        return 1
    }
    systemctl enable --now unattended-upgrades.service 2>/dev/null || true
    log "✅ Operating system security updates re-enabled"
}

# Pods reach the provider's metadata service through the node, and it answers
# with the node's user-data. The whole link-local range is dropped, because the
# address differs by provider (169.254.42.42 on Scaleway, 169.254.169.254 on most
# others). Dropped in the raw table: kube-router's chain heads FORWARD and accepts
# pods no policy selects, so a forward rule never sees them. Only the pod network
# is matched, so the platform's host-network pods are unaffected; a timer
# reasserts it. Flui installs the same guard on existing nodes.
install_metadata_guard() {
    command -v iptables &>/dev/null || return 0
    mkdir -p /usr/local/lib/flui
    cat > /usr/local/lib/flui/metadata-guard.sh <<'SCRIPT'
#!/bin/sh
command -v iptables >/dev/null 2>&1 || exit 0
iptables -D FORWARD -s 10.42.0.0/16 -d 169.254.169.254/32 -j DROP 2>/dev/null || true
iptables -t raw -D PREROUTING -s 10.42.0.0/16 -d 169.254.169.254/32 -j DROP 2>/dev/null || true
iptables -t raw -C PREROUTING -s 10.42.0.0/16 -d 169.254.0.0/16 -j DROP 2>/dev/null ||
  iptables -t raw -I PREROUTING 1 -s 10.42.0.0/16 -d 169.254.0.0/16 -j DROP
SCRIPT
    chmod 755 /usr/local/lib/flui/metadata-guard.sh
    cat > /etc/systemd/system/flui-metadata-guard.service <<'UNIT'
[Unit]
Description=Keep pods away from the provider metadata service
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/lib/flui/metadata-guard.sh
UNIT
    cat > /etc/systemd/system/flui-metadata-guard.timer <<'UNIT'
[Unit]
Description=Reassert the metadata service guard

[Timer]
OnBootSec=30s
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
UNIT
    systemctl daemon-reload
    systemctl enable --now flui-metadata-guard.timer &>/dev/null || warn "Could not start the metadata guard"
    /usr/local/lib/flui/metadata-guard.sh && log "✅ Pods cannot reach the provider metadata service"
}
