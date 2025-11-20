#!/bin/bash
set -e

# Prepare the OS for Kubernetes installation
# Update IPv4 Address .
# Prompt for IPv4 address (accepts either A.B.C.D or A.B.C.D/PP)
prompt_ip() {
    local ip cidr addr prefix
    while :; do
        read -rp "Enter IPv4 address (you may include /CIDR, e.g. 192.168.1.10/24): " ip
        # extract addr and optional prefix
        if [[ "$ip" == */* ]]; then
            addr="${ip%%/*}"
            prefix="${ip##*/}"
        else
            addr="$ip"
            prefix=""
        fi

        # validate IPv4 address
        IFS=. read -r o1 o2 o3 o4 <<<"$addr"
        if [[ -z "$o1" || -z "$o4" ]]; then
            echo "Invalid IPv4 address format."
            continue
        fi
        valid=true
        for o in $o1 $o2 $o3 $o4; do
            if ! [[ $o =~ ^[0-9]+$ ]] || (( o < 0 || o > 255 )); then
                valid=false
                break
            fi
        done
        if ! $valid; then
            echo "Invalid IPv4 address octets."
            continue
        fi

        if [[ -n "$prefix" ]]; then
            if ! [[ $prefix =~ ^[0-9]+$ ]] || (( prefix < 0 || prefix > 32 )); then
                echo "Invalid prefix length (must be 0-32)."
                continue
            fi
            echo "$addr/$prefix"
            return 0
        fi

        # ask for prefix if not provided
        while :; do
            read -rp "Enter prefix length for $addr (e.g. 24): " prefix
            if [[ $prefix =~ ^[0-9]+$ ]] && (( prefix >= 0 && prefix <= 32 )); then
                echo "$addr/$prefix"
                return 0
            fi
            echo "Invalid prefix length."
        done
    done
}

# Prompt for a single IPv4 (used for gateway and DNS entries)
prompt_single_ip() {
    local ip
    while :; do
        read -rp "$1" ip
        IFS=. read -r o1 o2 o3 o4 <<<"$ip"
        if [[ -z "$o1" || -z "$o4" ]]; then
            echo "Invalid IPv4 address format."
            continue
        fi
        valid=true
        for o in $o1 $o2 $o3 $o4; do
            if ! [[ $o =~ ^[0-9]+$ ]] || (( o < 0 || o > 255 )); then
                valid=false
                break
            fi
        done
        if ! $valid; then
            echo "Invalid IPv4 address octets."
            continue
        fi
        echo "$ip"
        return 0
    done
}

# Prompt for DNS (allow comma-separated list)
prompt_dns() {
    local dns raw valid_dns entry
    while :; do
        read -rp "Enter DNS servers (comma-separated, e.g. 8.8.8.8,1.1.1.1): " raw
        # normalize commas/spaces to comma
        dns="$(echo "$raw" | tr ' ' ',' | sed 's/,,*/,/g' | sed 's/^,//;s/,$//')"
        valid_dns=true
        IFS=, read -ra entries <<<"$dns"
        for entry in "${entries[@]}"; do
            IFS=. read -r o1 o2 o3 o4 <<<"$entry"
            if [[ -z "$o1" || -z "$o4" ]]; then valid_dns=false; break; fi
            for o in $o1 $o2 $o3 $o4; do
                if ! [[ $o =~ ^[0-9]+$ ]] || (( o < 0 || o > 255 )); then
                    valid_dns=false
                    break 2
                fi
            done
        done
        if $valid_dns && [[ -n "$dns" ]]; then
            echo "$dns"
            return 0
        fi
        echo "Invalid DNS entry(ies)."
    done
}

# Gather values
echo "[INFO] Prompting for IPv4 address (with optional CIDR)"
IP_CIDR=$(prompt_ip)
echo "[INFO] Prompting for default gateway IPv4 address"
GATEWAY=$(prompt_single_ip "Enter gateway IPv4 address (e.g. 192.168.1.1): ")
echo "[INFO] Prompting for DNS server list"
DNS_LIST=$(prompt_dns)

# Ensure connection exists (create if missing)
echo "[INFO] Checking if NetworkManager connection 'ens192' exists; will create if missing"
if ! nmcli connection show "ens192" >/dev/null 2>&1; then
    echo "[INFO] Creating NetworkManager ethernet connection 'ens192' bound to interface ens192"
    sudo nmcli connection add type ethernet ifname ens192 con-name ens192 || true
fi

# Apply IPv4 configuration
echo "[INFO] Applying IPv4 manual configuration to 'ens192' (address, gateway, DNS)"
sudo nmcli connection modify "ens192" ipv4.addresses "$IP_CIDR" ipv4.gateway "$GATEWAY" ipv4.dns "$DNS_LIST" ipv4.method manual

# Bring connection up
echo "[INFO] Bringing up NetworkManager connection 'ens192' (will reload NM and retry on failure)"
sudo nmcli connection up "ens192" || (sudo nmcli connection reload && sudo nmcli connection up "ens192")

echo "Configured ens192 with $IP_CIDR gateway $GATEWAY dns $DNS_LIST"
# 1. time sync
echo "[INFO] Installing chrony and enabling time synchronization service"
sudo dnf -y install chrony && sudo systemctl enable --now chronyd

# 2. disable swap (required)
echo "[INFO] Disabling swap immediately"
sudo swapoff -a
echo "[INFO] Commenting out swap entries in /etc/fstab to keep swap disabled after reboot"
sudo sed -ri 's/^[^#].*swap.*/# &/' /etc/fstab

# 3. SELinux: permissive is safest across CNIs (enforcing also works with proper policies)
echo "[INFO] Setting SELinux to permissive mode for current session (ignore if already permissive)"
sudo setenforce 0 || true
echo "[INFO] Persisting SELinux mode as permissive in /etc/selinux/config"
sudo sed -ri 's/^SELINUX=.*/SELINUX=permissive/' /etc/selinux/config

# 4. Kernel modules & sysctl for Kubernetes networking
echo "[INFO] Writing required kernel modules to /etc/modules-load.d/k8s.conf"
sudo tee /etc/modules-load.d/k8s.conf >/dev/null <<'EOF'
overlay
br_netfilter
EOF
echo "[INFO] Loading kernel module: overlay"
sudo modprobe overlay
echo "[INFO] Loading kernel module: br_netfilter"
sudo modprobe br_netfilter

echo "[INFO] Writing Kubernetes-related sysctl settings to /etc/sysctl.d/99-kubernetes-cri.conf"
sudo tee /etc/sysctl.d/99-kubernetes-cri.conf >/dev/null <<'EOF'
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
echo "[INFO] Applying sysctl settings from all config files"
sudo sysctl --system

# 5. Set up Hostname
# prompt for hostname (or accept first script argument) and apply it
NODE_HOSTNAME="${1:-}"
while [ -z "$NODE_HOSTNAME" ]; do
    echo "[INFO] Prompting for desired hostname"
    read -rp "Enter desired hostname: " NODE_HOSTNAME
done

# basic validation: alphanumeric and hyphens, cannot start/end with hyphen, max 253 chars
if ! printf '%s' "$NODE_HOSTNAME" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9-]{0,251}[A-Za-z0-9])?$'; then
    echo "Invalid hostname: '$NODE_HOSTNAME'" >&2
    echo "Allowed: letters, digits, hyphens; cannot start/end with hyphen; max 253 chars" >&2
    exit 1
