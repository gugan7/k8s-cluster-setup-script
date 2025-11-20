# Kubernetes Cluster Deployment (kubeadm + containerd + Calico)

This guide documents how to deploy a Kubernetes cluster using the scripts in this folder on RHEL-compatible Linux (Rocky/Alma/CentOS Stream 9) with containerd and Calico networking.

It’s based on these scripts:
- `1-k8s-hosts.sh` — append host entries for all nodes
- `2-k8s-os-prep.sh` — OS/network prep, containerd install and configuration
- `3-k8s-install-packages.sh` — install kubelet, kubeadm, kubectl (v1.34 repo)
- `4-k8s-init-control-plane.sh` — initialize the first control-plane and install Calico
- `post-kubernetes-setup.sh` — enforce NoSchedule taint on control-plane nodes (optional)

There is also a bundled `calico.yaml` manifest in this directory you can use instead of downloading at runtime (useful for limited internet).

> Assumptions: Network interface name is `ens192`. Adjust if your NIC differs.

---

## Topology and versions

- Example host mappings (customize as needed):
  - cp1: 192.168.1.151
  - cp2: 192.168.1.152
  - cp3: 192.168.1.153
  - w1:  192.168.1.154
  - w2:  192.168.1.155
  - w3:  192.168.1.156
- Container runtime: containerd
- Kubernetes packages: from `pkgs.k8s.io` stable v1.34 repo
- CNI: Calico v3.30.4
- Cluster Pod CIDR: `10.244.0.0/16` (set by `kubeadm init`)

> For HA with multiple control-plane nodes you normally use a load-balanced virtual IP as the `--control-plane-endpoint`. The provided scripts use the first control-plane’s IP.

---

## Prerequisites

- Fresh RHEL-compatible Linux on each node with sudo access and internet connectivity
- Unique hostname per node
- Time synchronized (script installs and enables `chrony`)
- Swap disabled (script will disable and comment fstab)
- SELinux set to Permissive (script enforces permissive for simplicity)
- Firewalld disabled (script disables; in production, replace with explicit rules)
- Outbound HTTP/HTTPS to fetch packages and Calico manifest

If your network interface isn’t `ens192`, note the name (e.g., `ens160`, `eth0`) and update calls to `nmcli`/connection names as needed (see OS prep section).

---

## Script overview and what they do

### 1) `1-k8s-hosts.sh`
Appends node name to IP mappings to `/etc/hosts` on the local machine:
- cp1..cp3 and w1..w3 with the example IPs above.
Run this on all nodes so they can resolve each other by short hostname.

### 2) `2-k8s-os-prep.sh`
Interactive OS and networking preparation per node:
- Prompts for IPv4/CIDR, default gateway, and DNS list, and configures a NetworkManager connection named `ens192` with static IPv4
- Installs and enables `chronyd`
- Disables swap immediately and comments swap entries in `/etc/fstab`
- Sets SELinux to Permissive (runtime and persistent)
- Loads kernel modules `overlay`, `br_netfilter`; writes sysctl for forwarding/bridge
- Prompts and sets hostname, ensures `/etc/hosts` contains a localhost mapping
- Disables and stops firewalld
- Installs containerd (via Docker CE repo), writes `/etc/containerd/config.toml`, sets `SystemdCgroup = true`, and enables/starts containerd

You can pass the desired hostname as the first argument to avoid the prompt:
```
sudo bash 2-k8s-os-prep.sh my-hostname
```

### 3) `3-k8s-install-packages.sh`
- Adds Kubernetes v1.34 stable repo from `pkgs.k8s.io`
- Installs `kubelet`, `kubeadm`, `kubectl`
- Enables and starts `kubelet`

### 4) `4-k8s-init-control-plane.sh`
Run only on the first control-plane node:
- Prompts for the control-plane IP and validates IPv4 format
- Runs `kubeadm init` with:
  - `--control-plane-endpoint=<IP>:6443`
  - `--pod-network-cidr=10.244.0.0/16`
  - `--upload-certs`
- Configures kubeconfig for the invoking user
- Saves the worker join command to `/root/kubeadm-join-worker.sh`
- Downloads and applies Calico manifest `v3.30.4`

If you prefer offline or pinned apply, use the bundled manifest instead:
```
kubectl apply -f ./calico.yaml
```

### 5) `post-kubernetes-setup.sh` (optional)
- Applies/overwrites NoSchedule taints on cp1..cp3 to ensure only workers run user workloads
- Note: kubeadm already taints control-plane nodes by default; this makes it explicit/idempotent for the listed names.

---

## Step-by-step deployment

Repeat the steps for each node where noted. SSH into each Linux node and run commands locally on the node.

1) All nodes: add hosts file entries
```
sudo bash 1-k8s-hosts.sh
```

2) All nodes: OS prep and containerd
```
sudo bash 2-k8s-os-prep.sh
# Answer prompts for IP/CIDR, Gateway, DNS, and hostname (or pass hostname as arg)
```

3) All nodes: install Kubernetes packages
```
sudo bash 3-k8s-install-packages.sh
```

