---
name: "FileBrowser Quantum"
category: "📁 Files & Storage"
purpose: "Indexed File Manager"
description: "Rewrite of FileBrowser with a real search index, multi-source mounts and media previews. The node's home directory plus NAS shares over NFS (media and archives read-write; photos, backups and documents read-only), each an independently scoped source, plus the root filesystem of every machine in the lab over SFTP. SQLite index, WebDAV, and optional OnlyOffice document editing."
icon: "🗂️"
namespace: "file-management"
external_port: "8300"
domain: "files.home.ijlalahmad.dev"
components:
  - deployment
  - service
  - ingress
  - pvc
  - configmap
  - sealedsecret
features:
  - "Home directory plus NFS shares: media and archives (read-write), photos, backups and documents (read-only) as separate sources"
  - "Root filesystem of every machine (k3s nodes, hypervisors, Windows) over SFTP, read-write, from any node"
  - "Indexed search across the home directory and NAS sources"
  - "Video, image, audio and 3D model thumbnails via bundled ffmpeg"
  - "GPU (NVENC) HLS transcoding for videos the browser can't play natively"
  - "WebDAV at /dav — mountable in Finder, rclone or davfs2"
  - "TOTP and passkey (WebAuthn) two-factor authentication"
  - "Per-source read-only, privacy and permission rules"
  - "OnlyOffice for in-browser document editing"
resource_usage: "~210MB RAM, plus ~1GB for OnlyOffice"
---

# FileBrowser Quantum — Indexed File Manager

A ground-up rewrite of FileBrowser by a different author, sharing the name but
almost none of the code. The features that matter here are **multiple mounted
sources** with independent permissions, and a **real search index** rather than
a filesystem walk on every query.

