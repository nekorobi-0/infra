#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
export KUBECONFIG=/etc/kubernetes/admin.conf

package_version=1.35.9-1.1
k8s_version=v1.35.9
cri_socket=unix:///run/containerd/containerd.sock

apt_install() {
  apt-get -o DPkg::Lock::Timeout=120 -o Acquire::Retries=3 "$@"
}

set_node_ip() {
  printf 'KUBELET_EXTRA_ARGS=--node-ip=%s\n' "$1" > /etc/default/kubelet
}

case "$1" in
  install)
    if [[ ! -f /etc/kubernetes/.atlantis-runtime ]]; then
      apt_install update
      apt_install install -y ca-certificates curl gpg containerd conntrack iptables
      install -d -m 0755 /etc/apt/keyrings /etc/containerd /etc/kubernetes
      curl -fsSL --retry 3 https://pkgs.k8s.io/core:/stable:/v1.35/deb/Release.key |
        gpg --batch --yes --dearmor -o /etc/apt/keyrings/kubernetes.gpg
      echo 'deb [signed-by=/etc/apt/keyrings/kubernetes.gpg] https://pkgs.k8s.io/core:/stable:/v1.35/deb/ /' \
        > /etc/apt/sources.list.d/kubernetes.list
      apt_install update
      apt_install install -y "kubelet=$package_version" "kubeadm=$package_version" "kubectl=$package_version"
      apt-mark hold kubelet kubeadm kubectl

      cat > /etc/containerd/config.toml <<'CONTAINERD'
version = 3

[plugins.'io.containerd.cri.v1.runtime']
  disable_apparmor = true

[plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.runc]
  runtime_type = 'io.containerd.runc.v2'

[plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.runc.options]
  SystemdCgroup = true
CONTAINERD
      cat > /etc/sysctl.d/99-kubernetes.conf <<'SYSCTL'
net.ipv4.ip_forward = 1
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
SYSCTL
      sysctl -p /etc/sysctl.d/99-kubernetes.conf
      systemctl enable --now containerd kubelet
      systemctl restart containerd
      touch /etc/kubernetes/.atlantis-runtime
    fi
    ;;

  load-balancer)
    index=$2
    vip=$3
    if ! command -v keepalived >/dev/null || ! command -v haproxy >/dev/null; then
      apt_install install -y haproxy keepalived
    fi
    cat > /etc/haproxy/haproxy.cfg <<'HAPROXY'
global
    user haproxy
    group haproxy

defaults
    mode tcp
    timeout connect 3s
    timeout client 10m
    timeout server 10m

listen kubernetes-api
    bind :8443
    option tcp-check
    default-server inter 2s fall 2 rise 2
    server controll00 10.2.1.201:6443 check
    server controll01 10.2.1.202:6443 check
    server controll02 10.2.1.203:6443 check
HAPROXY
    {
      cat <<VRRP
vrrp_instance KUBERNETES_API {
    state BACKUP
    interface eth0
    virtual_router_id 207
    priority $((150 - 10 * index))
    advert_int 1
    unicast_src_ip 10.2.1.$((201 + index))
    unicast_peer {
VRRP
      for peer in 0 1 2; do
        if [[ $peer != "$index" ]]; then
          printf '        10.2.1.%s\n' "$((201 + peer))"
        fi
      done
      cat <<VRRP
    }
    virtual_ipaddress {
        $vip/32 dev eth0
    }
    track_process {
        haproxy
    }
}
vrrp_track_process haproxy {
    process haproxy
}
VRRP
    } > /etc/keepalived/keepalived.conf
    haproxy -c -f /etc/haproxy/haproxy.cfg
    keepalived --config-test
    systemctl enable haproxy keepalived
    systemctl restart haproxy keepalived
    ;;

  init)
    node_ip=$2
    vip=$3
    if [[ ! -s /etc/kubernetes/admin.conf ]]; then
      set_node_ip "$node_ip"
      kubeadm init --kubernetes-version "$k8s_version" --apiserver-advertise-address "$node_ip" \
        --control-plane-endpoint "$vip:8443" --pod-network-cidr 10.244.0.0/16 \
        --cri-socket "$cri_socket" --ignore-preflight-errors=SystemVerification --skip-token-print
    fi
    manifest=$(mktemp)
    trap 'rm -f "$manifest"' EXIT
    curl -fsSL --retry 3 -o "$manifest" https://github.com/flannel-io/flannel/releases/download/v0.29.0/kube-flannel.yml
    printf '%s  %s\n' 7d26cd507c544cadf9efc2f13f48e9820bc2e593cdd0ea3149f3649c50799b5e "$manifest" | sha256sum -c
    kubectl --request-timeout=30s apply -f "$manifest"
    ;;

  joined)
    [[ -s /etc/kubernetes/kubelet.conf ]] && systemctl is-active --quiet kubelet || exit 1
    if [[ $2 == control-plane ]]; then
      [[ -s /etc/kubernetes/manifests/etcd.yaml ]]
    fi
    ;;

  join-command)
    command=$(kubeadm token create --ttl 30m --print-join-command)
    if [[ $2 == control-plane ]]; then
      key=$(kubeadm init phase upload-certs --upload-certs | tail -1)
      [[ $key =~ ^[a-f0-9]{64}$ ]]
      command+=" --control-plane --certificate-key $key"
    fi
    printf '%s --cri-socket %s\n' "$command" "$cri_socket"
    ;;

  join)
    set_node_ip "$3"
    ;;

  verify)
    nodes=(k8s-controll00 k8s-controll01 k8s-controll02 k8s-worker00 k8s-worker01 k8s-worker02)
    kubectl wait --for=condition=Ready --timeout=7m nodes "${nodes[@]}"
    kubectl -n kube-flannel rollout status daemonset/kube-flannel-ds --timeout=3m
    kubectl -n kube-system rollout status deployment/coredns --timeout=3m
    kubectl get nodes -o wide
    ;;

  *) exit 64 ;;
esac
