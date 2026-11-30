#!/usr/bin/env bash
set -euo pipefail

# ─── App Configuration ───────────────────────────────────────────────────────
APP="backrest"
NAMESPACE="monitoring"
CONTAINER_PORT="9898"
EXTERNAL_PORT="9898"
DOMAIN="backrest.home.ijlalahmad.dev"
DEFAULT_SHELL="sh"

# Components this app uses
HAS_PVC=true
HAS_SECRET=true
HAS_INGRESS=true
HAS_CONFIGMAP=false
HAS_RBAC=true

# ─────────────────────────────────────────────────────────────────────────────
DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NODE_IP="${K3S_NODE_IP:-$(kubectl get node -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null | tr ' ' '\n' | grep -v ':' | head -1 || echo '192.168.0.108')}"

_find_scripts() {
  local d="$1"
  while [[ "$d" != "/" ]]; do
    [[ -d "$d/scripts" && -f "$d/scripts/_app-ctl.sh" ]] && echo "$d/scripts" && return
    d="$(dirname "$d")"
  done
}
SCRIPTS_DIR="$(_find_scripts "$DEPLOY_DIR")"
[[ -z "$SCRIPTS_DIR" ]] && { echo "ERROR: k3s/scripts/_app-ctl.sh not found"; exit 1; }

# shellcheck source=../../scripts/_app-ctl.sh
source "$SCRIPTS_DIR/_app-ctl.sh"
main "$@"

