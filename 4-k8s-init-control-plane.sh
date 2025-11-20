#!/bin/bash
# Bootstrap the control plane node
# Prompt for control plane IP and validate

echo "=============================="
echo "ONLY RUN THIS ON THE CONTROL PLANE NODE!"
echo "=============================="

read -rp "Enter control plane host IP address: " CP_IP

valid_ip() {
    local ip=$1
    local IFS=.
    local -a octets
    read -r -a octets <<< "$ip"
    [[ ${#octets[@]} -eq 4 ]] || return 1
    for o in "${octets[@]}"; do
        [[ $o =~ ^[0-9]+$ ]] || return 1
        (( o >= 0 && o <= 255 )) || return 1
    done
    return 0
}

while ! valid_ip "$CP_IP"; do
    echo "Invalid IPv4 address. Please enter a valid control plane IP."
    read -rp "Enter control plane host IP address: " CP_IP
done

# Bootstrap the control plane node
sudo kubeadm init \
    --control-plane-endpoint="$CP_IP:6443" \
    --pod-network-cidr=10.244.0.0/16 \
    --upload-certs

# Configure kubeconfig for the invoking user (or root if none)
TARGET_USER=${SUDO_USER:-$(whoami)}
TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
sudo mkdir -p "$TARGET_HOME/.kube"
sudo cp -i /etc/kubernetes/admin.conf "$TARGET_HOME/.kube/config"
sudo chown "$(id -u $TARGET_USER):$(id -g $TARGET_USER)" "$TARGET_HOME/.kube/config"

# Save join command(s)
sudo kubeadm token create --print-join-command > /root/kubeadm-join-worker.sh
sudo chmod +x /root/kubeadm-join-worker.sh

echo "Control plane bootstrapped. Worker join command saved to /root/kubeadm-join-worker.sh"
echo "If you plan to add additional control-plane nodes, retrieve the certificate key from the kubeadm init output or re-run 'kubeadm init phase upload-certs --upload-certs' to get the certificate key."

# Install Calico network plugin
curl -O https://raw.githubusercontent.com/projectcalico/calico/v3.30.4/manifests/calico.yaml
kubectl apply -f calico.yaml


