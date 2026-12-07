---
name: "Forgejo"
category: "🛠️ Infra & GitOps"
purpose: "Self-hosted Git Forge & CI"
description: "Lightweight Git forge with pull requests, issues, a container registry and Forgejo Actions CI. Backed by the cluster Postgres instead of SQLite, with two stateless runners on the worker node that execute CI jobs on its Docker daemon."
icon: "🔨"
namespace: "git"
external_port: "8900"
domain: "forgejo.home.ijlalahmad.dev"
components:
  - deployment
  - service
  - ingress
  - pvc
  - sealedsecret
  - configmap
features:
  - "Pull requests, issues, wikis, releases"
  - "Forgejo Actions CI (GitHub Actions-compatible workflows)"
  - "Built-in container / package registry"
  - "SSH clone over a dedicated LoadBalancer port"
  - "Postgres-backed for real concurrency"
  - "Two CI runners: GitHub-like large (ubuntu-latest) and small (ubuntu-slim)"
resource_usage: "~400MB RAM"
---

# Forgejo — Git Forge & CI

The cluster's own GitHub. Repos, issues, PRs, releases and a container registry, plus **Forgejo Actions** for CI. Unlike the Docker-stack Gitea, this deployment uses the shared **Postgres** in the `databases` namespace rather than SQLite, so concurrent CI jobs and web traffic don't lock the database.

CI runs on **two runner Deployments** scheduled on the worker node (`homelab/role=worker`). They talk to that node's Docker daemon via a mounted socket, so job containers are siblings of k3s — no DinD, no privileged pods.

## Features

- **Full forge**: pull requests, issues, labels, milestones, wikis, releases
- **Forgejo Actions** — GitHub Actions-compatible workflow syntax
- **Package registry** enabled (`FORGEJO__packages__ENABLED=true`) — OCI images, npm, PyPI, …
- **SSH clone** on port `2222` alongside HTTPS
- **Postgres backend** — `postgres.databases.svc.cluster.local:5432`, database `forgejo`, user `forgejo_user`
- **GitHub-like CI** via `catthehacker/ubuntu:full-*` images, a filesystem copy of GitHub's hosted runners

## Kubernetes Architecture

| Resource | Type | Purpose |
|----------|------|---------|
| `forgejo` | Deployment | Forgejo server, `Recreate` strategy (single writer) |
| `forgejo` | Service (LoadBalancer) | Web on `8900`, SSH on `2222` |
| `forgejo` | IngressRoute | Hosts `forgejo.home.ijlalahmad.dev` on `websecure` |
| `forgejo-data-pvc` | PV + PVC (20Gi) | Repos, LFS, avatars, config — `Retain` |
| `forgejo-secret` | SealedSecret | DB password, `SECRET_KEY`, `INTERNAL_TOKEN` |
| `forgejo-runner-large` | Deployment | GitHub-like runner: `ubuntu-latest`, `ubuntu-24.04`, `ubuntu-22.04` |
| `forgejo-runner-small` | Deployment | Light runner for quick jobs: `ubuntu-slim` |
| `forgejo-runner-config` | ConfigMap | One `config.yml` per runner (labels, capacity, job limits) |
| `forgejo-runner-secret` | SealedSecret | One 40-hex registration secret per runner |

Storage is a `Retain` hostPath PV at `/home/homelab/k3s-volumes/apps/forgejo`.

## Prerequisites

- **Postgres running** in the `databases` namespace with a `forgejo` database and `forgejo_user` role:
  ```bash
  cd k3s/scripts
  ./db-user.sh postgres create forgejo_user 'SecurePass123!' forgejo
  ```
- Generate the server secrets before sealing:
  ```bash
  openssl rand -hex 32   # → FORGEJO_SECRET_KEY
  openssl rand -hex 32   # → FORGEJO_INTERNAL_TOKEN
  ```
  Put these (plus `FORGEJO_DB_PASSWORD`) in `secret.yaml`, then `./setup.sh seal`.

## Quick Start

```bash
cd k3s/apps/forgejo
./setup.sh deploy
./setup.sh status
```

Open `https://forgejo.home.ijlalahmad.dev` (or `http://<node-ip>:8900`) and create the admin account.

**Immediately after first login**, close registration — either in the UI (*Site Admin → Management → Disable self-registration*) or by setting `FORGEJO__service__DISABLE_REGISTRATION=true` in `deployment.yaml` and redeploying.

Clone URLs:

```bash
git clone https://forgejo.home.ijlalahmad.dev/<user>/<repo>.git
git clone ssh://git@forgejo.home.ijlalahmad.dev:2222/<user>/<repo>.git
```

## CI runners

| Runner | `runs-on:` | Image | Per job | Jobs at once |
|--------|-----------|-------|---------|--------------|
| `large` | `ubuntu-latest`, `ubuntu-24.04`, `ubuntu-22.04` | `catthehacker/ubuntu:full-*` (~19 GB compressed) | 4 CPUs, 5 GB, Docker socket | 2 |
| `small` | `ubuntu-slim` | `catthehacker/ubuntu:act-24.04` | 1 CPU, 1 GB, no Docker | 3 |

