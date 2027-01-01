#!/bin/bash
# Who this server and its applications ask when they look up a name. Sourced by
# k3s-master-init.sh and k3s-worker-init.sh, before K3s is installed.
#
# PIN_HOST_DNS      true: the addresses below; false: the ones the provider gives
# HOST_DNS_SERVERS  up to three IPv4 addresses, in the order they are asked
#
# Two files say it. /etc/systemd/resolved.conf.d/99-flui-dns.conf is for the
# server; /etc/rancher/flui-resolv.conf is what its applications get, and K3s
# reads it anew for every application it starts. K3s is always told about that
# file, so that Flui can change the choice later without restarting it.
#
# A hosting provider's own name servers keep "this name does not exist" for as
# long as the zone allows (an hour on some), which holds back certificates for
# new addresses: that is why public ones are the default. Quad9 is asked at its
# unfiltered address, so that no name a customer uses is refused.

FLUI_DEFAULT_NAME_SERVERS="9.9.9.10 1.1.1.1"
FLUI_PODS_RESOLV_CONF=${FLUI_PODS_RESOLV_CONF:-/etc/rancher/flui-resolv.conf}
FLUI_RESOLVED_DROPIN=${FLUI_RESOLVED_DROPIN:-/etc/systemd/resolved.conf.d/99-flui-dns.conf}
FLUI_RESOLVED_OWN=${FLUI_RESOLVED_OWN:-/run/systemd/resolve/resolv.conf}
FLUI_SYSTEM_RESOLV_CONF=${FLUI_SYSTEM_RESOLV_CONF:-/etc/resolv.conf}

# An open port says nothing about the answers behind it, so a real name is
# asked for: the one Flui's images are downloaded from.
name_server_answers() {
    local said _
    for _ in 1 2; do
        # shellcheck disable=SC2016
        said=$(timeout 3 bash -c 'exec 3<>"/dev/udp/$1/53" && printf "\x46\x4c\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x04ghcr\x02io\x00\x00\x01\x00\x01" >&3 && dd bs=512 count=1 <&3 2>/dev/null' _ "$1" 2>/dev/null | od -An -v -tx1 | tr -d ' \n') || said=""
        case "$said" in
            464c????00010000*) return 1 ;;
            464c[89a-f]??00001*) return 0 ;;
        esac
    done
    return 1
}

# Some addresses only answer the server itself, never an application on it.
only_for_the_server='[[:space:]](127\.|169\.254\.|::1)'

use_provider_name_servers() {
    local file own=""
    if [ -e "$FLUI_RESOLVED_DROPIN" ]; then
        rm -f "$FLUI_RESOLVED_DROPIN"
        systemctl restart systemd-resolved || true
    fi
    for file in "$FLUI_RESOLVED_OWN" "$FLUI_SYSTEM_RESOLV_CONF"; do
        if grep -E '^nameserver[[:space:]]' "$file" 2>/dev/null | grep -qvE "$only_for_the_server"; then
            own=$file
            break
        fi
    done
    mkdir -p "$(dirname "$FLUI_PODS_RESOLV_CONF")"
    rm -f "$FLUI_PODS_RESOLV_CONF"
    [ -n "$own" ] || return 1
    if grep -qE "^nameserver$only_for_the_server" "$own"; then
        grep -E '^nameserver[[:space:]]' "$own" | grep -vE "$only_for_the_server" > "$FLUI_PODS_RESOLV_CONF"
    else
        ln -s "$own" "$FLUI_PODS_RESOLV_CONF"
    fi
}

use_name_servers() {
    local ns
    mkdir -p "$(dirname "$FLUI_PODS_RESOLV_CONF")"
    rm -f "$FLUI_PODS_RESOLV_CONF"
    for ns in "$@"; do
        echo "nameserver $ns"
    done > "$FLUI_PODS_RESOLV_CONF"
    if command -v resolvectl &>/dev/null && systemctl is-active -q systemd-resolved; then
        mkdir -p "$(dirname "$FLUI_RESOLVED_DROPIN")"
        {
            echo "[Resolve]"
            echo "DNS=$*"
            echo "FallbackDNS="
            echo "Domains=~."
        } > "$FLUI_RESOLVED_DROPIN"
        systemctl restart systemd-resolved
    fi
}

# Sets K3S_RESOLV_CONF_FLAG, and ACME_SELFCHECK_NAMESERVERS unless the caller did:
# certificates are checked through the same name servers, and through none of
# their own (empty) where the provider's are used.
set_name_servers() {
    local servers answers=0 ns
    K3S_RESOLV_CONF_FLAG=""
    if [ "${PIN_HOST_DNS:-true}" = "true" ]; then
        read -ra servers <<< "${HOST_DNS_SERVERS:-$FLUI_DEFAULT_NAME_SERVERS}"
        for ns in "${servers[@]}"; do
            if name_server_answers "$ns"; then
                answers=$((answers + 1))
            else
                warn "The name server $ns does not answer this server"
            fi
        done
        if [ "$answers" -gt 0 ]; then
            use_name_servers "${servers[@]}"
            K3S_RESOLV_CONF_FLAG="--resolv-conf=$FLUI_PODS_RESOLV_CONF"
            if [ -z "${ACME_SELFCHECK_NAMESERVERS+set}" ]; then
                ACME_SELFCHECK_NAMESERVERS=$(printf '%s:53,' "${servers[@]}")
                ACME_SELFCHECK_NAMESERVERS=${ACME_SELFCHECK_NAMESERVERS%,}
            fi
            log "✅ Names are looked up through ${servers[*]}"
            return 0
        fi
        warn "None of the name servers chosen (${servers[*]}) answers this server - it keeps the ones its provider gives it"
    fi
    if use_provider_name_servers; then
        K3S_RESOLV_CONF_FLAG="--resolv-conf=$FLUI_PODS_RESOLV_CONF"
        log "✅ Names are looked up through the provider's own name servers"
    else
        warn "The provider gives this server no name server its applications can reach - K3s chooses on its own"
    fi
    if [ -z "${ACME_SELFCHECK_NAMESERVERS+set}" ]; then
        ACME_SELFCHECK_NAMESERVERS=""
    fi
    return 0
}
