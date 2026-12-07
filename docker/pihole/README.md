---
name: "Pi-hole"
category: "🏡 Dashboard & Network Services"
purpose: "Network Ad Blocker"
description: "Pi-hole v6 DNS sinkhole that blocks ads and trackers for every device on the LAN"
icon: "🛡️"
features:
  - "Network-wide ad and tracker blocking"
  - "Settings declared as FTLCONF_* env vars"
  - "Per-client query analytics"
resource_usage: "~50-150MB RAM"
---

# Pi-hole (Docker)

Pi-hole v6 serving DNS on port 53 of the host for the whole LAN. Run it on an always-on host that doesn't depend on anything else in the homelab: when it is down, devices that only have Pi-hole as their DNS server can't resolve anything.

## Quick Start

```bash
cp .env.example .env    # optional: setup.sh creates it and generates a password
./setup.sh
./setup.sh test
```

`setup.sh` creates `.env`, frees port 53 (see below), starts the container and waits for the web UI.

Then:

1. Open `http://<host-ip>:8110/admin/` and log in with `PIHOLE_PASSWORD` from `.env`.
2. Add blocklists under **Lists**, then run **Tools → Update Gravity**.
3. In your router's **DHCP server** settings (not the WAN/internet DNS), set `<host-ip>` as the DNS server.

## Configuration

`.env`:

| Variable | Default | Purpose |
|---|---|---|
| `PIHOLE_PASSWORD` | generated | Admin UI password |
| `PIHOLE_WEB_PORT` | `8110` | Host port for the web UI |
| `PIHOLE_UPSTREAMS` | `"1.1.1.1;1.0.0.1"` | Upstream resolvers (keep the quotes) |
| `TZ` | `UTC` | Timezone for logs |

Pi-hole v6 reads any `pihole.toml` key from an `FTLCONF_<section>_<key>` env var; `docker-compose.yml` sets the password, upstreams, `dns.listeningMode=ALL` (queries arrive through Docker's bridge, so none look local) and turns off the built-in NTP server. Keys set by env are read-only in the UI. Everything else — blocklists, allow/deny lists, local DNS records — is managed in the UI and stored in `./etc-pihole`.

The v5 variables (`WEBPASSWORD`, `SERVERIP`, `PIHOLE_DNS_`, `DNSMASQ_LISTENING`, `REV_SERVER*`) are ignored by v6.

## Port 53 and systemd-resolved

On Ubuntu/Debian, systemd-resolved's stub listener holds `127.0.0.53:53`, which stops Docker from publishing port 53. `setup.sh` turns off **only the stub**:

- writes `/etc/systemd/resolved.conf.d/10-no-stub-listener.conf` (`DNSStubListener=no`)
- points `/etc/resolv.conf` at `/run/systemd/resolve/resolv.conf` (previous link saved as `/etc/resolv.conf.pre-pihole`)

The host keeps resolving through resolved with the DNS servers it gets from DHCP. To undo: delete the drop-in, restore the old `/etc/resolv.conf` link, `sudo systemctl restart systemd-resolved`.

## Router DNS: what to hand out

| DHCP DNS servers | Blocking | When the Pi-hole host is down |
|---|---|---|
| Pi-hole only (or Pi-hole in both fields) | Everything | No DNS until it's back |
| Pi-hole + a public resolver | Most; some leak, since many clients query both servers | Keeps working |

Some routers fill a blank secondary field with their own address or the ISP's DNS, which leaks queries; entering the Pi-hole IP in both fields prevents that.

## Commands

```bash
./setup.sh            # setup (default)
./setup.sh start | stop | restart | logs | shell | status
./setup.sh test       # resolve, block and web UI checks
./setup.sh gravity    # re-download blocklists
./setup.sh update     # pull the pinned image and recreate
```

## Backup

**Settings → Teleporter** exports settings, lists and local records as one archive, or back up `./etc-pihole` (stop the container first for a consistent `gravity.db`).

## Troubleshooting

- **`address already in use` on port 53** → something else holds port 53: `sudo ss -lntup 'sport = :53'`.
- **Query log shows only one client** → DNS is going through the router; point the router's DHCP DNS at Pi-hole instead of its WAN DNS.
- **A site broke** → find the blocked domain in the query log and allow it.
- **Devices still see ads** → they use hardcoded DNS or DNS-over-HTTPS (browsers, smart TVs).
