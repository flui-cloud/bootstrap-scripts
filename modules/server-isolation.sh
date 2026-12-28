#!/bin/bash
# Keeps the pods of a server apart over IPv6, where no network policy reaches.
# Rendered by flui-core (src/modules/node-maintenance/server-isolation.core.ts),
# which writes the same files on servers installed before this module, when the
# cluster's owner asks; keep the two identical, byte for byte.

# Before K3s starts, so no pod ever runs without it.
flui_install_server_isolation() {
mkdir -p /usr/local/lib/flui
cat > /usr/local/lib/flui/server-isolation.sh <<'SCRIPT'
#!/bin/sh
flui_server_isolation() {
  server_isolation=0
  if [ ! -e /proc/net/if_inet6 ]; then
    server_isolation=1
  elif grep -q '"EnableIPv6": *true' /var/lib/rancher/k3s/agent/etc/flannel/net-conf.json 2>/dev/null || ip -6 addr show dev cni0 scope global 2>/dev/null | grep -q inet6; then
    server_isolation=3
  elif ! command -v ip6tables >/dev/null 2>&1; then
    server_isolation=2
  elif [ "$(ip6tables -w 10 -t raw -S PREROUTING 2>/dev/null | sed -n 2p)" = '-A PREROUTING -i cni0 -j DROP' ] && [ "$(cat /proc/sys/net/bridge/bridge-nf-call-ip6tables 2>/dev/null)" = 1 ]; then
    server_isolation=1
  fi
}
flui_server_isolation
case $server_isolation in
  1) exit 0 ;;
  2)
    echo 'ip6tables is not installed, so the pods of this server still reach each other over IPv6' >&2
    exit 1
    ;;
  3)
    while ip6tables -w 10 -t raw -D PREROUTING -i cni0 -j DROP 2>/dev/null; do :; done
    echo 'the pods of this server have IPv6 addresses, so their IPv6 traffic is left as it is'
    exit 0
    ;;
esac
modprobe br_netfilter 2>/dev/null
echo 1 > /proc/sys/net/bridge/bridge-nf-call-ip6tables 2>/dev/null
while ip6tables -w 10 -t raw -D PREROUTING -i cni0 -j DROP 2>/dev/null; do :; done
ip6tables -w 10 -t raw -I PREROUTING 1 -i cni0 -j DROP
flui_server_isolation
[ "$server_isolation" = 1 ] && exit 0
echo 'the pods of this server still reach each other over IPv6: the rule could not be written' >&2
exit 1
SCRIPT
chmod 755 /usr/local/lib/flui/server-isolation.sh
cat > /etc/systemd/system/flui-server-isolation.service <<'UNIT'
[Unit]
Description=Keep the pods of this server apart over IPv6
After=nftables.service netfilter-persistent.service ufw.service firewalld.service
Before=k3s.service k3s-agent.service

[Service]
Type=oneshot
ExecStart=/usr/local/lib/flui/server-isolation.sh

[Install]
WantedBy=multi-user.target
UNIT
cat > /etc/systemd/system/flui-server-isolation.timer <<'UNIT'
[Unit]
Description=Reassert that the pods of this server are kept apart over IPv6

[Timer]
OnBootSec=30s
OnUnitActiveSec=1min

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable flui-server-isolation.service >/dev/null 2>&1 || log "server isolation would not start with the server"
systemctl enable --now flui-server-isolation.timer >/dev/null 2>&1 || log "could not start the timer of the server isolation"
if said=$(/usr/local/lib/flui/server-isolation.sh 2>&1); then
  log "server isolation: ${said:-on}"
else
  log "server isolation is NOT on: ${said:-the rule could not be written}"
fi
}
