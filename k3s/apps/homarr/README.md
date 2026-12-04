---
name: "Homarr"
category: "🏡 Dashboards"
purpose: "Modern Service Dashboard"
description: "Drag-and-drop, GUI-first dashboard with widgets for Pi-hole, Jellyfin, qBittorrent, Docker, calendars and more. Configured entirely from its UI; state persisted on a PVC."
icon: "🏡"
namespace: "dashboard-network"
external_port: "8100"
domain: "homarr.home.ijlalahmad.dev"
components:
  - deployment
  - service
  - ingress
  - sealedsecret
  - pvc
  - rbac
features:
  - "Drag-and-drop tile editor"
  - "Live integrations with cluster services"
  - "Multiple dashboards & themes"
  - "Persistent state on PVC"
  - "Manages the node's Docker containers"
  - "Read-only Kubernetes cluster view"
  - "Encrypted app credentials via SealedSecret"
resource_usage: "~200MB RAM"
---

# Homarr — Service Dashboard

A polished, GUI-first dashboard. Where [Homepage](../homepage/) is YAML-driven and GitOps-friendly, **Homarr is for users who prefer to drag, drop and configure tiles in a browser**. Both run side-by-side; pick the one that suits the audience.

## Features

- **Drag-and-drop** tiles, no YAML required
- **Live widgets** for downloaders, media servers, DNS and more
- **Multiple dashboards** with separate layouts and themes
- **Persistent state** — tile positions, icons and credentials live on a PVC
- **Encrypted secrets** — app tokens / passwords stored in a SealedSecret

## Kubernetes Architecture

| Resource | Type | Purpose |
|----------|------|---------|
| `homarr` | Deployment | Single replica |
| `homarr` | Service (LoadBalancer) | Web UI on port `8100` |
| `homarr` | Ingress | Hosts `homarr.home.ijlalahmad.dev` |
| `homarr-secret` | SealedSecret → Secret | `SECRET_ENCRYPTION_KEY` (encrypts integration credentials in the DB) |
| `homarr-appdata` | PV + PVC (hostPath) | `/appdata`: SQLite DB, Redis dump, trusted certificates |
| `docker-sock` | hostPath volume | Node's `/var/run/docker.sock`, for Homarr's Docker page |
| `homarr` | ServiceAccount + ClusterRole | Read-only cluster view for Homarr's Kubernetes page |

## Prerequisites

- Sealed Secrets controller running
- Docker installed on the node (Homarr manages containers run outside the cluster, e.g. while trying an app before promoting it to k3s)

> ⚠️ **The Docker socket is root-equivalent on the node.** Anyone who can log in to Homarr as an admin can start privileged containers on the host. Keep Homarr behind the internal domain and don't enable public sign-up.
>
> The Kubernetes page is read-only, but its ClusterRole includes `list secrets` (the cluster overview fails without it), which exposes every Secret's contents to the pod.

## Quick Start

```bash
cd k3s/apps/homarr
./setup.sh deploy
./setup.sh status
```

Open `https://homarr.home.ijlalahmad.dev` (or `http://<node-ip>:8100`) and complete the onboarding wizard.

## Manifests

| File | What's inside |
|------|---------------|
| `deployment.yaml` | homarr container: PVC at `/appdata`, Docker socket, secret as env, `BASE_URL` |
| `service.yaml` | LoadBalancer Service on TCP `8100` |
| `ingress.yaml` | Traefik IngressRoute for `homarr.home.ijlalahmad.dev` |
| `sealedsecret.yaml` | `SECRET_ENCRYPTION_KEY` |
| `pvc.yaml` | hostPath PV + PVC for `/appdata` |
| `rbac.yaml` | ServiceAccount, read-only `homarr-cluster-view` ClusterRole + binding |

## Configuration

Everything is configured from the UI. Notable env vars in `deployment.yaml`:

| Variable | Value | Why |
|----------|-------|-----|
| `BASE_URL` | `https://homarr.home.ijlalahmad.dev` | Public HTTPS origin; needed for secure cookies behind Traefik's TLS |
| `DB_URL` | `/appdata/db/db.sqlite` | SQLite on the PVC |
| `AUTH_PROVIDERS` | `credentials` | Local users; add `oidc` / `ldap` later if needed |
| `ENABLE_KUBERNETES` | `true` | Kubernetes page, using the pod's ServiceAccount token (no kubeconfig needed) |

See the [environment variable reference](https://homarr.dev/docs/advanced/environment-variables) for the rest.

## Upgrading

Major upgrades migrate the database in place and can't be rolled back by switching the image tag. Back up `/appdata` (with the pod stopped) before bumping a major version.

## Secret Workflow

```bash
kubectl create secret generic homarr-secret \
  --namespace dashboard-network \
  --from-literal=SECRET_ENCRYPTION_KEY=$(openssl rand -hex 32) \
  --dry-run=client -o yaml > secret.yaml

./setup.sh seal
```

> ⚠️ **Rotating `SECRET_ENCRYPTION_KEY` invalidates existing integration credentials.** Re-enter them in the UI afterwards.

## Management Commands

```bash
./setup.sh deploy
./setup.sh status
./setup.sh logs
./setup.sh shell
./setup.sh restart
./setup.sh disable    # replicas 0 in git
./setup.sh teardown   # PVC retained
```

## Troubleshooting

- **Blank page after deploy** → wait ~30s on first start; database migrations run at startup
- **Logged out immediately / login loops** → `BASE_URL` doesn't match the URL in the browser
- **Integrations show "unauthorized"** → encryption key mismatch; re-enter the credentials in the UI
- **Docker page empty or erroring** → socket missing on the node (`ls -la /var/run/docker.sock`) or Docker not running
- **Can't upload icons** → PVC full or read-only mount; check `kubectl describe pvc homarr-appdata -n dashboard-network`
- **EXTERNAL-IP `<pending>`** → port collision; change `EXTERNAL_PORT` in `setup.sh`

## Links

- [Homarr Docs](https://homarr.dev/)
- [Available widgets](https://homarr.dev/docs/widgets/)
- [Integrations reference](https://homarr.dev/docs/integrations/)
