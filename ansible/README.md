# ⚙️ Ansible — Host Provisioning

[![Ansible](https://img.shields.io/badge/Ansible-EE0000?style=for-the-badge&logo=ansible&logoColor=white)](https://www.ansible.com/)

> **Builds the hosts this repo runs on: a k3s server (Docker, cluster tooling, optional NVIDIA GPU) and any number of k3s worker nodes, in one idempotent playbook.**

Run it on a freshly installed host and it is ready for the Docker and k3s stacks. Run it again on a working host and it only fixes drift.

---

## 🎯 What it does

`site.yml` has two plays:

| Play | Hosts | Roles |
|------|-------|-------|
| **Provision the k3s server** | `homelab_servers` | base, nvidia (if `nvidia_gpu`), docker, k3s, kubectl, kubeseal, helm, homelab |
| **Provision k3s workers** | `k3s_workers` | nvidia (if `nvidia_gpu`), docker, k3s (agent) |

| Role | What it manages |
|------|-----------------|
| **base** | Packages, Python modules (distro packages), timezone, locale, systemd-resolved, inotify limits, SSH hardening drop-in, firewall (UFW / firewalld) |
| **nvidia** | Ubuntu NVIDIA driver + NVIDIA container toolkit, for pods with `runtimeClassName: nvidia` |
| **docker** | Docker CE from Docker's package repository, `docker` group at a fixed GID, `daemon.json` (custom data root, NVIDIA runtime) |
| **k3s** | k3s server or agent, `config.yaml`, containerd AppArmor drop-in, flannel checksum fix, user kubeconfig (server) |
| **kubectl** | Standalone kubectl, only where k3s hasn't linked its own |
| **kubeseal** | kubeseal CLI at `kubeseal_version` |
| **helm** | Helm at `helm_version`, plus the chart repos used by the bootstrap infra |
| **homelab** | hostPath volume roots under `~/k3s-volumes`; optional repo checkout |

Network configuration (interfaces, DHCP, static addresses) is **not** managed: it stays with cloud-init / netplan on the host.

Workers get no `base` role, so their firewall, SSH and packages are left as installed.

---

## 🚀 Quick start

### Prerequisites

- Debian/Ubuntu (or RHEL/Fedora for everything except the `nvidia` role) with SSH key access and passwordless `sudo`.
- Ansible on your workstation, plus the collections the roles use:

```bash
pip install ansible-core
ansible-galaxy collection install ansible.posix community.general
```

### 1 — Inventory

Edit [`inventory.yml`](./inventory.yml):

```yaml
all:
  children:
    homelab_servers:
      hosts:
        homelab:
          ansible_host: 192.168.1.10
          ansible_user: homelab
    k3s_workers:
      hosts:
        worker-1:
          ansible_host: 192.168.1.11
          ansible_user: homelab
```

Per-host settings go in `host_vars/<host>.yml`, e.g. `nvidia_gpu: true` or extra `k3s_tls_san_extra` names.

### 2 — Run

```bash
ansible all -m ping                          # connectivity
ansible-playbook site.yml --check --diff     # dry run: what would change
ansible-playbook site.yml                    # everything
ansible-playbook site.yml --limit k3s_workers
ansible-playbook site.yml --tags docker
```

Check mode can't simulate the helm and kubeseal tarball installs (`unarchive`), so those show as skipped.

### Joining a new worker

The agent needs the server's join token (`/var/lib/rancher/k3s/server/node-token`). Put it in the vault as `k3s_token`, then:

```bash
ansible-playbook site.yml --limit worker-1 -e @group_vars/vault.yml --ask-vault-pass
```

An agent that's already installed doesn't need the token.

---

## 📁 Structure

```
ansible/
├── ansible.cfg
├── inventory.yml          # hosts, groups, k3s version (tracked by Renovate)
├── group_vars/
│   ├── all.yml            # shared settings and tool versions
│   └── vault.yml          # encrypted secrets, loaded only on request
├── host_vars/
│   └── homelab.yml        # server: NVIDIA GPU, extra TLS SANs
├── site.yml
└── roles/
    ├── base/  nvidia/  docker/  k3s/
    └── kubectl/  kubeseal/  helm/  homelab/
```

---

## ⚙️ Configuration

Shared settings live in [`group_vars/all.yml`](./group_vars/all.yml); role defaults in `roles/*/defaults/main.yml`.

| Variable | Default | Purpose |
|----------|---------|---------|
| `firewall_rules` | SSH, HTTP(S), k3s API, service range, pod + service CIDRs | Each rule takes `port`/`proto`, `from`, or both. Workers in the inventory are added automatically for flannel VXLAN (8472/udp) |
| `docker_gid` | `988` | `docker` group GID on every node; manifests that mount the Docker socket use it in `supplementalGroups` |
| `nvidia_gpu` | `false` | Install the NVIDIA stack and register the Docker runtime |
| `k3s_role` | `server` | `agent` for `k3s_workers` (set in the inventory) |
| `k3s_flannel_iface` | `eth0` | NIC used for VXLAN; set it when the node has more than one |
| `k3s_node_labels` | `[]` | e.g. `homelab/role=worker` |
| `k3s_tls_san_extra` | `[]` | Extra API server certificate names (server) |
| `k3s_disable_apparmor` | `true` | containerd drop-in, see below |
| `kubeseal_version`, `helm_version`, `k3s_version` | pinned | Bumped by Renovate |
| `homelab_clone_repo` | `false` | Clone this repo on the server (the cluster syncs from git through ArgoCD anyway) |

### Secrets

`group_vars/vault.yml` is Ansible Vault–encrypted and **not** loaded automatically, so ordinary runs need no vault password. Pass it to the runs that need a secret:

```bash
ansible-vault edit group_vars/vault.yml
ansible-playbook site.yml -e @group_vars/vault.yml --ask-vault-pass
```

| Vault variable | Used for |
|----------------|----------|
| `k3s_token` | Installing a new k3s agent |
| `forgejo_registry_token` | `registries.yaml`: cluster-wide pulls from the Forgejo registry (skipped when unset) |

---

## 🧹 k3s node settings

### Image garbage collection — `image-gc-high-threshold=70` / `low=60`

The kubelet's defaults (85 / 80) sit right next to the 90% `nodefs` eviction threshold, so a filling disk shows up as evicted pods before any image is reclaimed. The node disks also hold hostPath volumes (server) and large CI images (workers). At 70 / 60 unreferenced images go first; images in use are never removed, and the worst case is a re-pull.

### Reserved resources

`kube-reserved` / `system-reserved` fence off 256 MiB each, and `eviction-hard=memory.available<200Mi` lets the kubelet evict a pod before the OOM killer picks a victim.

### AppArmor (Ubuntu 26.04)

With AppArmor 5, pods get a stacked profile whose signal rules don't match, so processes inside one pod can't signal each other (Postgres hangs on shutdown and vacuum). The containerd drop-in runs pods without an AppArmor profile; the host and Docker keep it.

### Flannel VXLAN checksum offload

With tx checksum offload on `flannel.1`, traffic that kube-proxy SNATs into the tunnel (e.g. a Docker container reaching a ClusterIP on another node) arrives corrupted. A udev rule turns the offload off whenever k3s recreates the interface.

### Applying a change

A changed `config.yaml` or containerd drop-in restarts k3s (`k3s-agent` on workers). Running pods keep running; the API is unavailable for a few seconds on the server.

### Upgrades

The role installs `k3s_version` on new nodes but never upgrades a running one, because Kubernetes doesn't support skipping minor versions. It prints a warning when a node runs something else. Upgrade one minor version at a time, server first.

---

## 🔍 Troubleshooting

| Issue | Fix |
|-------|-----|
| `couldn't resolve module/action 'sysctl'` | Install the collections: `ansible-galaxy collection install ansible.posix community.general` |
| `GID 988 belongs to group ...` | Another system group took the docker GID before Docker was installed. Stop that group's service, `groupmod -g <free gid> <group>`, `chgrp` its files, rerun |
| `Set k3s_token ... to install an agent` | New worker: add `k3s_token` to the vault and pass `-e @group_vars/vault.yml --ask-vault-pass` |
| GPU pods fail after the first run | The driver needs a reboot; the play prints a reminder when it installs one |
| Debug a role | `ansible-playbook site.yml --tags <role> --limit <host> -vvv` |

---

## 🔗 References

- [Ansible documentation](https://docs.ansible.com/)
- [k3s configuration](https://docs.k3s.io/installation/configuration)
- [Docker Engine on Ubuntu](https://docs.docker.com/engine/install/ubuntu/)
- [NVIDIA container toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html)
- [Sealed Secrets](https://github.com/bitnami-labs/sealed-secrets)

---

<div align="center">

**[⬅️ Back to main README](../README.md)** ⋅ **[🐳 Docker stack →](../docker/README.md)** ⋅ **[☸️ k3s stack →](../k3s/README.md)**

</div>
