#!/bin/bash
# Downloads that are checked before anything runs them.
#
# Every binary a node installs from the internet goes through here, against a
# checksum that is either pinned in this repository or handed over by Flui for
# the version it asked for. A mismatch stops the install: a node that refuses to
# boot is a support ticket, a node that runs a tampered binary as root is not
# something anyone finds out about.

if ! type log &>/dev/null; then
    log() { echo "[$(date +'%H:%M:%S')] $1"; }
fi
if ! type warn &>/dev/null; then
    warn() { echo "[$(date +'%H:%M:%S')] WARNING: $1"; }
fi

# The install scripts set the same; a platform update sources this file alone.
FLUI_FETCH_OPTS="${FLUI_FETCH_OPTS:---connect-timeout 10 --speed-limit 1000 --speed-time 20 --max-time 900 --retry 6 --retry-delay 3 --retry-max-time 240 --retry-all-errors}"

FLUI_HELM_VERSION="v3.22.1"
FLUI_HELM_SHA256_AMD64="896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea"
FLUI_HELM_SHA256_ARM64="4c29e286b279d170fa048ddfc3e4e83dcd069ca9c52102766ba672d7149e694d"

node_arch() {
    case "$(uname -m)" in
        aarch64 | arm64) echo arm64 ;;
        *) echo amd64 ;;
    esac
}

verify_sha256() {
    local file="$1" expected="$2"
    if [ -z "$expected" ]; then
        warn "No checksum to verify $file against"
        return 1
    fi
    if ! echo "${expected}  ${file}" | sha256sum -c --quiet - >/dev/null 2>&1; then
        warn "Checksum mismatch for $file (expected $expected, got $(sha256sum "$file" | cut -d' ' -f1))"
        return 1
    fi
}

fetch_verified() {
    local url="$1" dest="$2" expected="$3"
    curl -fsSL $FLUI_FETCH_OPTS -o "$dest" "$url" || {
        warn "Download failed: $url"
        return 1
    }
    verify_sha256 "$dest" "$expected" || {
        rm -f "$dest"
        return 1
    }
}

# Leaves a checked K3s binary at /usr/local/bin/k3s and the installer of the
# same version at /tmp/k3s-install.sh, to run with INSTALL_K3S_SKIP_DOWNLOAD.
# Checksums come from Flui (K3S_SHA256_AMD64/ARM64, K3S_INSTALL_SHA256). For a
# version Flui has no checksums for, the binary is checked against the list
# published with the same release and the installer is taken from the release
# tag rather than from get.k3s.io, which follows the main branch.
prepare_k3s_install() {
    local arch bin expected tag base
    arch=$(node_arch)
    if [ "$arch" = arm64 ]; then
        bin=k3s-arm64
        expected="${K3S_SHA256_ARM64:-}"
    else
        bin=k3s
        expected="${K3S_SHA256_AMD64:-}"
    fi
    tag="${K3S_VERSION//+/%2B}"
    base="https://github.com/k3s-io/k3s/releases/download/${tag}"

    curl -fsSL $FLUI_FETCH_OPTS -o /tmp/k3s-install.sh \
        "https://raw.githubusercontent.com/k3s-io/k3s/${tag}/install.sh" || {
        warn "Could not download the K3s installer for $K3S_VERSION"
        return 1
    }
    if [ -n "${K3S_INSTALL_SHA256:-}" ]; then
        verify_sha256 /tmp/k3s-install.sh "$K3S_INSTALL_SHA256" || return 1
    else
        log "K3s installer taken from the $K3S_VERSION tag (no checksum from Flui for this version)"
    fi

    if [ -z "$expected" ]; then
        curl -fsSL $FLUI_FETCH_OPTS -o /tmp/k3s-sha256sum.txt "${base}/sha256sum-${arch}.txt" || {
            warn "Could not download the checksum list of the $K3S_VERSION release"
            return 1
        }
        expected=$(awk -v b="$bin" '$2 == b { print $1 }' /tmp/k3s-sha256sum.txt)
        log "K3s binary checked against the checksum list of the $K3S_VERSION release"
    fi
    fetch_verified "${base}/${bin}" /usr/local/bin/k3s.download "$expected" || return 1
    chmod 755 /usr/local/bin/k3s.download
    mv -f /usr/local/bin/k3s.download /usr/local/bin/k3s
    log "✅ K3s $K3S_VERSION binary verified"
}

install_helm_verified() {
    local arch expected archive
    command -v helm &>/dev/null && return 0
    arch=$(node_arch)
    if [ "$arch" = arm64 ]; then expected="$FLUI_HELM_SHA256_ARM64"; else expected="$FLUI_HELM_SHA256_AMD64"; fi
    archive="/tmp/helm-${FLUI_HELM_VERSION}-linux-${arch}.tar.gz"
    fetch_verified "https://get.helm.sh/helm-${FLUI_HELM_VERSION}-linux-${arch}.tar.gz" "$archive" "$expected" || return 1
    tar -xzf "$archive" -C /tmp "linux-${arch}/helm" || return 1
    install -m 0755 "/tmp/linux-${arch}/helm" /usr/local/bin/helm
    rm -rf "$archive" "/tmp/linux-${arch}"
    log "✅ Helm ${FLUI_HELM_VERSION} installed"
}
