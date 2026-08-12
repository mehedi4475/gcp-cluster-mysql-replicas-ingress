#!/bin/bash
# প্রতিটি VM বুট হলে এই স্ক্রিপ্ট চলবে — kubeadm এর পূর্বশর্ত সেটআপ।
# তোমার আগের কাজ করা setup অনুযায়ী (v1.31, containerd, conntrack, swap off)।
set -euxo pipefail

# ১) swap বন্ধ — kubelet swap চললে কাজ করে না
swapoff -a
sed -i '/ swap / s/^/#/' /etc/fstab

# ২) kernel module ও sysctl (bridge networking)
cat <<EOF | tee /etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF
modprobe overlay
modprobe br_netfilter

cat <<EOF | tee /etc/sysctl.d/k8s.conf
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system

# ৩) containerd (container runtime)
apt-get update
apt-get install -y containerd conntrack apt-transport-https ca-certificates curl gpg
mkdir -p /etc/containerd
containerd config default | tee /etc/containerd/config.toml
# systemd cgroup driver (kubelet এর সাথে মিল রাখতে)
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
systemctl restart containerd
systemctl enable containerd

# ৪) kubeadm, kubelet, kubectl (v1.31)
K8S_VERSION="1.31"
mkdir -p /etc/apt/keyrings
curl -fsSL https://pkgs.k8s.io/core:/stable:/v${K8S_VERSION}/deb/Release.key | \
  gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v${K8S_VERSION}/deb/ /" | \
  tee /etc/apt/sources.list.d/kubernetes.list
apt-get update
apt-get install -y kubelet kubeadm kubectl
apt-mark hold kubelet kubeadm kubectl
systemctl enable kubelet

echo "kubeadm prerequisites ready" > /tmp/k8s-ready