fi

echo "[INFO] Setting system hostname to '$NODE_HOSTNAME'"
sudo hostnamectl set-hostname "$NODE_HOSTNAME"

# ensure /etc/hosts contains an entry for the hostname
echo "[INFO] Ensuring /etc/hosts has an entry for '$NODE_HOSTNAME'"
if ! grep -qE "^[0-9.]+\s+.*\b${NODE_HOSTNAME}\b" /etc/hosts; then
    echo "[INFO] Adding 127.0.0.1 mapping for '$NODE_HOSTNAME' to /etc/hosts"
    echo "127.0.0.1 ${NODE_HOSTNAME} localhost" | sudo tee -a /etc/hosts >/dev/null
fi

# 6. Disable firewall (for simplicity; in production, configure appropriately)
echo "[INFO] Disabling and stopping firewalld (adjust in production environments)"
sudo systemctl disable --now firewalld

# 7. Install container runtime (containerd)
echo "[INFO] Installing containerd runtime via dnf"
#sudo usermod -a -G docker $USER
sudo dnf install -y yum-utils
sudo yum-config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
sudo dnf install -y containerd.io
echo "[INFO] Creating containerd configuration directory /etc/containerd"
sudo mkdir -p /etc/containerd
echo "[INFO] Generating default containerd config to /etc/containerd/config.toml"
sudo containerd config default | sudo tee /etc/containerd/config.toml >/dev/null
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/g' /etc/containerd/config.toml
echo "[INFO] Enabling and starting containerd service"
sudo systemctl enable --now containerd  
#sudo systemctl status containerd

