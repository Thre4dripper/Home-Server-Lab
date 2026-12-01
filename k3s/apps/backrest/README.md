---
name: "Backrest"
category: "📊 Monitoring & Stats"
purpose: "Backup Manager UI (Restic)"
description: "Web UI for managing Restic backups of all k3s volumes, databases, and app state. Backs up to a local restic repo on an NFS share and to S3, plus the Immich library to S3."
icon: "🗄️"
namespace: "monitoring"
external_port: "9898"
domain: "backrest.home.ijlalahmad.dev"
components:
  - deployment
  - service
  - ingress
  - rbac
  - pvc
features:
  - "Restic bundled with the image — no separate install"
  - "Snapshot browser and point-in-time restore"
  - "Pre-backup hooks for MongoDB and PostgreSQL logical dumps plus Vaultwarden and FileBrowser SQLite snapshots"
  - "Multi-repo: local NFS-backed repo + S3, and a separate S3 repo for the Immich library"
  - "Retention policy enforcement (hourly / daily / weekly / monthly)"
  - "kubectl exec RBAC for in-cluster DB dumps"
resource_usage: "~128MB RAM"
---

# Backrest — Backup Manager

Web UI for [Restic](https://restic.net/) that manages all cluster backups. Backrest ships Restic internally — no separate binary needed. Even if Backrest itself is unavailable, the underlying Restic repo on the NFS share is accessible directly via the `restic` CLI.

## Architecture

| Resource | Type | Purpose |
|---|---|---|
| `backrest` | Deployment | Backrest + Restic container |
| `backrest` | Service (ClusterIP) | Web UI on port `9898` |
| `backrest` | IngressRoute | `backrest.home.ijlalahmad.dev` |
| `backrest` | ServiceAccount | Identity for kubectl exec hooks |
| `backrest-db-exec` | ClusterRole | `pods/exec` on database pods |
| `backrest-data` | PVC | Backrest config + DB dump staging at `/home/homelab/k3s-volumes/apps/backrest` |
| `backrest-repo` | PVC (NFS) | Local restic repo |
| `backrest-immich` | PVC (NFS, read-only) | Immich library, backup source |

### Volume mounts

| Container path | Host path | Mode |
|---|---|---|
| `/data` | `/home/homelab/k3s-volumes/apps/backrest` (PVC) | RW — config + staging |
| `/k3s-volumes` | `/home/homelab/k3s-volumes` | RO — backup source |
| `/restic-repo` | NFS share (`backrest-repo`) | RW — restic repo (the share *is* the repo) |
| `/immich-data` | Immich's NFS share (`backrest-immich`) | RO — Immich library, backup source |
| `/usr/local/bin/kubectl` | `/usr/local/bin/kubectl` | RO — for hook scripts |

## What Gets Backed Up

Three plans, all daily at 03:00 IST:

| Plan | Repo | Source |
|---|---|---|
| `homelab-plan` | `pendrive-repo` (NFS share at `/restic-repo`) | `/k3s-volumes` + DB dumps |
| `s3-plan` | `s3-repo` (S3, off-site) | Same as `homelab-plan` |
| `immich-plan` | `immich-repo` (S3, off-site) | Immich library (`/immich-data`), minus regenerable thumbnails and encoded video |

What the two volume plans capture:

| Source | Method | Notes |
|---|---|---|
| `/k3s-volumes/apps/*` | Restic filesystem snapshot | App configs, state, jellyfin, pihole, forgejo, etc. Excludes `forgejo-runner`, `n8n/data/automationScripts`, `immich` and the FileBrowser `cache/` |
| MongoDB | `mongodump --archive` via kubectl exec | Written uncompressed to `db-dumps/mongo.archive`; skipped when Mongo has no user databases |
| PostgreSQL | `pg_dumpall` via kubectl exec | Written uncompressed to `db-dumps/postgres.sql`. Includes n8n, which moved from SQLite to Postgres |
| Vaultwarden | `/vaultwarden backup` via kubectl exec | Consistent `db_YYYYMMDD_HHMMSS.sqlite3` inside its own data dir |
| FileBrowser Quantum | `sqlite3 VACUUM INTO` from a copy | Written to `db-dumps/filebrowser-quantum.sqlite` |
| Raw DB data dirs | **Excluded** (`/k3s-volumes/databases`) | WiredTiger / WAL not safe to hot-copy |

The hook writes to Backrest's `/data/db-dumps`, which is `/k3s-volumes/apps/backrest/db-dumps` — that is the path to use with `restic dump`. The full hook, repo and plan settings (including the retention policies) are in the configuration guide at the bottom of `setup.sh`.

The DB dumps are deliberately **not** gzipped. Restic compresses and deduplicates them itself, so a night where little changed adds little to the repo. A gzip stream changes from the first changed byte onwards, which defeats deduplication: with `--gzip`, every night stored a full fresh copy of the Mongo dump (~650 MB) in each repo.

## Quick Start

```bash
cd k3s/apps/backrest
./setup.sh deploy
./setup.sh status
```

Then open `https://backrest.home.ijlalahmad.dev` and follow the in-script configuration guide in `setup.sh`.

## Manifests

| File | Contents |
|---|---|
| `deployment.yaml` | Backrest container with all hostPath + PVC mounts |
| `pvc.yaml` | 1Gi data PVC at `/home/homelab/k3s-volumes/apps/backrest`, plus NFS PVs for the restic repo and the Immich library |
| `service.yaml` | ClusterIP on port `9898` |
| `ingress.yaml` | Traefik IngressRoute (HTTPS) |
| `rbac.yaml` | ServiceAccount + ClusterRole for kubectl exec |
| `setup.sh` | UI config guide + restore CLI examples |

## Management Commands

```bash
./setup.sh deploy
./setup.sh status
./setup.sh logs
./setup.sh exec
./setup.sh restart
./setup.sh undeploy   # PVC retained
```

## Restore (CLI — no Backrest required)

```bash
# Install restic on any machine
apt install restic

# Mount the repo's NFS share anywhere (the share is the repo itself), then
restic -r /mnt/restic snapshots

# Restore all app volumes into a staging dir, then copy back what you need
# with the affected apps disabled
restic -r /mnt/restic \
  restore latest:/k3s-volumes --target /home/homelab/restore/k3s-volumes

# Restore MongoDB
restic -r /mnt/restic \
  dump latest /k3s-volumes/apps/backrest/db-dumps/mongo.archive \
  | mongorestore --uri="mongodb://..." --archive

# Restore PostgreSQL
restic -r /mnt/restic \
  dump latest /k3s-volumes/apps/backrest/db-dumps/postgres.sql \
  | psql -U postgres
```

Paths inside a snapshot are Backrest's container paths, so the dumps are under `/k3s-volumes/apps/backrest/db-dumps`, not `/data/db-dumps`. For the off-site copies, use `-r s3:s3.ap-south-1.amazonaws.com/<bucket>/homelab-backrest-backup` (or `immich-backrest-backup`) with `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` exported. Vaultwarden and FileBrowser restores are in `setup.sh`.

Snapshots taken before 2026-11-24 hold the old gzip dumps (`mongo.archive.gz`, `postgres.sql.gz`). To restore one of those, pick its ID from `restic snapshots`, dump that file instead, and add `--gzip` to `mongorestore` or pipe the Postgres dump through `gunzip`.

## Links

- [Backrest GitHub](https://github.com/garethgeorge/backrest)
- [Restic Documentation](https://restic.readthedocs.io/)
- [Backblaze B2 pricing](https://www.backblaze.com/cloud-storage/pricing) (~$0.006/GB/month)
