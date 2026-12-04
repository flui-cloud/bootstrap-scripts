#!/bin/bash
# cert-manager and the DNS-01 webhooks of the DNS providers Flui supports.
#
# A new master installs them while it is built, and Flui's platform update runs
# the same functions on the masters of existing clusters to bring them to the
# versions of the release, so both paths install exactly the same thing. Every
# step is idempotent: `kubectl apply` and `helm upgrade --install` leave a
# component that is already at the target as it is.
#
# Needs `fetch_verified` and `install_helm_verified` from verified-download.sh.

if ! type log &>/dev/null; then
    log() { echo "[$(date +'%H:%M:%S')] $1"; }
fi
if ! type warn &>/dev/null; then
    warn() { echo "[$(date +'%H:%M:%S')] WARNING: $1"; }
fi

export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

CERT_MANAGER_VERSION="${CERT_MANAGER_VERSION:-v1.21.3}"

# cert-manager supports upgrading one minor version at a time, at the latest
# patch of each, so a cluster on an older minor passes through these on its way
# to CERT_MANAGER_VERSION, each checked and pinned like the target. They run
# only while the upgrade lasts; the release lists the images of the target.
# Each line: version, manifest sha256, then the digests of the controller,
# cainjector, webhook and acmesolver images.
CERT_MANAGER_PATH="
v1.18.6 cb5088f8c9324fd5d934722f8ad411be03d04f55a887f85b7849ab423b80b28e sha256:6e5c14c077b98bd68c856d204e52b6066c4600ebdb1367ad323c356f21af3924 sha256:fca4653092651e1c41605ef470330de64e0c2fa9d07568c91118ecbc2eb73a04 sha256:141302a189f6ba688eae6ba3e47fa05743fc27cdb90112cbc8531b89e8db8a9b sha256:311e4f467bc2d395be893062df333f7bfa56d9926071de4b1a7a776cdadf8db1
v1.19.6 bbd1ed197d2fb863db2865c1364a1ef35ba8be8908bc948f750d183ffd248fcc sha256:c6a328f6095a02731e943c95d5e61bdc3b87373cc9fbd915f73d8615cda766f9 sha256:f7ce571e372f28229cab2e07c803e2dc0b37c5642818a097ab42a19af182a329 sha256:c4b7103d6c1edb196ee448660835b9a5d0fb3f9064019d881fd56e94859df288 sha256:a43400e59456cd55b0b327cc38bb3ff0a55d5e6011f0301ec9c82c800285da0c
v1.20.5 f015cc08b45072695fd63ea4e0382953cd87f95fc4a837c7c8a9810c0bd7366e sha256:62df7490e10bc668edc34d4083a5439b4b684073eb78ddadf58cf35e655d8298 sha256:d08d2695ad3714ba42a04c07f3a15fef6e1accd02716a5ac66ba1fa8f99afca6 sha256:85367b4b5a6662e5a05c0f2465815e2dd9e4eb1957a2123be2b20f9de5135252 sha256:ad8df9de893f0200eec00f288550ddd82b99f84aa4085b8dc0339758bb119fac
"

cert_manager_minor() {
    echo "$1" | sed -nE 's/^v?1\.([0-9]+)\..*/\1/p'
}

# The kubectl K3s ships, the one of the server's own version. A master built
# before Flui linked /usr/local/bin/kubectl may carry another one, or none.
cm_kubectl() {
    if command -v k3s >/dev/null 2>&1; then
        k3s kubectl "$@"
    else
        kubectl "$@"
    fi
}

# The installed version, empty when cert-manager is not installed. Fails when
# it cannot be read: guessing "not installed" there would apply the target
# straight over an older minor.
cert_manager_running_version() {
    local image
    if ! image=$(cm_kubectl -n cert-manager get deployment cert-manager \
        -o jsonpath='{.spec.template.spec.containers[0].image}' 2>&1); then
        echo "$image" | grep -q 'NotFound' && return 0
        return 1
    fi
    echo "$image" | sed -nE 's/^[^@]*:(v[0-9]+\.[0-9]+\.[0-9]+)(@.*)?$/\1/p'
}

