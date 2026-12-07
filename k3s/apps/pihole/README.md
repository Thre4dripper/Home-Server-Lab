---
name: "Pi-hole"
category: "🌐 Network & Ingress"
purpose: "Network-wide Ad Blocker & DNS"
description: "Pi-hole v6 DNS sinkhole that blocks ads and trackers for every device on the LAN. Parked by default (replicas 0): DNS for the whole network should not depend on the cluster, so the active instance runs from docker/pihole on an always-on host."
icon: "🛡️"
namespace: "dashboard-network"
external_port: "8110"
domain: "pihole.home.ijlalahmad.dev"
components:
  - deployment
  - service
  - ingress
  - configmap
  - sealedsecret
  - pvc
features:
  - "Network-wide DNS-level ad and tracker blocking"
  - "Settings declared as FTLCONF_* env vars (locked in the UI)"
  - "Port 53 published on the node IP via hostPort"
  - "Admin password sealed in git"
  - "Gravity DB and query log persisted on a hostPath PV"
resource_usage: "~50-150MB RAM"
---

# Pi-hole (k3s)

Pi-hole v6 as a single pod. DNS is published on the node IP with `hostPort: 53`; the admin UI is behind Traefik and a LoadBalancer Service.

> **Parked.** The Deployment ships with `replicas: 0` and `paused: true`. A cluster outage would take DNS down for every device on the network, so the live instance runs from [`docker/pihole`](../../../docker/pihole/) on a separate always-on host. Run only one of the two, so there is one set of lists to manage.

## Configuration

Pi-hole v6 reads any `pihole.toml` key from an `FTLCONF_<section>_<key>` env var. The v5 variables (`SERVERIP`, `PIHOLE_DNS_`, `DNSMASQ_LISTENING`, `REV_SERVER*`, `WEBPASSWORD` as an env name) are ignored by v6.

| Setting | Where | Value |
|---|---|---|
| `dns.listeningMode` | `configmap.yaml` | `ALL` (queries arrive via a DNAT, never "local") |
| `dns.upstreams` | `configmap.yaml` | Cloudflare `1.1.1.1;1.0.0.1` |
| `ntp.*.active` | `configmap.yaml` | `false` (the node keeps time) |
| `webserver.api.password` | `sealedsecret.yaml` key `WEBPASSWORD` | mapped to `FTLCONF_webserver_api_password` in the Deployment |

Keys set by env are read-only in the web UI. Blocklists, allow/deny lists and local DNS records are managed in the UI and stored in `/etc/pihole` on the PV.

## Kubernetes Architecture

| Resource | Type | Purpose |
|---|---|---|
| `pihole` | Deployment | `hostPort` 53/TCP+UDP, `Recreate` strategy |
| `pihole` | Service (LoadBalancer) | Admin UI on port `8110` |
| `pihole` | IngressRoute | `pihole.home.ijlalahmad.dev` |
| `pihole-env` | ConfigMap | `FTLCONF_*` settings |
| `pihole-secret` | SealedSecret | `WEBPASSWORD` |
| `pihole-config` | PV + PVC | hostPath `/etc/pihole` |

## Prerequisites

- Port 53 free on the node. On Ubuntu, systemd-resolved's stub listener holds `127.0.0.53:53`; disable only the stub:
  ```bash
  sudo mkdir -p /etc/systemd/resolved.conf.d
  printf '[Resolve]\nDNSStubListener=no\n' | sudo tee /etc/systemd/resolved.conf.d/10-no-stub-listener.conf
  sudo ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf
  sudo systemctl restart systemd-resolved
  ```
- Sealed Secrets controller installed.

## Enabling it

```bash
cd k3s/apps/pihole
./setup.sh enable      # writes replicas: 1 and drops paused: true; commit + push
./setup.sh status
```

Then open `https://pihole.home.ijlalahmad.dev/admin`, add blocklists under **Lists**, run **Tools → Update Gravity**, and set the node IP as the DNS server in your router's DHCP settings.

## Secret Workflow

```bash
kubectl create secret generic pihole-secret \
  --namespace dashboard-network \
  --from-literal=WEBPASSWORD="$(openssl rand -base64 18)" \
  --dry-run=client -o yaml > secret.yaml

./setup.sh seal
```

## Management Commands

```bash
./setup.sh help        # full list
./setup.sh status | logs | shell | restart
./setup.sh disable     # replicas 0 in git
./setup.sh teardown    # PVC retained
```

## Troubleshooting

- **Pod pending / port conflict** → something on the node holds port 53; see Prerequisites.
- **Login fails** → the password comes only from the secret; reseal it and restart the pod.
- **Devices still see ads** → router DHCP still hands out another DNS server, or the device uses hardcoded DNS / DNS-over-HTTPS.

## Links

- [Pi-hole docs](https://docs.pi-hole.net/)
- [Docker image and FTLCONF variables](https://github.com/pi-hole/docker-pi-hole)