Deployed as the successor to [`filebrowser`](../filebrowser/), which is now
decommissioned — its ApplicationSet entry is commented out and its Deployment
pinned to `replicas: 0`. See [Decommissioning the old
FileBrowser](#decommissioning-the-old-filebrowser).

## What is mounted

| Source | Container path | Backing storage | Mode |
|---|---|---|---|
| **Home** | `/mnt/pi/home` | node `/home/homelab` (hostPath) | read-write |
| **Media** | `/mnt/nas/media` | NFS media share | read-write |
| **Photos** | `/mnt/nas/photos` | NFS photo library (Immich) | read-only |
| **Backups** | `/mnt/nas/backups/{restic,proxmox}` | NFS backup shares | read-only |
| **Documents** | `/mnt/nas/documents` | NFS documents share | read-only |
| **Archives** | `/mnt/nas/archives` | NFS archives share (long-term dumps) | read-write |
| **one per machine** | `/mnt/hosts/<machine>` | that machine's `/` (or `C:\`) over SFTP, `hosts` sidecar | read-write, not indexed |

### NAS shares over NFS

Each share is an `nfs:` PersistentVolume in `pvc.yaml` (NFSv4.2, `hard,noatime`); set `server`
and `path` to your exports. Map every client user to one account with access to the shares on
the server (all_squash/anonuid, "mapall" on TrueNAS), so the pod running as root does not
matter there. NFS volumes are not ownership-managed, so nothing is ever chowned.

- **Media** picks up exported child filesystems (e.g. ZFS child datasets for `movies/`,
  `series/`, …) automatically: NFSv4 crosses into them.
- **Photos, Backups, Documents** are read-only three times over: `ro` in the PV mount options,
  `readOnly: true` on the volumeMount, and `readOnly: true` on the Quantum source, which also
  hides edit actions in the UI. Immich tracks every file in its database and restic's blobs are
  content-addressed, so a hand edit to either would corrupt them.
- **Backups** mounts `restic/` and `proxmox/` as two volumes under one folder, so the parent
  directory does not need to be exported.
- **Archives** is a writable dataset that sits next to `restic/` and `proxmox/` on the server,
  but it is its own source: Backups is read-only as a whole, and a source cannot be partly
  writable.
- If the NFS server is not up yet, the pod waits in ContainerCreating rather than starting with
  empty sources.

### Machine root filesystems over SFTP

Every machine in the lab, including the node Filebrowser runs on, is reached the same way: the
`hosts` native sidecar (`rclone`, an init container with `restartPolicy: Always`) mounts each
one over SFTP into a shared `emptyDir`. The mounts live inside the pod, so nothing depends on
which node it is scheduled on and the nodes need no setup.

- **`config/hosts/rclone.conf`** has one SFTP remote per machine; **`config/hosts/mounts`** maps
  each remote to the path to expose (`/`, or `/C:/` on Windows). Each needs a matching source
  in `config.yaml` at `/mnt/hosts/<name>`.
- `FILEBROWSER_HOSTS_SSH_KEY` and `FILEBROWSER_HOSTS_KNOWN_HOSTS` in `filebrowser-quantum-secret` hold
  the SSH key and each machine's ed25519 host key, so a changed host key stops that mount instead of trusting it.
- Each machine authorizes the key as root (an admin user on Windows) with an SFTP-only forced
  command, so the key cannot open a shell:
  ```
  restrict,command="/usr/lib/openssh/sftp-server" ssh-ed25519 AAAA... filebrowser
  restrict,command="C:\Windows\System32\OpenSSH\sftp-server.exe" ssh-ed25519 AAAA... filebrowser
  ```
  On Proxmox, `/etc/pve/priv/authorized_keys` is shared, so one line covers every node.
- **Not indexed.** A root rule `folderPath: "/"` with `viewable: true` turns indexing off for
  the source, so `/proc`, `/sys` and container stores are only read when a folder is opened.
  These sources are browse-only and do not appear in search.
- **Read-write, as root.** Anyone who can log in to Filebrowser with these sources in scope can
  change system files on every machine. They are `defaultEnabled: false`, so add them to a user
  under Settings → User management → Scopes.
- A machine that is off (the Windows VM) shows an empty folder; its mount retries every 30 s.
  Writes are staged in the sidecar's cache and uploaded 1 s after the file is closed.
- Adding a machine: authorize the key there, append its host key to `known_hosts` and reseal,
  then add a remote, a `mounts` line and a source.

### Why one source per dataset

A source, not a folder, is Quantum's unit of everything that matters: its own search scope, its
own `readOnly`/`private`/permission surface (what makes a future family user scoped to Media
and nothing else a config change), and its own index. One source over all of `/mnt/nas` could
not be partly read-only.

Sources can only be declared in `config.yaml` — there is no way to add one from
the UI. What the UI *does* offer is **pinned items**: any folder inside a source
can be pinned to the sidebar per user (Settings → the pin action on a folder),
which is the right tool for shortcuts to `~/k3s-volumes` or a downloads folder.

### Mount propagation

The Home hostPath mount uses `mountPropagation: HostToContainer`, so anything the node mounts
under `/home/homelab` later appears in the pod without a restart. The NFS sources are mounted by
the kubelet per pod and need no propagation.

## Kubernetes Architecture

| Resource | Type | Purpose |
|---|---|---|
| `filebrowser-quantum` | Deployment | Single replica, runs as root to read host files |
| `filebrowser-quantum-onlyoffice` | Deployment | OnlyOffice Document Server, the editor behind office previews |
| `filebrowser-quantum` | Service | LoadBalancer on `8300` → container `80` |
| `filebrowser-quantum-onlyoffice` | Service | ClusterIP on `80` |
| `filebrowser-quantum` | IngressRoute | `files.home.ijlalahmad.dev` |
| `filebrowser-quantum-onlyoffice` | IngressRoute | `office.home.ijlalahmad.dev` |
| `filebrowser-quantum-data` | PV + PVC | 5Gi, `Retain` — index, activity log, thumbnails |
| `filebrowser-quantum-config` | ConfigMap | Generated from `config/config.yaml` by kustomize |
| `filebrowser-quantum-secret` | SealedSecret | Admin password, JWT, TOTP and OnlyOffice keys; SSH key for the machine mounts |
| `hosts` (sidecar) | init container | rclone SFTP mounts of every machine, shared with the main container |
| `filebrowser-quantum-hosts` | ConfigMap | Generated from `config/hosts/` (remotes, mount list, mount script) |

Port `8300` and `files.home.ijlalahmad.dev` are both inherited from the
decommissioned v1 `filebrowser`. This app ran on `8310` /
`explorer.home.ijlalahmad.dev` while the two coexisted; see
[Taking over the old port and hostname](#taking-over-the-old-port-and-hostname)
for the ordering that move requires.

### Why this app has a `kustomization.yaml`

`config/config.yaml` is 380 lines. Inlining it into a `configmap.yaml` as a
YAML string would make it unreadable and unlintable, so it is rendered by a
`configMapGenerator` instead — the same approach as
[`homepage`](../homepage/).

Unlike homepage, the **name suffix hash is left enabled**. Quantum parses its
config exactly once at startup and has no hot reload, so without the hash a
pushed config change would sit in the cluster doing nothing until something
else happened to restart the pod. With it, editing the config changes the
ConfigMap name, which changes the pod template, which makes ArgoCD roll the pod
by itself. Stale ConfigMaps are cleaned up by the ApplicationSet's `prune`.

Preview what will be applied:

```bash
kubectl kustomize .
```

## Setup

The pod will not start until the SealedSecret exists — every `FILEBROWSER_*`
variable is a required `secretKeyRef`, so a missing secret means
`CreateContainerConfigError`.

```bash
cp secret.yaml.example secret.yaml
# fill in real values; openssl rand -base64 32 for the three random ones
./setup.sh seal          # -> sealedsecret.yaml (safe to commit)
./setup.sh deploy
```

Then log in at `https://files.home.ijlalahmad.dev` as `admin` with
`FILEBROWSER_ADMIN_PASSWORD`.

**Do not change the admin password in the UI** — it will not stick. While
`auth.adminPassword` is non-empty the backend resets the admin account's
password *and* permissions to that value on **every start**
(`Resetting admin user to default username and password.` in the log). The
SealedSecret is the source of truth: rotate the password by resealing it, or
clear `FILEBROWSER_ADMIN_PASSWORD` from the secret once the account exists if
you would rather manage it in the UI. Other users are unaffected.

### The first start is slow

The initial index walks `/home/homelab` and every NFS source, so a few minutes is
normal and grows with the size of the shares.
The UI works throughout, it is just missing search results for paths not yet
reached. Watch progress with `./setup.sh logs`. As the NAS fills, a cold re-index of a multi-terabyte disk is
where the 1Gi memory limit earns its keep.

Restarts after that reuse the on-disk index and come up in seconds.

## Secrets

| Key | Backs | Rotation impact |
|---|---|---|
| `FILEBROWSER_ADMIN_PASSWORD` | `auth.adminPassword` | Re-applied to the admin account on **every** pod start, not just the first |
| `FILEBROWSER_JWT_TOKEN_SECRET` | `auth.key` | Logs everyone out, invalidates API tokens |
| `FILEBROWSER_TOTP_SECRET` | `auth.totpSecret` | **Every enrolled authenticator breaks** — back this up |
| `FILEBROWSER_ONLYOFFICE_SECRET` | `integrations.office.secret` | Must match `JWT_SECRET` on the OnlyOffice pod |
| `FILEBROWSER_HOSTS_SSH_KEY` | `hosts` sidecar (`id_ed25519`) | Authorize the new public key on every machine first |
| `FILEBROWSER_HOSTS_KNOWN_HOSTS` | `hosts` sidecar (`known_hosts`) | Update when a machine is reinstalled or added |

Both pods read the OnlyOffice secret from the same SealedSecret key, so they
cannot drift out of sync.

Every secret is blank in `config.yaml` on purpose. The backend's
`loadEnvConfig()` runs *after* the YAML is parsed, so the environment always
wins — which is what keeps the committed config file safe.

## WebDAV

Served on the same hostname at `/dav/<source>/<path>`:

```
https://files.home.ijlalahmad.dev/dav/Home/
```

Basic auth, but **the password is an API token, not your login password**.
Generate one under Settings → Profile → API tokens. Disable the whole endpoint
with `http.disableWebDAV: true`.

## OnlyOffice

OnlyOffice Document Server (`onlyoffice.yaml`) is the editor engine behind
office previews. It has no file manager or homepage of its own, which is why
it ships with this app rather than standalone. `integrations.office.url` is
the hostname browsers load the editor from, `internalUrl` is its Service, and
it fetches documents back from FileBrowser over `http.internalUrl`.

Its storage is `emptyDir` rather than a PVC because everything it holds is a
regenerable cache. Expect 1–2 minutes before it reports healthy after a
restart.

`./setup.sh disable` and `enable` only edit `deployment.yaml`, so they control
FileBrowser alone and leave OnlyOffice as it is.

## Indexing

Exclusion rules earn their keep in two ways, and the difference matters:

| Rule | Indexed | Listed in the UI |
|---|---|---|
| `- folderPath: "/x"` | no | **no** |
| `- folderPath: "/x"` + `viewable: true` | no | yes |

Everything kept out of the index but still browsable uses the second form:
`~/k3s-volumes` (large, constantly churning, and a search hit inside another
app's PV is never what you wanted), and `~/.ssh`, `~/.aws`, `~/.kube`,
`~/.config/rclone` — reachable for an admin who needs them, but never surfacing
in an autocomplete or a shared search result. `.Trash-1000`, `lost+found`, the
macOS metadata the NAS picked up from being initialised on a Mac
(`.Spotlight-V100`, `.fseventsd`, `.Trashes`) and the restic repo under
`Storage/backups` (≈100k opaque content-addressed blobs) use the first form.

Each rule field takes a **single string**, so excluding five folders means five
separate list entries.

### Rebuilding the index

```bash
./setup.sh disable          # stop the writer, then commit + push
sudo rm -rf /home/homelab/k3s-volumes/apps/filebrowser-quantum/data/cache/sql
./setup.sh enable
```

Leave `data/filebrowser.sqlite` alone — that holds users, shares and settings.
Only `cache/sql` is the regenerable search index.

### `cacheDirCleanup` must stay false

It reads like a housekeeping toggle. It is not: the backend calls
`ClearCacheDir()` on **both startup and shutdown**, and that is `os.RemoveAll`
over every entry in `cacheDir` — thumbnails, the HEIC cache, generated icons
and `sql/`, the search index itself.

It was `true` here, which meant every pod roll silently threw away the whole
cache and re-indexed from scratch, made `indexSqlConfig.disableReuse: false`
a no-op, and left the 5Gi PVC caching nothing across restarts. The visible
symptom is thumbnails disappearing after any restart. Upstream defaults it to
`false` and documents it for deployments with no persistent volume — the
opposite of this one.

### Thumbnails are cached per real path, not per file

The preview cache key is `md5(RealPath + size + modtime)`. `RealPath` is the
path *inside the container*, so the same file reached through two sources would
be thumbnailed twice. The NAS datasets are reachable only through their own
sources, so in practice each file has one path.

## State, backup and restore

Everything the app owns lives on one 5Gi PVC at
`/home/homelab/k3s-volumes/apps/filebrowser-quantum/data`:

| Path | Size | What it is | Precious? |
|---|---|---|---|
| `filebrowser.sqlite` | ~190KB | Users, passkeys, TOTP enrolments, share links, per-user settings, activity log | **Yes — the only thing** |
| `cache/sql/` | ~100MB | The search index | No — rebuilt by rescanning |
| `cache/` (rest) | ~40MB | Thumbnails, previews, ffmpeg output | No — regenerated on demand |

Config is **not** in here. `config.yaml` is a ConfigMap built from git by
kustomize, so the repo is its backup.

### There is no Postgres option

Quantum is SQLite-only — `server.database` takes a file path and nothing else,
and `indexSqlConfig` is SQLite tuning (`walMode`, `cacheSizeMB`,
`startupIntegrityCheck`). There is no driver, DSN or connection-string field
anywhere in the schema, so the cluster's Postgres cannot be pointed at it. v2
replaced v1's BoltDB with SQLite; that migration is the only backend change
upstream has made.

That is also why the Deployment is `strategy: Recreate` and `replicas: 1` — a
single-writer database on a hostPath volume. A rolling update would put two
writers on the same WAL.

### Backing it up

The volume is already inside Backrest's read-only `/k3s-volumes` mount, so it
ships with every snapshot — but the naive version of that is wrong in both
directions, and `k3s/apps/backrest/setup.sh` carries the runbook for the fix:

- **Exclude `data/cache/`.** ~140MB rewritten constantly, regenerable in
  minutes. Left in, it adds a fresh pack of pure churn to every single snapshot
  for no restore value.
- **Snapshot the database rather than copying it.** The main DB opens with
  `_journal_mode=WAL`, so a live restic read of `filebrowser.sqlite` can miss
  commits still sitting in the `-wal` file, or catch a checkpoint mid-flight.
  The pre-backup hook runs `VACUUM INTO` against the live database — a read
  snapshot, no downtime — and writes the result into `/data/db-dumps`, which
  the plan already covers. This mirrors what the Vaultwarden stanza does with
  its `backup` subcommand.

Unlike Vaultwarden, Quantum has no `backup` CLI command (`filebrowser --help`
lists `version`, `setup`, `set rule`, `user set`, `user promote`) and neither
image ships `sqlite3`. Backrest's image is Alpine, so the hook installs it with
`apk add --no-cache sqlite` — about 1MB, over the same egress the S3 repo
already uses.

### Restoring

```bash
./setup.sh disable          # commit + push — ArgoCD-safe way to stop the writer
restic -r <restic repo> \
  dump latest /data/db-dumps/filebrowser-quantum.sqlite \
  > /home/homelab/k3s-volumes/apps/filebrowser-quantum/data/filebrowser.sqlite
rm -f /home/homelab/k3s-volumes/apps/filebrowser-quantum/data/filebrowser.sqlite-wal \
      /home/homelab/k3s-volumes/apps/filebrowser-quantum/data/filebrowser.sqlite-shm
./setup.sh enable
```

Deleting the leftover `-wal`/`-shm` is not optional: SQLite would replay the
old write-ahead log over the restored database. The index rebuilds itself on
first start, so nothing else needs restoring — a bare-metal rebuild is this
repo plus that one file.

## Media previews and subtitles

The image bundles `ffmpeg` and `ffprobe` at `/usr/local/bin`, used for video
thumbnails, HEIC conversion and subtitle extraction. Two things about it are
worth knowing before touching the config.

### `numImageProcessors` also sizes the ffmpeg pool

The backend derives ffmpeg concurrency from it as `(n + 1) / 2`. Set to `2`
— which reads like a sane two-worker setting — it produces exactly **one**
ffmpeg worker for the entire server, and everything media-related serialises
behind it: a single cold 1080p x265 thumbnail (≈15s on this box) stalls every
other preview and every subtitle request until they hit the 30s and 60s request
timeouts and return 408. It is set to `4` here: two ffmpeg workers, two cores
left for the indexer.

Thumbnails are cached after the first generation, so the stall is a
first-browse-of-a-new-folder effect, not a steady-state one.

### GPU transcoding

Browsers can't play HEVC, 10-bit video or MKV natively, so without help such
files open with no player controls. The `filebrowser-gpu` image ships an
ffmpeg with NVENC, and the pod runs under the `nvidia` runtime class.
`integrations.media.transcode` turns on HLS transcoding with the `nvenc`
backend and three player presets: `quality` (source resolution), `balanced`
(1080p, 6 Mbps) and `datasaver` (720p, 2.5 Mbps).

Media keys set in `config.yaml` override the admin Media settings and show as
locked there. Remove a key to manage it from the UI instead.

### Bitmap subtitles fail

Since 2.2 embedded subtitles are always extracted; the old
`extractEmbeddedSubtitles` key is ignored. Opening a video requests every
subtitle stream the file declares, and ffmpeg can't convert bitmap tracks
(`hdmv_pgs_subtitle` on Blu-ray rips, `dvd_subtitle` on DVD rips) to WebVTT:
*"subtitle encoding currently only possible from text to text or bitmap to
bitmap"*. Each such track returns 500 and an error toast. Text tracks and
sidecar files (`movie.srt` beside `movie.mkv`) work. Jellyfin burns bitmap
subtitles in during transcode, so it's the place to watch such files until
upstream skips them.

### "Failed to connect to the server, is it still running?"

This toast is not a server error and never appears in the pod log. The frontend
raises it from `fetchURL` when the browser's `fetch` itself throws
`TypeError: Failed to fetch` — the request never completed at the network
layer. Aborted-by-timeout is a *different* message (`requestTimedOut`), and an
HTTP error status is shown as the response body.

So it means the browser lost the connection, not that the app fell over. Usual
causes here, in order: the LAN dropped or Twingate reconnected mid-request
(`files.home.ijlalahmad.dev` resolves to a LAN address); a burst of requests
was still in flight when the tab navigated away; or the server was wedged
behind the single-ffmpeg-worker problem above long enough for the browser to
give up on the connection. Traefik is not the culprit —
`k3s/infra/traefik/values.yaml` sets 30m responding timeouts.

Check `./setup.sh status` and `restartCount` before chasing it; if the pod
hasn't restarted, nothing on the cluster side went wrong.

### `401: invalid token: signature is invalid` after a restart

Session-JWT verification failed: the browser presented a token that was not
signed with the current `FILEBROWSER_JWT_TOKEN_SECRET`. It is specifically
*not* an expiry — an expired token reports `token is expired`, and a revoked
one `token is expired or revoked`. Log in again and it clears; if it recurs
without a restart in between, the secret itself is drifting and that is worth
investigating.

A restart also invalidates **view grants** — the `viewToken` in media URLs is a
random hex string held only in memory (`utils.ViewGrantsCache`), never
persisted. A tab that was streaming across a pod roll gets `403` on
`/api/resources/view-token` until it re-requests one. Both are cosmetic and
both are expected after any roll.

## Decommissioning the old FileBrowser

Done — `k3s/apps/filebrowser/` is still in the repo for reference, but its
ApplicationSet entry is commented out and its Deployment pinned to
`replicas: 0`.

Removing the entry deletes the ArgoCD Application, and the
`resources-finalizer` on the ApplicationSet template cascades that into
deleting the Deployment, Service, IngressRoute and both PVCs. **The data
survives**: both PVs are `Retain`, so
`/home/homelab/k3s-volumes/apps/filebrowser/` stays on disk with
`config/settings.json` and `database/filebrowser.db` — 76KB holding the v1
users and share links. The PVs are left `Released`; delete them by hand if you
want them out of `kubectl get pv`.

That directory is worth keeping until you are sure nothing was missed, because
it is the only copy of the v1 accounts. If you ever want them in Quantum, point
`server.database.migrateFrom` at a **copy** on this app's data volume and
restart once:

```bash
sudo cp /home/homelab/k3s-volumes/apps/filebrowser/database/filebrowser.db \
        /home/homelab/k3s-volumes/apps/filebrowser-quantum/data/legacy.db
# config/config.yaml: server.database.migrateFrom: "/home/filebrowser/data/legacy.db"
./setup.sh deploy
```

Clear `migrateFrom` afterwards. The two use completely different source
layouts, so per-user scopes need revisiting by hand regardless.


## Management

```bash
./setup.sh help                 # authoritative command list
./setup.sh deploy | status | logs | shell
./setup.sh disable | enable     # replicas 0/1 in git — ArgoCD-safe pause
./setup.sh pvc | seal
./setup.sh argocd-status | sync | diff
./setup.sh teardown             # PVC kept
./setup.sh teardown --purge     # deletes the index and thumbnails
```

## Notes

- **Runs as root** (`runAsUser: 0`). `/home/homelab` holds files owned by
  several UIDs, and the app has to write all of them. The NFS sources ignore
  the pod UID when the exports map every client user to one account. What constrains it
  is the mount list, not the UID: nothing outside home and the NAS datasets is
  mounted.
- **`strategy: Recreate`** — the SQLite database and index sit on a
  single-writer hostPath volume, and a rolling update would briefly run two
  writers against the same WAL.
- **`trustProxyHeaders: true`** because Traefik is the only path in; this is
  what makes rate limiting and the activity log record real client IPs rather
  than the ingress pod's.
- **Image is `filebrowser-gpu:2.2.0-beta`**, the GPU build of the newest
  release. It is amd64 only; the plain `filebrowser` image is multi-arch but
  its ffmpeg has no NVENC. The tags are confusing: `stable` and `latest` track
  the **older** 1.5.x line, not a hardened build of v2.
- **`[WARN] cacheDir slow write speed detected: 11.82 MB/s`** at startup would
  point at the node's disk, where the thumbnail cache deliberately lives (SSD,
  not the NAS).