# The target's digests are written out, not read from CERT_MANAGER_PATH, so
# the release index finds the images every cluster of the release runs.
cert_manager_pin_target() {
    sed -i \
        -e 's#quay.io/jetstack/cert-manager-controller:v1.21.3#&@sha256:9f4f96a33c7774cef24466fcd85031997531a03a8d117f151126baa8d1290dcc#' \
        -e 's#quay.io/jetstack/cert-manager-cainjector:v1.21.3#&@sha256:083d0e906f8eb44e255fe4ff817ae54e49f9ed82e22f1011bb4e9e4f4b8a641f#' \
        -e 's#quay.io/jetstack/cert-manager-webhook:v1.21.3#&@sha256:055ac8e9de6a0ba6763794838fe38944acc650f68ebe1b01dd8be079e580f458#' \
        -e 's#quay.io/jetstack/cert-manager-acmesolver:v1.21.3#&@sha256:c8c1225bb2fe8ab37a330b77f0d8c2ee6a41210fcb54fc07ca606ab9a022b8b7#' \
        "$1"
}

# Pin ACME self-check resolvers to public DNS. The node's resolvers (often the
# hosting provider's, especially on BYOS) can negative-cache a just-created
# record for the zone's SOA minimum (1h on Hetzner DNS) and stall every
# HTTP-01/DNS-01 challenge on freshly created endpoints. They go into the
# manifest itself: `kubectl apply` replaces a list of arguments whole, so
# arguments patched in afterwards would be dropped by the next upgrade.
cert_manager_add_resolver_args() {
    awk -v ns="$ACME_SELFCHECK_NAMESERVERS" '
        { print }
        /^ *- --acme-http01-solver-image=/ {
            match($0, /^ */); pad = substr($0, 1, RLENGTH)
            print pad "- --dns01-recursive-nameservers=" ns
            print pad "- --dns01-recursive-nameservers-only"
            print pad "- --acme-http01-solver-nameservers=" ns
        }' "$1" > "$1.args" && mv "$1.args" "$1"
}

# Applies one cert-manager release and waits for it to roll out.
# Returns 1 when the manifest could not be applied, 2 when a deployment did not
# finish rolling out in time.
apply_cert_manager_release() {
    local version="$1" sha="${2:-}" controller="${3:-}" cainjector="${4:-}" webhook="${5:-}" acmesolver="${6:-}"
    local manifest=/tmp/cert-manager-${version}.yaml
    log "→ Applying cert-manager ${version}..."
    if ! fetch_verified "https://github.com/cert-manager/cert-manager/releases/download/${version}/cert-manager.yaml" \
        "$manifest" "$sha"; then
        warn "cert-manager ${version} could not be downloaded and verified"
        return 1
    fi
    if [ "$version" = "v1.21.3" ]; then
        cert_manager_pin_target "$manifest"
    elif [ -n "$controller" ]; then
        sed -i \
            -e "s#quay.io/jetstack/cert-manager-controller:${version}#&@${controller}#" \
            -e "s#quay.io/jetstack/cert-manager-cainjector:${version}#&@${cainjector}#" \
            -e "s#quay.io/jetstack/cert-manager-webhook:${version}#&@${webhook}#" \
            -e "s#quay.io/jetstack/cert-manager-acmesolver:${version}#&@${acmesolver}#" \
            "$manifest"
    fi
    cert_manager_add_resolver_args "$manifest"
    if ! cm_kubectl apply -f "$manifest"; then
        warn "cert-manager ${version} could not be applied"
        rm -f "$manifest"
        return 1
    fi
    rm -f "$manifest"

    local d failed=0
    for d in cert-manager cert-manager-webhook cert-manager-cainjector; do
        if cm_kubectl -n cert-manager rollout status "deployment/$d" --timeout=180s >/dev/null 2>&1; then
            log "✅ $d ${version} is ready"
        else
            warn "$d did not finish rolling out ${version} within 180s"
            failed=2
        fi
    done
    return $failed
}

