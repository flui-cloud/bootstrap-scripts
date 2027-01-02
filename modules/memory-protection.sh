#!/bin/bash
# Memory and threads kept for the system and K3s, and the point where pods
# start to be evicted, worked out from this node's memory. Without it K3s
# exits when the pods use their limits. The same functions are rendered by
# flui-core (src/modules/node-maintenance/memory-protection.core.ts), which
# writes the same file on nodes installed before this module and restarts K3s
# in the maintenance window; keep the two identical, byte for byte.

FLUI_MEMORY_PROTECTION_FILE=/etc/rancher/k3s/config.yaml.d/50-flui-memory.yaml

flui_up() { echo $(( ($1 + 63) / 64 * 64 )); }
flui_clamp() {
  v=$1
  [ "$v" -lt "$2" ] && v=$2
  [ "$v" -gt "$3" ] && v=$3
  echo "$v"
}
flui_memory_recipe() {
  total=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
  [ -n "$2" ] && total=$2
  server=$(flui_clamp "$(flui_up $((1024 + (total - 4096) / 8)))" 1024 2048)
  if [ "$1" = server ]; then
    kube=$server
  else
    kube=$(flui_clamp "$(flui_up $((server / 2)))" 512 1024)
  fi
  hard=200
  soft=300
  system=768
  [ "$total" -lt 8192 ] && system=512
  return 0
}
flui_memory_config() {
  flui_memory_recipe "$1" "$2"
  echo '# Written by Flui: memory and threads kept for the system and K3s, and where pods start to be evicted.'
  echo 'kubelet-arg+:'
  printf '  - "system-reserved=memory=%sMi,pid=2048"\n' "$system"
  printf '  - "kube-reserved=memory=%sMi,pid=4096"\n' "$kube"
  printf '  - "eviction-hard=memory.available<%sMi,nodefs.available<5%%,imagefs.available<5%%"\n' "$hard"
  printf '  - "eviction-soft=memory.available<%sMi"\n' "$soft"
  echo '  - "eviction-soft-grace-period=memory.available=10s"'
  echo '  - "eviction-max-pod-grace-period=30"'
  echo '  - "pod-max-pids=4096"'
}
# How often K3s cleans its memory. Read by K3s when it next starts.
flui_k3s_cleaning() {
  flui_memory_recipe server "$2"
  units=/etc/systemd/system
  [ "$#" -gt 2 ] && units=$3
  cleaning=$units/$1.service.d/30-flui-memory.conf
  if [ "$total" -lt 8192 ]; then
    mkdir -p "$units/$1.service.d"
    printf '[Service]\nEnvironment=GOGC=50\n' > "$cleaning"
  else
    rm -f "$cleaning"
  fi
}
# Before K3s is installed, so it starts with the protection.
flui_write_memory_protection() {
    mkdir -p "$(dirname "$FLUI_MEMORY_PROTECTION_FILE")"
    flui_memory_config "$1" "" > "$FLUI_MEMORY_PROTECTION_FILE"
    if [ "$1" = server ]; then flui_k3s_cleaning k3s ""; else flui_k3s_cleaning k3s-agent ""; fi
    flui_memory_recipe "$1" ""
    log "Memory protection: K3s keeps $kube MiB, the system $system MiB; pods are evicted below $hard MiB free"
}

# Once the K3s unit exists.
flui_protect_k3s_memory() {
    flui_memory_recipe "$1" ""
    systemctl set-property "$2.service" MemoryLow="$kube"M >/dev/null 2>&1 || warn "Could not protect the memory of $2"
    systemctl set-property system.slice MemoryLow=$((kube + 512))M >/dev/null 2>&1 || warn "Could not protect the memory of the system services"
}
