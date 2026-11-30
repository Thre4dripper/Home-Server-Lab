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
#      URI:    /pendrive-backups         (host: /home/homelab/pendrive/backups)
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
#      Paths:     /immich-data            (host: /home/homelab/pendrive/immich)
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
# Dumps are written UNCOMPRESSED on purpose. restic compresses (zstd) and
# deduplicates them itself, but a gzip stream changes from the first changed
# byte onwards, so a --gzip dump defeated dedup and every night added a full
# copy (~650 MB) of the Mongo dump to each repo. Each dump goes to a .tmp file
# first and is only renamed once it passes the size check, so a failed dump
# never leaves a truncated file behind for restic to snapshot.
# rm -f "$DUMP_DIR/mongo.archive.gz" "$DUMP_DIR/postgres.sql.gz"  # pre-change names
#
# echo "[hook] Dumping MongoDB..."
# Skipped (not failed) when the pod is gone or holds no user databases, so an
# empty or decommissioned Mongo doesn't abort the whole backup.
# --numParallelCollections 1: serialize collection reads so WiredTiger's
# small cache (0.25 GB) is never split across concurrent cursors, which
# caused eviction pressure that dropped the connection in the past.
# MONGO_URI='mongodb://${MONGO_INITDB_ROOT_USERNAME}:${MONGO_INITDB_ROOT_PASSWORD}@localhost:27017/?authSource=admin'
# if ! kubectl -n databases get pod mongodb-0 >/dev/null 2>&1; then
#   echo "[hook] MongoDB pod not found; skipping."
#   rm -f "$DUMP_DIR/mongo.archive"
# else
#   MONGO_USER_DBS=$(kubectl -n databases exec mongodb-0 -c mongodb -- sh -c \
#     "mongosh --quiet \"$MONGO_URI\" --eval 'db.adminCommand({listDatabases: 1, nameOnly: true}).databases.filter(d => ![\"admin\", \"config\", \"local\"].includes(d.name)).length'")
#   if [ "$MONGO_USER_DBS" = "0" ]; then
#     echo "[hook] MongoDB has no user databases; skipping."
#     rm -f "$DUMP_DIR/mongo.archive"
#   else
#     kubectl -n databases exec mongodb-0 -c mongodb -- sh -c \
#       "mongodump --uri=\"$MONGO_URI\" --archive --numParallelCollections 1" \
#       > "$DUMP_DIR/mongo.archive.tmp"
#     [ "$(stat -c%s "$DUMP_DIR/mongo.archive.tmp")" -gt 102400 ] \
#       || { echo "[hook] ERROR: MongoDB dump too small"; exit 1; }
#     mv "$DUMP_DIR/mongo.archive.tmp" "$DUMP_DIR/mongo.archive"
#   fi
# fi
#
# echo "[hook] Dumping PostgreSQL..."
# PG_POD=$(kubectl -n databases get pod -l app=postgres \
#   -o jsonpath='{.items[0].metadata.name}')
# kubectl -n databases exec "$PG_POD" -- \
#   pg_dumpall -U postgres > "$DUMP_DIR/postgres.sql.tmp"
# [ "$(stat -c%s "$DUMP_DIR/postgres.sql.tmp")" -gt 10240 ] \
#   || { echo "[hook] ERROR: PostgreSQL dump too small"; exit 1; }
# mv "$DUMP_DIR/postgres.sql.tmp" "$DUMP_DIR/postgres.sql"
#
# echo "[hook] Snapshotting Vaultwarden SQLite..."
# Vaultwarden's own `backup` subcommand runs VACUUM INTO, which folds in any
# pending WAL — so restic never copies a torn database. No sqlite3 binary
# needed, and the output lands inside the PVC, which /k3s-volumes already
# covers; nothing extra to add to the plan paths. Without this step restic
# only gets the live db.sqlite3 + -wal + -shm, copied while in use.
# Skipped (not failed) when the pod isn't running, e.g. while disabled.
# VW_POD=$(kubectl -n security get pod -l app=vaultwarden \
#   -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
# if [ -z "$VW_POD" ]; then
#   echo "[hook] Vaultwarden pod not found; skipping."
# else
#   kubectl -n security exec "$VW_POD" -- /vaultwarden backup
#   # Each run writes a new db_YYYYMMDD_HHMMSS.sqlite3 — keep a week of them.
#   kubectl -n security exec "$VW_POD" -- \
#     sh -c 'find /data -maxdepth 1 -name "db_*.sqlite3" -mtime +7 -delete'
# fi
#
# echo "[hook] Snapshotting FileBrowser Quantum SQLite..."
# Unlike Vaultwarden this app has no `backup` subcommand, and neither image
# ships sqlite3 — but Backrest's is Alpine, so the hook can pull it in (~1MB,
# needs the same egress the S3 repo already uses).
# /k3s-volumes is mounted READ-ONLY in this pod, and sqlite3 cannot open a
# database there at all (it needs to write lock/journal files beside it), so
# VACUUM INTO against the live file fails with "unable to open database file".
# Instead, copy the database plus any journal/WAL sidecar into a scratch dir
# and VACUUM INTO from the copy: sqlite replays or rolls back the sidecar, so
# the result is a clean single-file database. (FileBrowser currently runs in
# rollback-journal mode, not WAL.) A copy taken mid-write could still be
# torn, so the result must pass integrity_check or the hook fails.
# FB_DB=/k3s-volumes/apps/filebrowser-quantum/data/filebrowser.sqlite
# if [ ! -f "$FB_DB" ]; then
#   echo "[hook] FileBrowser database not found; skipping."
#   rm -f "$DUMP_DIR/filebrowser-quantum.sqlite"
# else
#   command -v sqlite3 >/dev/null || apk add --no-cache sqlite >/dev/null
#   FB_TMP=$(mktemp -d)
#   cp "$FB_DB" "$FB_TMP/db"
#   for s in -journal -wal; do
#     if [ -f "$FB_DB$s" ]; then cp "$FB_DB$s" "$FB_TMP/db$s"; fi
#   done
#   rm -f "$DUMP_DIR/filebrowser-quantum.sqlite"
#   sqlite3 "$FB_TMP/db" "VACUUM INTO '$DUMP_DIR/filebrowser-quantum.sqlite'"
#   rm -rf "$FB_TMP"
#   [ "$(sqlite3 "$DUMP_DIR/filebrowser-quantum.sqlite" 'PRAGMA integrity_check')" = "ok" ] \
#     || { echo "[hook] ERROR: FileBrowser snapshot failed integrity_check"; exit 1; }
# fi
#
# NOTE: n8n no longer needs a SQLite stanza here — it moved to Postgres
# (DB_TYPE=postgresdb in k3s/apps/n8n/deployment.yaml) and is covered by the
# pg_dumpall above.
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
# The pendrive repo is the pendrive's backups/ directory itself (it holds
# config, data/, index/, keys/, snapshots/ directly — there is no
# restic-repo/ subfolder). For the off-site copies use
#   -r s3:s3.ap-south-1.amazonaws.com/<bucket>/homelab-backrest-backup
# (or .../immich-backrest-backup) with AWS_ACCESS_KEY_ID and
# AWS_SECRET_ACCESS_KEY exported. restic prompts for the repo password,
# or reads RESTIC_PASSWORD.
#
# Paths inside a snapshot are the Backrest *container* paths. The DB dumps
# live under /k3s-volumes/apps/backrest/db-dumps (Backrest's /data is that
# PVC), not under /data/db-dumps.
#
# List snapshots:
#   restic -r /home/homelab/pendrive/backups snapshots
#
# Restore all app volumes (into a staging dir — copy back what you need with
# the affected apps disabled, rather than restoring over live data):
#   restic -r /home/homelab/pendrive/backups \
#     restore latest:/k3s-volumes --target /home/homelab/restore/k3s-volumes
#
# Restore MongoDB:
#   restic -r /home/homelab/pendrive/backups \
#     dump latest /k3s-volumes/apps/backrest/db-dumps/mongo.archive \
#     | mongorestore --uri="mongodb://..." --archive
#
# Restore PostgreSQL:
#   restic -r /home/homelab/pendrive/backups \
#     dump latest /k3s-volumes/apps/backrest/db-dumps/postgres.sql \
#     | psql -U postgres
#
# Snapshots taken before 2026-11-24 hold the old gzip dumps instead
# (mongo.archive.gz / postgres.sql.gz). Pick one with `restic snapshots`
# and restore it the old way:
#   restic ... dump <snapshot-id> /k3s-volumes/apps/backrest/db-dumps/mongo.archive.gz \
#     | mongorestore --uri="mongodb://..." --archive --gzip
#   restic ... dump <snapshot-id> /k3s-volumes/apps/backrest/db-dumps/postgres.sql.gz \
#     | gunzip | psql -U postgres
#
# Restore FileBrowser Quantum (users, shares, settings, activity log):
#   restic -r /home/homelab/pendrive/backups \
#     dump latest /k3s-volumes/apps/backrest/db-dumps/filebrowser-quantum.sqlite \
#     > /home/homelab/k3s-volumes/apps/filebrowser-quantum/data/filebrowser.sqlite
#   # ./setup.sh disable first (ArgoCD-safe), restore, then enable.
#   # rm -f filebrowser.sqlite-journal filebrowser.sqlite-wal
#   # filebrowser.sqlite-shm in that directory — a leftover sidecar from the
#   # old database would be replayed over the restored one. The cache/
#   # directory is not needed; the app rebuilds the search index and
#   # thumbnails on first start. config.yaml is not in here either — it is a
#   # ConfigMap built from git.
#   # Snapshots without the hook's dump (taken before the FileBrowser step
#   # was added) only hold the raw file:
#   #   dump latest /k3s-volumes/apps/filebrowser-quantum/data/filebrowser.sqlite
#
# Restore Vaultwarden (the vault is the whole data dir, not just the db):
#   restic -r /home/homelab/pendrive/backups \
#     restore latest:/k3s-volumes/apps/vaultwarden \
#     --target /home/homelab/restore/vaultwarden
#   # ./setup.sh disable vaultwarden first, then in the restored data/ dir:
#   #   if it has db_YYYYMMDD_HHMMSS.sqlite3 files (written by the hook),
#   #   use the newest one:
#   #     mv db_YYYYMMDD_HHMMSS.sqlite3 db.sqlite3
#   #     rm -f db.sqlite3-wal db.sqlite3-shm   # MUST go or the db tears
#   #   if it has none (snapshot predates the hook step), keep db.sqlite3
#   #   AND db.sqlite3-wal together — the WAL holds the most recent writes.
#   # Copy data/ back to /home/homelab/k3s-volumes/apps/vaultwarden/ and enable.
#   # attachments/, sends/ and rsa_key.pem come back with the directory.
