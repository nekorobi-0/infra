#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
export KUBECONFIG=/etc/kubernetes/admin.conf

package_version=1.35.9-1.1
k8s_version=v1.35.9
cri_socket=unix:///run/containerd/containerd.sock
init_pending=/etc/kubernetes/.atlantis-init-pending
init_complete=/etc/kubernetes/.atlantis-init-complete
join_pending=/etc/kubernetes/.atlantis-join-pending
join_complete=/etc/kubernetes/.atlantis-join-complete

apt_install() {
  apt-get -o DPkg::Lock::Timeout=120 -o Acquire::Retries=3 "$@"
}

set_node_ip() {
  printf 'KUBELET_EXTRA_ARGS=--node-ip=%s\n' "$1" > /etc/default/kubelet
}

has_kubeadm_state() {
  [[ -e $init_pending || -e $init_complete || -e $join_pending || -e $join_complete ||
    -e /etc/kubernetes/admin.conf || -e /etc/kubernetes/kubelet.conf ||
    -e /etc/kubernetes/bootstrap-kubelet.conf || -e /etc/kubernetes/pki/ca.crt ||
    -e /var/lib/etcd/member || -e /var/lib/kubelet/config.yaml ]] ||
    compgen -G '/etc/kubernetes/manifests/*.yaml' >/dev/null
}

control_plane_health() {
  local node_ip=$1 node_name=$2 role
  local -a local_api=(kubectl --server="https://$node_ip:6443" --request-timeout=20s)
  "${local_api[@]}" get --raw=/readyz >/dev/null || return 1
  role=$("${local_api[@]}" get node "$node_name" \
    -o 'go-template={{range $key, $value := .metadata.labels}}{{if eq $key "node-role.kubernetes.io/control-plane"}}yes{{end}}{{end}}') || return 1
  [[ $role == yes ]] || return 1
  "${local_api[@]}" -n kube-system exec "etcd-$node_name" -- etcdctl \
    --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt \
    --cert=/etc/kubernetes/pki/etcd/healthcheck-client.crt \
    --key=/etc/kubernetes/pki/etcd/healthcheck-client.key endpoint health
}

finish_join() {
  if [[ $1 == control-plane ]]; then
    mv "$join_pending" "$join_complete"
  fi
}

configure_kube_proxy() {
  local current updated
  current=$(kubectl -n kube-system get configmap kube-proxy -o 'jsonpath={.data.config\.conf}')
  [[ -n $current ]]
  updated=$(printf '%s\n' "$current" | sed -E \
    -e 's/^(  maxPerCore:).*/\1 0/' \
    -e 's/^(  tcp(CloseWait|Established)Timeout:).*/\1 0s/')
  if [[ $updated == "$current" ]]; then
    return
  fi
  # These conntrack sysctls are owned by the Proxmox host kernel.
  {
    printf 'data:\n  config.conf: |\n'
    printf '%s\n' "$updated" | sed 's/^/    /'
  } | kubectl -n kube-system patch configmap kube-proxy --type=merge --patch-file=/dev/stdin
  kubectl -n kube-system rollout restart daemonset/kube-proxy
}

