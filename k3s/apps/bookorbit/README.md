---
name: "BookOrbit"
category: "🎬 Media & Entertainment"
purpose: "Self-hosted Ebook & Audiobook Library"
description: "Library and reader for ebooks, audiobooks, comics and PDFs, with OPDS, Kobo and KOReader sync. One NFS dataset holds a raw drop folder and the library BookOrbit organises; originals are hardlinked in and never touched. App state is node-local, metadata lives in the shared Postgres, and a Kokoro TTS voice runs on the node's GPU."
icon: "📚"
namespace: "media"
external_port: "8220"
domain: "books.home.ijlalahmad.dev"
components:
  - deployment
  - service
  - ingress
  - pvc
  - sealedsecret
features:
  - "Web and Android/iOS readers for EPUB, PDF, comics (CBZ/CBR) and audiobooks"
  - "Progress, highlights and notes synced across devices, Kobo and KOReader"
  - "Metadata, covers and genres from Google Books, Hardcover, Open Library and more"
  - "Library Dock: drop books in raw/, BookOrbit names and files a hardlink"
  - "Text-to-speech for EPUBs through a GPU-backed Kokoro voice"
  - "Collections, rule-based Smart Scopes, reading stats and goals"
resource_usage: "~300MB RAM (app) + ~1-2GB (Kokoro)"
---

# BookOrbit — Ebook & Audiobook Library