# Returns 1 when a manifest could not be applied, 2 when it was applied but a
# deployment did not become available in time.
install_cert_manager() {
    log ""
    log "=========================================="
    log "Installing cert-manager"
    log "=========================================="

    log "cert-manager version: $CERT_MANAGER_VERSION"
    ACME_SELFCHECK_NAMESERVERS="${ACME_SELFCHECK_NAMESERVERS:-1.1.1.1:53,8.8.8.8:53}"

    # The manifest runs with cluster-admin rights, so it is checked before it is
    # applied and its images are fixed by digest. Another version needs its own
    # CERT_MANAGER_SHA256 and is applied with the images its manifest names.
    if [ "$CERT_MANAGER_VERSION" = "v1.21.3" ]; then
        CERT_MANAGER_SHA256="${CERT_MANAGER_SHA256:-c04a51295adda2b1a775146751f973e787190778c7f35180861d9678876e5c74}"
    fi

    local running target_minor running_minor
    if ! running=$(cert_manager_running_version); then
        warn "The installed cert-manager could not be read, so nothing was applied"
        return 1
    fi
    target_minor=$(cert_manager_minor "$CERT_MANAGER_VERSION")
    running_minor=$(cert_manager_minor "$running")
    if [ -n "$running" ]; then
        log "cert-manager ${running} is installed"
    elif cm_kubectl -n cert-manager get deployment cert-manager >/dev/null 2>&1; then
        warn "The installed cert-manager runs an image whose version cannot be told, so nothing was applied"
        return 1
    fi
    if [ -n "$running_minor" ] && [ -n "$target_minor" ]; then
        if [ "$running_minor" -gt "$target_minor" ]; then
            warn "cert-manager ${running} is newer than ${CERT_MANAGER_VERSION} and is left as it is"
            return 0
        fi
        local line version sha controller cainjector webhook acmesolver minor
        while IFS= read -r line <&3; do
            [ -n "$line" ] || continue
            read -r version sha controller cainjector webhook acmesolver <<< "$line"
            minor=$(cert_manager_minor "$version")
            if [ "$minor" -gt "$running_minor" ] && [ "$minor" -lt "$target_minor" ]; then
                apply_cert_manager_release "$version" "$sha" "$controller" "$cainjector" "$webhook" "$acmesolver" || return $?
            fi
        done 3<<< "$CERT_MANAGER_PATH"
    fi

    apply_cert_manager_release "$CERT_MANAGER_VERSION" "${CERT_MANAGER_SHA256:-}" || return $?

    if cm_kubectl -n cert-manager get deployment cert-manager -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q 'dns01-recursive-nameservers'; then
        log "✅ ACME self-check resolvers pinned to ${ACME_SELFCHECK_NAMESERVERS}"
    else
        warn "The ACME self-check resolvers are not set — challenges will use the node's resolvers"
    fi

    # Dropped from the manifest in 1.19 (renamed) and 1.21. `kubectl apply`
    # leaves behind what a newer manifest no longer names, and these still let
    # the controller create service account tokens.
    if [ "${target_minor:-0}" -ge 21 ]; then
        cm_kubectl -n cert-manager delete rolebinding cert-manager-cert-manager-tokenrequest --ignore-not-found
        cm_kubectl -n cert-manager delete rolebinding cert-manager-tokenrequest --ignore-not-found
        cm_kubectl -n cert-manager delete role cert-manager-tokenrequest --ignore-not-found
    fi

    log "✅ cert-manager installation completed"
}