4) First control-plane only: initialize cluster and install Calico
```
sudo bash 4-k8s-init-control-plane.sh
# Enter the control-plane node IP when prompted (or VIP if using a load balancer)
```
After completion, the script writes the worker join command to `/root/kubeadm-join-worker.sh` on this node and applies Calico.

5) Worker nodes: join the cluster
- On the control-plane, view the saved command:
```
sudo cat /root/kubeadm-join-worker.sh
```
- Run the printed command on each worker node. It looks like:
```
sudo kubeadm join <CP_IP>:6443 --token <token> \
  --discovery-token-ca-cert-hash sha256:<hash>
```
If the token expires, reissue on the control-plane:
```
sudo kubeadm token create --print-join-command
```

6) Optional: additional control-plane nodes
If you plan a multi-control-plane cluster, you need a certificate key. If you didn’t save it from the init output, generate a new one on the existing control-plane:
```
sudo kubeadm init phase upload-certs --upload-certs
```
This prints a certificate key. Then generate a control-plane join command:
```
sudo kubeadm token create --print-join-command
```
Run the join on the new control-plane node with the `--control-plane` flag and the certificate key, for example:
```
sudo kubeadm join <CP_IP>:6443 --token <token> \
  --discovery-token-ca-cert-hash sha256:<hash> \
  --control-plane --certificate-key <cert-key>
```

7) Optional: re-apply control-plane taints
```
sudo bash post-kubernetes-setup.sh
```

---

## Validate the cluster

Run these on the control-plane where kubeconfig is set up (or on any node where you copy `/etc/kubernetes/admin.conf` to `$HOME/.kube/config`).

- Nodes should become Ready:
```
kubectl get nodes -o wide
```

- System pods should be running (Calico, CoreDNS, kube-proxy, etc.):
```
kubectl get pods -A
```

- Quick smoke test:
```
kubectl create deploy nginx --image=nginx:1.25-alpine
kubectl expose deploy nginx --port=80 --target-port=80 --type=ClusterIP
kubectl get svc,pod -o wide
```

---

## Calico and Pod CIDR note (important)
`kubeadm init` is configured with `--pod-network-cidr=10.244.0.0/16`. Ensure that Calico uses the same Pod CIDR. The provided script fetches Calico’s standard manifest. In some Calico versions, the default IPPool is `192.168.0.0/16`.

If your pods stay Pending or networking looks wrong, align the CIDR one of these ways:
- Easiest: change the `kubeadm init` `--pod-network-cidr` to match Calico’s default (e.g., `192.168.0.0/16`).
- Or edit the Calico manifest before applying to set the IPPool to `10.244.0.0/16`, then apply it.

After changing, if already applied, delete and recreate the Calico IPPool or reinstall Calico following official guidance.

---

## Troubleshooting

- kubelet not Ready
  - Check services: `systemctl status kubelet containerd`
  - Inspect logs: `journalctl -u kubelet -f` and `journalctl -u containerd -f`
  - Verify cgroups: ensure `/etc/containerd/config.toml` has `SystemdCgroup = true`
- Networking issues / Pods Pending
  - Ensure Calico pods are Running: `kubectl -n kube-system get pods -l k8s-app=calico-node`
  - Confirm Pod CIDR alignment between kubeadm and Calico (see note above)
  - Confirm required kernel modules and sysctls are loaded (script handles this)
  - Firewalld is disabled by the script; if you re-enable it, open required ports
- Token expired
  - Recreate: `kubeadm token create --print-join-command`
- SELinux enforcing
  - The script sets Permissive. If you keep Enforcing, ensure the proper policies are in place for your CNI and container runtime
- Wrong NIC name / no connectivity
  - Update `nmcli` connection name and `ifname` within `2-k8s-os-prep.sh` to match your interface

---

## Resetting a node (cleanup)
If you need to rebuild:
```
sudo kubeadm reset -f
sudo rm -rf ~/.kube /etc/cni/net.d /var/lib/cni /var/lib/kubelet/pki
sudo systemctl restart containerd
```
Then rerun the scripts as needed.

---

## Notes
- In production, replace the firewalld disablement with explicit, least-privilege firewall rules.
- For multi-control-plane HA, use a load balancer or virtual IP for `--control-plane-endpoint`.
- Keep Kubernetes and Calico versions in sync with your organization’s tested matrix.

---

## Quick reference: run order

- On every node:
  - `sudo bash 1-k8s-hosts.sh`
  - `sudo bash 2-k8s-os-prep.sh` (or `sudo bash 2-k8s-os-prep.sh <hostname>`)
  - `sudo bash 3-k8s-install-packages.sh`
- On first control-plane only:
  - `sudo bash 4-k8s-init-control-plane.sh`
- On each worker:
  - Run the join command from `/root/kubeadm-join-worker.sh` (generated on the control-plane)
- Optional:
  - `sudo bash post-kubernetes-setup.sh`

If you need anything customized (interface names, CIDR, HA endpoint), adjust the scripts accordingly before running.
