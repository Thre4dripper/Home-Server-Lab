---
name: "Tidefetch"
category: "🧲 Downloads"
purpose: "Download Manager Web UI for aria2"
description: "Self-hosted web UI for the aria2 engine with queue control, live telemetry and a searchable history. aria2 is bundled and its RPC stays on loopback; downloads land on an NFS share."
icon: "🌊"
namespace: "downloads"
external_port: "8210"
domain: "tidefetch.home.ijlalahmad.dev"
components:
  - deployment
  - service
  - ingress
  - pvc
  - configmap
  - sealedsecret
features:
  - "HTTP(S), FTP, SFTP, BitTorrent, magnet and Metalink"
  - "Queue control, per-download options and torrent file picking"
  - "Speed graphs, piece maps and peer lists"
  - "Password login with bcrypt hashes; the aria2 RPC secret never leaves the server"
  - "Queue survives restarts"
resource_usage: "~60MB RAM"
---

# Tidefetch — Download Manager

[Tidefetch](https://tidefetch.ijlalahmad.dev/docs/getting-started) runs headless here (`tidefetch serve`) and drives the aria2 daemon bundled in its image. It replaces the AriaNg UI of the `aria2` app.

## Kubernetes Architecture

| Resource | Type | Purpose |
|----------|------|---------|
| `tidefetch` | Deployment | Single replica, `Recreate` so two aria2 processes never share a session file |
| `tidefetch` | Service (LoadBalancer) | Web UI on `8210`, BitTorrent on `6881` TCP/UDP |
| `tidefetch` | IngressRoute | Hosts `tidefetch.home.ijlalahmad.dev` |
| `tidefetch-config` | PV + PVC | `/config`: config, queue (`session.aria2`) and history |
| `tidefetch-downloads` | PV + PVC | `/downloads` on an NFS share |
| `tidefetch-seed` | ConfigMap | First-run `config.json` |
| `tidefetch-web-password` | SealedSecret | Web UI password |

## Configuration

`configmap.yaml` seeds `config.json` on the first start only: the download directory, and a fixed BitTorrent and DHT port through `extra_spawn_args`. After that the file belongs to Tidefetch, so change settings in the web UI (they persist on the config volume). Delete `config.json` from the volume to re-seed. Every key is listed in the [configuration reference](https://tidefetch.ijlalahmad.dev/docs/configuration).

The password comes from `tidefetch-web-password` through `TIDEFETCH_PASSWORD_FILE`. To change it, edit `secret.yaml`, run `./setup.sh seal`, and restart the pod.

Inbound peers need TCP and UDP `6881` forwarded from the router to the node. Outbound downloads work without it.

## Quick Start

```bash
cp secret.yaml.example secret.yaml   # set a password
./setup.sh seal
./setup.sh deploy
./setup.sh status
```

## Management Commands

```bash
./setup.sh status
./setup.sh logs
./setup.sh restart
./setup.sh shell        # then: tidefetch doctor
```

## Troubleshooting

- **Pod stuck in `Init`** → the config volume is not writable; the init container needs to `chown` it to `1000:1000`
- **Login rejected after a password change** → the pod reads the password at start; restart it after resealing
- **Downloads fail with permission denied** → the share must let UID 1000 (or its mapped user) write

## Links

- [Tidefetch docs](https://tidefetch.ijlalahmad.dev/docs/getting-started)
- [Kubernetes deployment](https://tidefetch.ijlalahmad.dev/docs/deployment/kubernetes)
