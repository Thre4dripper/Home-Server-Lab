---
name: "Jellyfin"
category: "🎬 Media & Entertainment"
purpose: "Self-hosted Media Server"
description: "Free media system for movies, shows, courses and photos with NVIDIA NVENC/NVDEC hardware transcoding. Config and metadata on node-local storage, the media library mounted from an NFS server."
icon: "🎬"
namespace: "media"
external_port: "8200"
domain: "jellyfin.home.ijlalahmad.dev"
components:
  - deployment
  - service
  - ingress
  - pvc
features:
  - "Movies, TV, music, photos"
  - "Hardware transcoding (GPU support where available)"
  - "Multi-user with per-library access"
  - "Live TV / DVR support"
  - "Sync clients for iOS, Android, web, TV"
  - "Persistent metadata, library and cache on PVC"
resource_usage: "~1GB RAM"
---

# Jellyfin — Media Server

The cluster's free, self-hosted alternative to Plex / Emby. Config, metadata and cache live on node-local hostPath PVs; the media library is an NFS share. The Pod gets an NVIDIA GPU through the `nvidia` RuntimeClass for hardware transcoding.

## Features

- **All media**: movies, TV, music, photos, books, audiobooks
- **Hardware transcoding** via GPU acceleration (where supported: Intel Quick Sync, NVIDIA NVENC, AMD AMF, V4L2 on SBCs)
- **Multi-user** with parental controls and per-library permissions
- **Live TV / DVR** with HDHomeRun, Xteve, etc.
- **Native clients** for every OS + browser
- **Metadata** auto-fetched from TMDB, TVDB, MusicBrainz

## Kubernetes Architecture

| Resource | Type | Purpose |
|----------|------|---------|
| `jellyfin` | Deployment | Single replica, mounts video devices |
| `jellyfin` | Service (LoadBalancer) | Web UI on port `8200` |
| `jellyfin` | Ingress | Hosts `jellyfin.home.ijlalahmad.dev` |
| `jellyfin-config` | PVC | App config + metadata DB |
| `jellyfin-media` | PVC | The actual media files |

## Hardware Transcoding

Needs a node with an NVIDIA GPU, the NVIDIA driver and the NVIDIA container toolkit; k3s then
registers the `nvidia` RuntimeClass automatically. The pod runs with
`runtimeClassName: nvidia`, which makes the NVIDIA container runtime mount `/dev/nvidia*` and
the driver's NVENC/NVDEC/CUDA libraries into the container. There is **no NVIDIA device
plugin**: the GPU is not a schedulable resource, so every pod on the RuntimeClass shares it
(e.g. dashdot for stats, a photo app for ML) instead of one pod claiming it.
`NVIDIA_DRIVER_CAPABILITIES=compute,video,utility` selects what gets mounted (`video` =
NVENC/NVDEC, `compute` = CUDA for tone-mapping, `utility` = `nvidia-smi`).

Then in the UI: **Dashboard → Playback → Transcoding → Hardware acceleration: NVIDIA NVENC**,
tick the decode codecs your card supports and enable hardware encoding. Video memory is shared
with any other GPU pods, and consumer GeForce drivers cap concurrent encode sessions.

## Media over NFS

`/media` is the `jellyfin-media` PV, an `nfs:` volume (`nfsvers=4.2,hard,noatime`); set
`server` and `path` in `pvc.yaml` to your export. If the export has child filesystems that are
exported too (e.g. ZFS child datasets per library), NFSv4 crosses into them automatically.
Map every client user to one account with write access on the server (all_squash/anonuid,
"mapall" on TrueNAS) so the pod uid is irrelevant. NFS volumes are not ownership-managed, so
`fsGroup` never chowns the library. If the server is down, the pod waits instead of starting on
an empty folder (which would make a library scan drop every item).

## Prerequisites

- A StorageClass that supports `ReadWriteOnce` PVCs
- Sufficient disk for media (recommend external SSD bind-mounted via hostPath PV)
- Pi user (uid `1000`) owns the media files

## Quick Start

```bash
cd k3s/apps/jellyfin
./setup.sh deploy
./setup.sh status
```

Open `https://jellyfin.home.ijlalahmad.dev` (or `http://<node-ip>:8200`) and run the first-time setup wizard.

## Manifests

| File | What's inside |
|------|---------------|
| `deployment.yaml` | jellyfin container, `nvidia` RuntimeClass + NVIDIA env, volumes |
| `service.yaml` | LoadBalancer Service on TCP `8200` |
| `ingress.yaml` | Traefik IngressRoute with WebSocket support |
| `pvc.yaml` | hostPath PV/PVCs `jellyfin-config`, `jellyfin-cache`; NFS PV/PVC `jellyfin-media` |

## Storage Layout

| Path in container | PVC | Purpose |
|-------------------|-----|---------|
| `/config` | `jellyfin-config` | metadata DB, plugins, transcoding config |
| `/cache` | `jellyfin-cache` | transcoding + image cache, regenerable |
| `/media` | `jellyfin-media` | NFS share with the library (movies, series, courses, downloads, …) |

## Management Commands

```bash
./setup.sh deploy
./setup.sh status
./setup.sh logs            # tail jellyfin logs
./setup.sh exec            # bash inside the pod
./setup.sh restart
./setup.sh undeploy        # PVCs RETAINED
```

## Troubleshooting

- **Transcoding fails / "no hardware acceleration"** → `kubectl exec` into the pod and run `nvidia-smi`; if it is missing, the pod is not on the `nvidia` RuntimeClass or `NVIDIA_DRIVER_CAPABILITIES` lacks `video`
- **Pod stuck in ContainerCreating** → the NFS mount is waiting for the server (`kubectl describe pod` shows the mount error); it continues once the server answers
- **Permission denied on media** → check the export maps client users to an account with write access to the share; never chown from the client
- **WebSocket disconnects** → ensure Traefik IngressRoute keeps `Connection: Upgrade` headers
- **OOMKilled while transcoding** → bump memory limit; or transcode lower-bitrate variants

## Links

- [Jellyfin Docs](https://jellyfin.org/docs/)
- [NVIDIA hardware acceleration](https://jellyfin.org/docs/general/administration/hardware-acceleration/nvidia/)
- [Reverse proxy setup](https://jellyfin.org/docs/general/networking/traefik2/)