The runners are registered instance-wide, so every user and organisation can use them. They keep no state: Forgejo is told about each runner once, and the runner rebuilds its `.runner` file from the same secret at every start.

Prerequisite: the node labelled `homelab/role=worker` runs Docker, with the `docker` group at GID 988.

To register a runner (or rotate its secret):

```bash
openssl rand -hex 20 > large.secret       # 40 hex chars; repeat for small
kubectl -n git exec -i deploy/forgejo -- \
  su git -c "forgejo forgejo-cli actions register --name large --scope '' --secret-stdin -" < large.secret
kubectl create secret generic forgejo-runner-secret -n git \
  --from-file=LARGE_RUNNER_SECRET=large.secret --from-file=SMALL_RUNNER_SECRET=small.secret \
  --dry-run=client -o yaml | kubeseal --format yaml > runner-sealedsecret.yaml
```

Registering again with the same secret updates the existing runner instead of adding a new one.

### Runner design notes

- `FORGEJO_INSTANCE_URL` is the in-cluster Service URL (`http://forgejo.git.svc.cluster.local:8900`). Job containers are spawned on the node's Docker, outside k3s, so `runner-configmap.yaml` passes `--dns=10.43.0.10` to give them CoreDNS; without it they can't resolve the Service name.
- `supplementalGroups: [988]` grants access to the node's `docker` group for `/var/run/docker.sock`.
- `network: ""` gives each job its own Docker network, so `services:` containers resolve by name as on GitHub.
- The `large` runner mounts the Docker socket into jobs (`docker_host: automount`). That makes a job root on the worker node, so only use it for code you trust.
- `actions/cache` works through each runner's built-in cache server. The cache lives in the pod's `emptyDir` and is lost when the pod restarts.
- `FORGEJO__actions__DEFAULT_ACTIONS_URL=https://github.com` — `data.forgejo.org` only mirrors a subset of actions.

## Manifests

| File | What's inside |
|------|---------------|
| `deployment.yaml` | Forgejo server, Postgres + server + security env, health probes |
| `service.yaml` | LoadBalancer — web `8900`, SSH `2222` |
| `ingress.yaml` | Traefik IngressRoute on `websecure` with wildcard TLS |
| `pvc.yaml` | `Retain` hostPath PV + 20Gi PVC for `/data` |
| `sealedsecret.yaml` | Sealed DB password, secret key, internal token |
| `runner-deployment.yaml` | `large` and `small` runners on the worker node, node Docker socket |
| `runner-configmap.yaml` | Per-runner `config.yml` — labels, capacity, timeouts, job container limits |
| `runner-sealedsecret.yaml` | Sealed per-runner registration secrets |

## Management Commands

```bash
./setup.sh deploy
./setup.sh status
./setup.sh logs                # stream server logs
./setup.sh shell               # sh inside the pod
./setup.sh restart
./setup.sh pvc                 # PV/PVC status + host paths
./setup.sh seal                # secret.yaml → sealedsecret.yaml
./setup.sh argocd-status       # ArgoCD sync/health
./setup.sh diff                # drift between cluster and git
./setup.sh teardown            # remove resources (PVCs kept)
./setup.sh teardown --purge    # ALSO deletes PVCs/PVs — destroys all repos
```

## Troubleshooting

- **Pod `CrashLoopBackOff` on first deploy** → Postgres unreachable or the `forgejo` database / `forgejo_user` role doesn't exist yet. Create them with `db-user.sh`, then `./setup.sh restart`.
- **`liveness probe failed` during heavy CI** → expected headroom is already generous (15s timeout × 5 failures = 5 minutes). If it still fires, lower runner `capacity` or the job container CPU cap.
- **Jobs can't resolve `*.svc.cluster.local` while pods can** → on a multi-node cluster, VXLAN checksum offload corrupts SNATed traffic from Docker containers to a ClusterIP on another node. Disable it on each node: `ethtool -K flannel.1 tx-checksum-ip-generic off` (persist with a udev rule, since k3s recreates `flannel.1`).
- **Runner offline in the UI** → its secret in `forgejo-runner-secret` doesn't match the one registered in Forgejo. Re-run the register command with the sealed secret, or rotate both.
- **`git push` over SSH refused** → confirm the LoadBalancer is publishing `2222`: `kubectl get svc forgejo -n git`.
- **Registry pushes rejected** → tag against the external host, e.g. `forgejo.home.ijlalahmad.dev/<user>/<image>:<tag>`.

## Links

- [Forgejo Docs](https://forgejo.org/docs/latest/)
- [Forgejo Actions](https://forgejo.org/docs/latest/user/actions/)
- [Runner configuration reference](https://forgejo.org/docs/latest/admin/actions/)
- [Config cheat sheet (`FORGEJO__section__KEY`)](https://forgejo.org/docs/latest/admin/config-cheat-sheet/)
