#!/usr/bin/env bash
set -euo pipefail

# ─── App Configuration ───────────────────────────────────────────────────────
APP="bookorbit"
NAMESPACE="media"
CONTAINER_PORT="3000"
EXTERNAL_PORT="8220"
DOMAIN="books.home.ijlalahmad.dev"
DEFAULT_SHELL="sh"

# Components this app uses
HAS_PVC=true
HAS_SECRET=true
HAS_INGRESS=true
HAS_CONFIGMAP=false
HAS_RBAC=false

# ─────────────────────────────────────────────────────────────────────────────
DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NODE_IP="${K3S_NODE_IP:-$(kubectl get node -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null | tr ' ' '\n' | grep -v ':' | head -1 || echo '192.168.0.5')}"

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
# First-time setup notes
# =============================================================================
#
# 1. NAS: dataset `<pool>/media/books` with its OWN NFS export (same options as
#    the other media children). Inside it BookOrbit uses two sibling folders:
#      raw/      Library Dock root (BOOK_DOCK_PATH=/books/raw): drop books here
#      library/  the library folder BookOrbit organises
#
# 2. Database, in the shared Postgres:
#      k3s/scripts/db-user.sh postgres create bookorbit '<password>' bookorbit
#      kubectl -n databases exec deploy/postgres -- psql -U postgres -d bookorbit \
#        -c 'CREATE EXTENSION IF NOT EXISTS "uuid-ossp"; CREATE EXTENSION IF NOT EXISTS pg_trgm;
#            CREATE EXTENSION IF NOT EXISTS unaccent;    CREATE EXTENSION IF NOT EXISTS vector;'
#    `vector` is untrusted, so the bookorbit role cannot create it itself.
#
# 3. secret.yaml: POSTGRES_PASSWORD (same as above), JWT_SECRET,
#    SETUP_BOOTSTRAP_TOKEN and the four *_ENCRYPTION_KEYs (openssl rand -hex 32).
#    Then:  ./setup.sh seal
#
# 4. Open https://books.home.ijlalahmad.dev, create the admin account with
#    SETUP_BOOTSTRAP_TOKEN, add a library at /books/library (Folder as Book,
#    Rename files on), and turn on its Library Dock with Keep originals,
#    Join matching books and Auto-file. Drop books into raw/_libraries/<Library>/.
#
#    NEVER change a library's folder in place: saving it deletes every book
#    record under the old folder (collections, progress lost). Move files with
#    Tools > Bulk Rename instead. See README.
#
# 5. Register Kokoro as the TTS provider (idempotent):
#      kubectl -n media exec deploy/bookorbit -- sh -c \
#        'DATABASE_URL="postgres://$POSTGRES_USER:$POSTGRES_PASSWORD@$POSTGRES_HOST:$POSTGRES_PORT/$POSTGRES_DB" \
#         KOKORO_BASE_URL=http://bookorbit-kokoro:8880/v1 node dist/scripts/register-kokoro-provider.js'
#
# 6. Hardcover token and SMTP are set in the app (stored in its DB), not env vars.