# Installed with cert-manager regardless of CLOUD_PROVIDER: the webhook
# solves DNS-01 for zones hosted on Hetzner DNS, and the zone's DNS
# provider is independent of the compute provider (e.g. a BYOS or
# Scaleway cluster using a Hetzner-managed zone for wildcard certs).
install_hetzner_dns_webhook() {
    if [ "${INSTALL_HETZNER_DNS_WEBHOOK:-true}" != "true" ]; then
        log "Skipping cert-manager-webhook-hetzner (INSTALL_HETZNER_DNS_WEBHOOK=false)"
        return 0
    fi
    log ""
    log "=========================================="
    log "Installing cert-manager-webhook-hetzner"
    log "=========================================="

    HETZNER_WEBHOOK_VERSION="${HETZNER_WEBHOOK_VERSION:-0.9.1}"
    HETZNER_WEBHOOK_IMAGE="${HETZNER_WEBHOOK_IMAGE:-docker.io/hetzner/cert-manager-webhook-hetzner:v0.9.1@sha256:54e69f39a67ff7950ab84d08d14d4caa70f9a2b80834b993a416ef48f4b66359}"
    log "cert-manager-webhook-hetzner version: $HETZNER_WEBHOOK_VERSION"

    install_helm_verified || warn "Helm could not be installed and verified"

    if helm repo list 2>/dev/null | grep -q hcloud; then
        helm repo update hcloud
    else
        helm repo add hcloud https://charts.hetzner.cloud
        helm repo update hcloud
    fi

    if helm upgrade --install cert-manager-webhook-hetzner \
        hcloud/cert-manager-webhook-hetzner \
        --namespace cert-manager \
        --version "${HETZNER_WEBHOOK_VERSION}" \
        --set image.repository="${HETZNER_WEBHOOK_IMAGE%%:*}" \
        --set image.tag="${HETZNER_WEBHOOK_IMAGE#*:}" \
        --wait \
        --timeout 120s; then

        log "✅ cert-manager-webhook-hetzner installed"
    else
        warn "cert-manager-webhook-hetzner installation failed — DNS-01 wildcard certificates will not work"
        return 1
    fi
}

# A cluster can hold zones from several DNS providers at once, and the
# wildcard ClusterIssuer carries one dns01 solver per provider. Each solver
# needs its own webhook API group installed (acme.scaleway.com here), or
# its challenges stall.
install_scaleway_dns_webhook() {
    if [ "${INSTALL_SCALEWAY_DNS_WEBHOOK:-true}" != "true" ]; then
        log "Skipping scaleway-certmanager-webhook (INSTALL_SCALEWAY_DNS_WEBHOOK=false)"
        return 0
    fi
    log ""
    log "=========================================="
    log "Installing scaleway-certmanager-webhook"
    log "=========================================="

    SCALEWAY_WEBHOOK_VERSION="${SCALEWAY_WEBHOOK_VERSION:-0.4.3}"
    SCALEWAY_WEBHOOK_IMAGE="${SCALEWAY_WEBHOOK_IMAGE:-docker.io/scaleway/cert-manager-webhook-scaleway:v0.1.3@sha256:6d94c970e710e742b7d7d81e0c069800a5e16cf6d7a298a7cb51136db40561bc}"
    log "scaleway-certmanager-webhook version: $SCALEWAY_WEBHOOK_VERSION"

    install_helm_verified || warn "Helm could not be installed and verified"

    if helm repo list 2>/dev/null | grep -q scaleway; then
        helm repo update scaleway
    else
        helm repo add scaleway https://helm.scw.cloud/
        helm repo update scaleway
    fi

    if helm upgrade --install scaleway-certmanager-webhook \
        scaleway/scaleway-certmanager-webhook \
        --namespace cert-manager \
        --version "${SCALEWAY_WEBHOOK_VERSION}" \
        --set image.repository="${SCALEWAY_WEBHOOK_IMAGE%%:*}" \
        --set image.tag="${SCALEWAY_WEBHOOK_IMAGE#*:}" \
        --wait \
        --timeout 120s; then

        log "✅ scaleway-certmanager-webhook installed"
    else
        warn "scaleway-certmanager-webhook installation failed — DNS-01 wildcard certificates for Scaleway-hosted zones will not work"
        return 1
    fi
}

# Non-zero when any part did not install. The webhooks are left alone when
# cert-manager itself could not be applied, since they register with it.
install_certificate_stack() {
    local failed=0
    install_cert_manager
    case $? in
        0) ;;
        1) return 1 ;;
        *) failed=1 ;;
    esac
    install_hetzner_dns_webhook || failed=1
    install_scaleway_dns_webhook || failed=1
    return $failed
}