[BookOrbit](https://bookorbit.app/) is a self-hosted library and reader for
ebooks, audiobooks, comics and PDFs. It fetches metadata and covers, keeps
reading progress and highlights in sync across the web, the mobile apps, Kobo
and KOReader, and can read EPUBs aloud with a text-to-speech voice.

## Kubernetes Architecture

| Resource | Type | Purpose |
|----------|------|---------|
| `bookorbit` | Deployment | The app. Single replica, `Recreate`, pinned to the node holding `/data` |
| `bookorbit` | Service | LoadBalancer `8220` → container `3000` |
| `bookorbit` | IngressRoute | Hosts `books.home.ijlalahmad.dev` on `websecure` |
| `bookorbit-kokoro` | Deployment | Kokoro TTS on the node's NVIDIA GPU (`nvidia` RuntimeClass) |
| `bookorbit-kokoro` | Service | ClusterIP `8880`, reachable only from inside the cluster |
| `bookorbit-data` | PV + PVC | 5Gi hostPath, `Retain`: covers, app state |
| `bookorbit-books` | PV + PVC | NFS `<pool>/media/books`, writable: `raw/` + `library/` |
| `bookorbit-secret` | SealedSecret | DB password, JWT secret, setup token, encryption keys |

The database is **not** bundled. BookOrbit uses its own `bookorbit` role and
database on the shared `k3s/databases/postgres`. That image
(`vchord-postgres`) already ships pgvector, which is the reason it can be
shared.

## Storage layout

One NAS dataset, mounted at `/books`, with two sibling folders:

```
<pool>/media/books/                 → /books
├── raw/                            Library Dock root (BOOK_DOCK_PATH=/books/raw)
│   ├── _libraries/<Library>/       drop here: auto-fetched, auto-filed into <Library>
│   └── <anything else>             "Unsorted": waits in the Library Dock page for review
└── library/                        the library folder; BookOrbit owns it
    └── <Author>/[<Series>/]<Title (Year)>/<Title (Year)>.<pdf|epub|…>
node-local hostPath                 → /data   covers, app state
```

- **`raw/` holds your originals.** The dock has **Keep originals** on, so
  filing a book *hardlinks* it into `library/`. That's a second name for the
  same file, so it takes no extra space. BookOrbit never moves, edits or
  deletes anything in `raw/`, and it remembers kept files so they aren't
  imported again.
- **`library/` is BookOrbit's.** It names folders and files with the
  library's pattern, renames them when metadata changes, writes metadata
  into files when that's enabled, and deletes files when you delete a book.
- **Writes never touch an original.** BookOrbit writes to a temp file and
  renames it over the library copy. That breaks the hardlink, so from then on
  the library copy is its own file and the raw original is unchanged.
- **Both formats in one folder.** With **Join matching books**, an EPUB
  whose ISBN or provider ID matches an existing book joins that book's folder,
  next to the PDF, as a second format of the same book.
- **The dock must sit outside the library folder.** The library scanner
  doesn't skip the dock path, so a dock inside `library/` would import every
  drop twice. That's why they're siblings.
- **The dataset needs its own NFS export.** A child dataset is a separate
  filesystem, so the parent `/mnt/tank/media` mounts (Jellyfin, Filebrowser)
  don't see into it.
- **Writable network storage is outside upstream's support.** BookOrbit's
  storage requirements ask for local disk wherever it writes, citing atomic
  renames and locking. Here it's NFSv4.2 to a single ZFS dataset, with one
  writer pod, which provides both. `/data` stays local, as upstream asks.

## Manifests

| File | What's inside |
|------|---------------|
| `deployment.yaml` | App container, env, hardening, probes, resources |
| `service.yaml` | LoadBalancer on port 8220 |
| `ingress.yaml` | Traefik IngressRoute + wildcard TLS |
| `pvc.yaml` | hostPath PV/PVC for `/data`, NFS PV/PVC for `/books` |
| `kokoro-deployment.yaml` | Kokoro TTS on the GPU |
| `kokoro-service.yaml` | ClusterIP for Kokoro |
| `sealedsecret.yaml` | Encrypted secrets (safe to commit) |
| `secret.yaml` | Plaintext source for the above — **gitignored** |
| `setup.sh` | Control script + first-time setup notes |

## First-time setup

1. **NAS**: create the dataset `<pool>/media/books` with its own NFS share,
   using the same network and mapall user/group as the other media shares.
2. **Database** (once):
   ```bash
   k3s/scripts/db-user.sh postgres create bookorbit '<password>' bookorbit
   kubectl -n databases exec deploy/postgres -- psql -U postgres -d bookorbit -c \
     'CREATE EXTENSION IF NOT EXISTS "uuid-ossp"; CREATE EXTENSION IF NOT EXISTS pg_trgm;
      CREATE EXTENSION IF NOT EXISTS unaccent;    CREATE EXTENSION IF NOT EXISTS vector;'
   ```
   `vector` is not a trusted extension, so the app role can't create it
   during migrations. It has to be created by the superuser first.
3. **Secrets**: fill `secret.yaml`, then `./setup.sh seal`.
4. **Deploy**: push. ArgoCD picks it up from the ApplicationSet.
5. **Admin account**: open `https://books.home.ijlalahmad.dev` and complete
   the setup page with `SETUP_BOOTSTRAP_TOKEN`:
   ```bash
   kubectl -n media get secret bookorbit-secret \
     -o jsonpath='{.data.SETUP_BOOTSTRAP_TOKEN}' | base64 -d; echo
   ```
6. **Library**: *Settings > Libraries* → add a library with folder
   `/books/library`, in *Folder as Book* mode. Turn on **Rename files**.
7. **Library Dock**: *Settings > Library Dock* → turn on the library's dock.
   In its settings, enable **Keep originals**, **Join matching books** and
   **Auto-file**. Its drop folder is `raw/_libraries/<Library>/`.
8. **Kokoro**: register it as the TTS provider (run once; idempotent):
   ```bash
   kubectl -n media exec deploy/bookorbit -- sh -c \
     'DATABASE_URL="postgres://$POSTGRES_USER:$POSTGRES_PASSWORD@$POSTGRES_HOST:$POSTGRES_PORT/$POSTGRES_DB" \
      KOKORO_BASE_URL=http://bookorbit-kokoro:8880/v1 node dist/scripts/register-kokoro-provider.js'
   ```
9. **Hardcover and SMTP** live in the app's database, not in env vars:
   - Hardcover: *Settings > Metadata > Providers*, plus *Accounts >
     Hardcover* for sync.
   - SMTP: *Devices > Email*.

### Don't change a library's folder in place

Saving a library with a different folder **deletes every book record under
the old folder** and rescans the new one as fresh imports. Collections,
reading progress, sessions and statuses are lost, even when the files are
identical. To move a library's files, let BookOrbit do it: set a naming
pattern and run **Tools > Bulk Rename**. To restructure anyway, take a
`pg_dump` first; the old rows can be re-linked to the new ones by
`book_files.file_hash`.

## Kokoro TTS

- **What it does:** reads books aloud through an OpenAI-compatible speech API
  (`/v1/audio/speech`). In the reader, it's the headphones button.
- **EPUB only:** BookOrbit's TTS doesn't work on PDFs.
- **GPU:** it shares the node's NVIDIA GPU with Jellyfin through the `nvidia`
  RuntimeClass. There's no device plugin, so neither pod reserves the card.
  It uses about 0.9 GiB of the 4 GiB and runs around 18× faster than real
  time.
- **Image:** the `cu128` build. The node's driver supports newer CUDA, which
  runs 12.8 images.

## Hardening

The image has no `USER`. The entrypoint starts as root, chowns `/data` to
`PUID:PGID` (1000:1000), then drops privileges with `su-exec`. The pod
mirrors upstream's compose settings:

- read-only root filesystem, with an `emptyDir` at `/tmp`;
- every capability dropped except `CHOWN`, `DAC_OVERRIDE`, `FOWNER`, `SETGID`
  and `SETUID`, which the entrypoint needs;
- `allowPrivilegeEscalation: false`.

`enableServiceLinks: false` keeps Kubernetes from injecting `BOOKORBIT_*`
service variables into the app's own `BOOKORBIT_*` config namespace.

On the NAS, NFS `mapall` makes every access the `svc-homelab` user, so files
BookOrbit writes land as `svc-homelab:media`, whatever the container UID.

## Backups

- `/data` sits under the hostPath volume root, which the nightly Backrest plan
  already covers.
- The `bookorbit` database is included in Backrest's `pg_dumpall` hook.
- **The NAS dataset is in no Backrest plan.** `raw/` holds the untouched
  originals, so the library can be rebuilt from it. That doesn't protect
  against losing the NAS itself.
- Keep `secret.yaml`, or at least the `*_ENCRYPTION_KEY`s. Without them,
  credentials saved in BookOrbit (SMTP, download clients, AI providers) can't
  be decrypted after a restore.

## Troubleshooting

**Migrations fail with `permission denied to create extension "vector"`**:
step 2 was skipped. Create the extensions as `postgres`, then restart.

**A dropped book isn't picked up**: check that the library's dock is on and
the file is under `raw/_libraries/<Library>/`. Files elsewhere in `raw/` land
in *Unsorted* and wait for you on the Library Dock page.

**A folder keeps its old capitals after an author is renamed** (for example
`M. SCOTT PECK` → `M. Scott Peck`): the NAS dataset is case-insensitive, so
BookOrbit's move lands in the existing folder and keeps its old casing.
Everything still resolves. To tidy the name, rename it through a temporary
name inside the pod:
```bash
kubectl -n media exec deploy/bookorbit -- su-exec 1000:1000 sh -c \
  'cd /books/library && mv "OLD NAME" .tmp && mv .tmp "New Name"'
```

**Kokoro doesn't start**: check the logs for CUDA errors, and that the
node's GPU is visible:
```bash
kubectl -n media logs deploy/bookorbit-kokoro
kubectl -n media exec deploy/bookorbit-kokoro -- nvidia-smi
```

**Changes don't stick**: ArgoCD runs `selfHeal: true`. Use
`./setup.sh disable` (writes `replicas: 0` to git), never `kubectl scale`.