# =============================================================================
# Backrest First-Time Configuration
# =============================================================================
# After deployment, open https://backrest.home.ijlalahmad.dev and:
#
# 1. Settings → Authentication → enable auth, create a user.
#
# 2. Add repos. Every repo has a password — store each one safely, it is
#    required for a CLI restore. Retention lives in two places: each repo's
#    forget policy (below) and each plan's retention (step 3). Both prune
#    snapshots, so a snapshot survives only if BOTH policies keep it.
#
#    pendrive-repo   (local, on the pendrive)
#      URI:    /pendrive-backups         (host: /home/pi/pendrive/backups)
#      Forget: at most every 5 days — keep daily=14, weekly=6, monthly=4
#      Prune:  0 0 */3 * *  (every 3 days), max unused 10%
#      Check:  0 0 1 * *    (1st of the month)
#
#    s3-repo         (off-site copy of the same data)
#      URI:    s3:s3.ap-south-1.amazonaws.com/<bucket>/homelab-backrest-backup
#      Env:    AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY
#      Forget: 0 0/4 * * *  (every 4h) — keep daily=14, weekly=6, monthly=4
#      Prune:  0 0 1 * *, max unused 10%      Check: 0 0 1 * *
#
#    immich-repo     (off-site copy of the Immich library)
#      URI:    s3:s3.ap-south-1.amazonaws.com/<bucket>/immich-backrest-backup
#      Env:    AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY
#      Forget: 0 0/4 * * *  (every 4h) — keep daily=14, weekly=4, monthly=3
#      Prune:  0 0 1 * *, max unused 10%      Check: 0 0 1 * *
#
#    All three: Auto-unlock on.
#
# 3. Add backup plans. A Backrest plan writes to exactly one repo, so the
#    pendrive and S3 copies of the volumes are two plans with identical paths,
#    excludes and hook. All run daily at 03:00 Asia/Kolkata (cron 0 3 * * *,
#    local clock) with retention: hourly=24, daily=30, monthly=12.
#
#    homelab-plan  → pendrive-repo
#    s3-plan       → s3-repo
#      Paths:
#        /k3s-volumes    (all app configs and state; this also picks up the
#                         DB dumps, because the hook writes them to Backrest's
#                         /data, which is /k3s-volumes/apps/backrest)
#      Excludes:
#        /k3s-volumes/databases                (raw WiredTiger / Postgres files —
#                                               not safe to hot-copy; the
#                                               logical dumps are used instead)
#        /k3s-volumes/apps/forgejo-runner      (CI build cache, regenerable)
#        /k3s-volumes/apps/n8n/data/automationScripts
#        /k3s-volumes/apps/immich              (ML model cache + thumbnails;
#                                               regenerable, and the library
#                                               has its own plan below)
#        /k3s-volumes/apps/filebrowser-quantum/data/cache
#                                              (search index + thumbnails, ~140MB
#                                               and rewritten constantly;
#                                               regenerated on first scan, so
#                                               backing it up adds a pack of churn
#                                               to every snapshot for nothing.
#                                               The small database beside it is
#                                               what matters — see hook below.)
#      Hooks: the pre-backup command in step 4, plus a Discord notification
#             (on snapshot success, snapshot end and any error).
#
#    immich-plan   → immich-repo
#      Paths:     /immich-data            (host: /home/pi/pendrive/immich)
#      Excludes:  /immich-data/backups, /immich-data/encoded-video,
#                 /immich-data/thumbs     (all regenerable by Immich)
#      Hooks:     Discord notification only — no DB dump; Immich's metadata
#                 lives in Postgres, which the other plans dump.
#
# 4. Add the pre-backup hook to homelab-plan AND s3-plan
#    (type: command, condition: snapshot start, on error: fatal):
# --------------------------------------------------------------------------
# #!/bin/sh
# set -e
# DUMP_DIR=/data/db-dumps
# mkdir -p "$DUMP_DIR"
#
# echo "[hook] Dumping MongoDB..."
# --numParallelCollections 1: serialize collection reads so WiredTiger's
# small cache (0.25 GB) is never split across concurrent cursors, which
# caused eviction pressure that dropped the connection in the past.
# kubectl -n databases exec mongodb-0 -- \
#   mongodump --archive --gzip --numParallelCollections 1 > "$DUMP_DIR/mongo.archive.gz"
#
# echo "[hook] Dumping PostgreSQL..."
# PG_POD=$(kubectl -n databases get pod -l app=postgres \
#   -o jsonpath='{.items[0].metadata.name}')
# kubectl -n databases exec "$PG_POD" -- \
#   pg_dumpall -U postgres | gzip > "$DUMP_DIR/postgres.sql.gz"
#
# echo "[hook] Snapshotting Vaultwarden SQLite..."
# Vaultwarden's own `backup` subcommand runs VACUUM INTO, which folds in any
# pending WAL — so restic never copies a torn database. No sqlite3 binary
# needed, and the output lands inside the PVC, which /k3s-volumes already
# covers; nothing extra to add to the plan paths.
# VW_POD=$(kubectl -n security get pod -l app=vaultwarden \
#   -o jsonpath='{.items[0].metadata.name}')
# kubectl -n security exec "$VW_POD" -- /vaultwarden backup
# Each run writes a new db_YYYYMMDD_HHMMSS.sqlite3 — prune so they don't pile up.
# kubectl -n security exec "$VW_POD" -- \
#   sh -c 'find /data -name "db_*.sqlite3" -mtime +7 -delete'
#
# echo "[hook] Snapshotting FileBrowser Quantum SQLite..."
# Unlike Vaultwarden this app has no `backup` subcommand, and neither image
# ships sqlite3 — but Backrest's is Alpine, so the hook can pull it in (~1MB,
# needs the same egress the S3 repo already uses). VACUUM INTO takes a read
# snapshot of a live WAL database, so the copy is never torn; a plain cp of
# filebrowser.sqlite would miss whatever is still sitting in the -wal file.
# The db is reachable read-write at the /k3s-volumes mount.
# command -v sqlite3 >/dev/null || apk add --no-cache sqlite
# rm -f "$DUMP_DIR/filebrowser-quantum.sqlite"
# sqlite3 /k3s-volumes/apps/filebrowser-quantum/data/filebrowser.sqlite \
#   "VACUUM INTO '$DUMP_DIR/filebrowser-quantum.sqlite'"
#
# NOTE: n8n no longer needs a SQLite stanza here — it moved to Postgres and is
# covered by the pg_dumpall above.
#
# echo "[hook] DB dumps complete."
# --------------------------------------------------------------------------
#
# =============================================================================
# Restore examples (CLI — works even if Backrest/cluster is gone)
# =============================================================================
#
# apt install restic
#
# List snapshots:
#   restic -r /home/pi/pendrive/backups/restic-repo snapshots
#
# Restore all app volumes:
#   restic -r /home/pi/pendrive/backups/restic-repo \
#     restore latest --target / --path /k3s-volumes
#
# Restore MongoDB:
#   restic -r /home/pi/pendrive/backups/restic-repo \
#     dump latest /data/db-dumps/mongo.archive.gz \
#     | mongorestore --uri="mongodb://..." --archive --gzip
#
# Restore PostgreSQL:
#   restic -r /home/pi/pendrive/backups/restic-repo \
#     dump latest /data/db-dumps/postgres.sql.gz \
#     | gunzip | psql -U postgres
#
# Restore FileBrowser Quantum (users, shares, settings, activity log):
#   restic -r /home/pi/pendrive/backups/restic-repo \
#     dump latest /data/db-dumps/filebrowser-quantum.sqlite \
#     > /home/pi/k3s-volumes/apps/filebrowser-quantum/data/filebrowser.sqlite
#   # ./setup.sh disable first (ArgoCD-safe), restore, then enable.
#   # rm -f filebrowser.sqlite-wal filebrowser.sqlite-shm in that directory —
#   # a leftover WAL from the old database would be replayed over the restored
#   # one. The cache/ directory is deliberately NOT in the backup; the app
#   # rebuilds the search index and thumbnails on first start.
#   # config.yaml is not in here either — it is a ConfigMap built from git.
#
# Restore Vaultwarden (the vault is the whole data dir, not just the db):
#   restic -r /home/pi/pendrive/backups/restic-repo \
#     restore latest --target / --path /k3s-volumes/apps/vaultwarden
#   # scale vaultwarden to 0 first, then inside that data dir:
#   #   mv db_YYYYMMDD_HHMMSS.sqlite3 db.sqlite3
#   #   rm -f db.sqlite3-wal      # MUST be removed or the db tears
#   # attachments/, sends/ and rsa_key.pem come back with the directory.
