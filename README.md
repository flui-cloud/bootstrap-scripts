# Flui Bootstrap

Bootstrap scripts and Kubernetes manifests for Flui.cloud infrastructure provisioning.

## Overview

This repository contains the initialization scripts and manifests used by Flui.cloud to provision and configure cloud infrastructure. Scripts are downloaded and executed during server creation via cloud-init.

## Repository Structure

```
.
├── scripts/          # Server initialization scripts
├── modules/          # Shared script modules
├── manifests/        # Kubernetes manifests
│   └── observability/  # Full observability stack
└── docs/             # Additional documentation
```

## Scripts

### `scripts/flui-init.sh`
Base initialization script that sets up:
- System updates and essential packages
- Monitoring agents (node_exporter, Vector)
- SSH Certificate Authority enrollment
- Security hardening

### `scripts/k3s-master-init.sh`
K3s master node initialization that:
- Downloads and executes flui-init.sh
- Installs K3s in server mode
- Deploys the observability stack
- Configures health monitoring endpoint
- Sets up kubeconfig and kubectl

### `scripts/k3s-worker-init.sh`
K3s worker node initialization that:
- Downloads and executes flui-init.sh
- Installs K3s in agent mode
- Joins the cluster using the master node IP and token

## Modules

### `modules/vector.sh`
Configures Vector as the unified log collector for both host and Kubernetes pod logs. See [docs/LOGGING_PATTERNS.md](docs/LOGGING_PATTERNS.md) for details.

### `modules/monitoring.sh`
Sets up Prometheus node_exporter and related monitoring agents.

### `modules/cert-manager.sh`
Installs cert-manager and the DNS-01 webhooks. A platform update runs the same functions on the master of an existing cluster.

### `modules/name-servers.sh`
Chooses who a server and its applications ask when they look up a name: `HOST_DNS_SERVERS` (up to three addresses, Quad9 and Cloudflare when unset), or the provider's own with `PIN_HOST_DNS=false`.

### `modules/node-exporter.sh`
Installs and configures the Prometheus node exporter.

## Observability Stack

Deployed via manifests in `manifests/control/`:

| Manifest | Component |
|---|---|
| `00-secrets.yaml` | Secrets |
| `00a-traefik-config.yaml` | Traefik ingress config |
| `01-namespace.yaml` | Namespace |
| `02-postgres.yaml` | PostgreSQL |
| `03-redis.yaml` | Redis |
| `04-vmagent-config.yaml` | Metrics collector configuration |
| `04a-kube-state-metrics.yaml` | Kube state metrics |
| `04b-vmagent.yaml` | Metrics collector (vmagent) |
| `04c-vmalert.yaml` | Alert and recording rules |
| `04d-alertmanager.yaml` | Alertmanager |
| `05-vmsingle.yaml` | Metrics store (VictoriaMetrics), on a node-local volume |
| `06-loki.yaml` | Loki (log storage) |
| `09-flui-api.yaml` | Flui API |
| `10-flui-web.yaml` | Flui Web |
| `11-zitadel.yaml` | Zitadel (authentication) |
| `12-flui-web-config.yaml` | Flui Web configuration |

## Usage

These scripts are automatically downloaded and executed by Flui.cloud during infrastructure provisioning. They are not meant to be run manually.

### Environment Variables

The scripts expect various environment variables to be set (see individual scripts for details):
- `INSTANCE_ID`, `INSTANCE_NAME`, `CLOUD_PROVIDER`
- `CLUSTER_ID`, `CLUSTER_NAME`, `K3S_TOKEN`
- `K3S_AGENT_TOKEN` (optional): the token workers join with, when it is not `K3S_TOKEN`
- `POSTGRES_PASSWORD`, `REDIS_PASSWORD`
- `ZITADEL_MASTER_KEY`
- `INSTALL_FLUI_DNS_WEBHOOK` (optional, default `false`): with `true` a new master also installs Flui's own DNS-01 webhook, beside those of the DNS providers. Flui sets it for the cluster named in its own `FLUI_DNS_WEBHOOK_CLUSTER`. A platform update never adds the webhook, and keeps it up to date where it is

### Custom Base URL

You can override the scripts download URL by setting:
```bash
export SCRIPTS_BASE_URL="https://your-custom-url.com/scripts"
```

## Development

### Testing Changes

Before committing changes, validate bash syntax:
```bash
bash -n scripts/flui-init.sh
bash -n scripts/k3s-master-init.sh
bash -n scripts/k3s-worker-init.sh
```

### Branching

- `master` branch: Production-ready scripts
- `feature/*` branches: New features and fixes — merge into master via pull request
- Tags: Use semantic versioning (v1.0.0, v1.1.0, etc.)

## Security

These scripts run with root privileges during server initialization. Always review changes carefully before merging to master.

## License

Copyright © 2026 Dawit Abate Woldeamanuel

This project is licensed under the GNU General Public License v3.0 — see the [LICENSE](LICENSE) file for details.