case "$1" in
  install)
    if [[ ${2:-} == worker ]] && ! command -v mount.nfs >/dev/null; then
      apt_install update
      apt_install install -y nfs-common
    fi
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
global_defs {
    enable_script_security
    script_user root
}
vrrp_script haproxy_ready {
    script "/usr/bin/systemctl is-active --quiet haproxy.service"
    interval 2
    timeout 1
    fall 2
    init_fail
}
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
    track_script {
        haproxy_ready
    }
}
VRRP
    } > /etc/keepalived/keepalived.conf
    haproxy -c -f /etc/haproxy/haproxy.cfg
    keepalived --config-test
    systemctl enable haproxy keepalived
    systemctl restart haproxy keepalived
    ;;

  kubeadm-state)
    if has_kubeadm_state; then
      printf 'existing\n'
    else
      printf 'fresh\n'
    fi
    ;;

  init)
    node_ip=$2
    vip=$3
    local_api=(kubectl --server="https://$node_ip:6443" --request-timeout=15s)
    if [[ -e $init_pending ]]; then
      echo 'kubeadm init was interrupted on CT 201. Inspect and recover it before retrying Atlantis apply.' >&2
      exit 1
    elif [[ -e $init_complete ]]; then
      "${local_api[@]}" get --raw=/readyz >/dev/null
    elif has_kubeadm_state; then
      # Adopt a cluster created by the previous script only after verifying the
      # local API and objects from the final phases of kubeadm init.
      if ! "${local_api[@]}" get --raw=/readyz >/dev/null ||
        ! "${local_api[@]}" -n kube-system get configmap kubeadm-config >/dev/null ||
        ! "${local_api[@]}" -n kube-system get deployment coredns >/dev/null ||
        ! "${local_api[@]}" -n kube-system get daemonset kube-proxy >/dev/null; then
        echo 'Found existing kubeadm state on CT 201 without a verifiable completed init. Recover it before retrying Atlantis apply.' >&2
        exit 1
      fi
      touch "$init_complete"
    else
      if [[ $4 != allow-fresh ]]; then
        echo 'CT 201 is missing kubeadm state. Refusing to initialize without checking its peers.' >&2
        exit 1
      fi
      touch "$init_pending"
      set_node_ip "$node_ip"
      kubeadm init --kubernetes-version "$k8s_version" --apiserver-advertise-address "$node_ip" \
        --control-plane-endpoint "$vip:8443" --pod-network-cidr 10.244.0.0/16 \
        --cri-socket "$cri_socket" --ignore-preflight-errors=SystemVerification --skip-token-print
      mv "$init_pending" "$init_complete"
    fi
    configure_kube_proxy
    manifest=$(mktemp)
    trap 'rm -f "$manifest"' EXIT
    curl -fsSL --retry 3 -o "$manifest" https://github.com/flannel-io/flannel/releases/download/v0.29.0/kube-flannel.yml
    printf '%s  %s\n' 7d26cd507c544cadf9efc2f13f48e9820bc2e593cdd0ea3149f3649c50799b5e "$manifest" | sha256sum -c
    kubectl --request-timeout=30s apply -f "$manifest"
    ;;

  join-state)
    if [[ $2 == worker ]]; then
      if [[ -s /etc/kubernetes/kubelet.conf ]] && systemctl is-active --quiet kubelet; then
        printf 'joined\n'
      else
        printf 'fresh\n'
      fi
    elif [[ -e $join_pending ]]; then
      echo "Interrupted control-plane join on $4. Inspect kubeadm and etcd before retrying." >&2
      exit 1
    elif [[ -e $join_complete ]]; then
      printf 'joined\n'
    elif has_kubeadm_state; then
      if ! control_plane_health "$3" "$4" >&2; then
        echo "Existing control-plane state on $4 could not be verified. Recover it before retrying." >&2
        exit 1
      fi
      touch "$join_complete"
      printf 'joined\n'
    else
      printf 'fresh\n'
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
    if [[ $2 == control-plane ]]; then
      if has_kubeadm_state; then
        echo 'Refusing to join over existing control-plane state.' >&2
        exit 1
      fi
      touch "$join_pending"
    fi
    set_node_ip "$3"
    ;;

  control-plane-health)
    control_plane_health "$2" "$3"
    ;;

  configure-kube-proxy)
    configure_kube_proxy
    ;;

  verify)
    nodes=(k8s-controll00 k8s-controll01 k8s-controll02 k8s-worker00 k8s-worker01 k8s-worker02)
    kubectl wait --for=condition=Ready --timeout=7m nodes "${nodes[@]}"
    kubectl -n kube-flannel rollout status daemonset/kube-flannel-ds --timeout=3m
    kubectl -n kube-system rollout status daemonset/kube-proxy --timeout=3m
    kubectl -n kube-system rollout status deployment/coredns --timeout=3m
    kubectl label nodes k8s-worker00 k8s-worker01 k8s-worker02 \
      infra.node-restriction.kubernetes.io/nfs-worker=true --overwrite
    kubectl get nodes -o wide
    ;;

  *) exit 64 ;;
esac
