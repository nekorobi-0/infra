#!/usr/bin/env bash
set -euo pipefail

read -r -a hosts <<< "$PVE_HOSTS"
ssh_dir="$HOME/.atlantis/proxmox-k8s"
cd "$(dirname "$0")"

remote() {
  local index=$1
  shift
  ssh -T -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=20 \
    -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$ssh_dir/known_hosts" \
    -o IdentitiesOnly=yes -i "$ssh_dir/id_ed25519" "root@${hosts[index]}" "$@"
}

guest() {
  local index=$1 id=$2
  shift 2
  remote "$index" exec "$id" "$@" < guest.sh
}

# Prepare the control planes and workers before forming etcd.
pids=()
for index in 0 1 2; do
  (
    remote "$index" prepare "$((201 + index))" < /dev/null
    guest "$index" "$((201 + index))" install
    remote "$index" prepare "$((204 + index))" < /dev/null
    guest "$index" "$((204 + index))" install worker
  ) &
  pids+=("$!")
done
result=0
for pid in "${pids[@]}"; do
  wait "$pid" || result=1
done
(( result == 0 )) || exit "$result"

init_mode=existing
seed_state=$(guest 0 201 kubeadm-state)
case "$seed_state" in
  fresh)
    for index in 0 1 2; do
      for id in "$((201 + index))" "$((204 + index))"; do
        [[ $id != 201 ]] || continue
        if ! peer_state=$(guest "$index" "$id" kubeadm-state) || [[ $peer_state != fresh ]]; then
          echo "CT 201 is fresh, but guest $id has kubeadm state or could not be checked. Restore CT 201 or recover the existing cluster before retrying." >&2
          exit 1
        fi
      done
    done
    init_mode=allow-fresh
    ;;
  existing) ;;
  *)
    echo "Cannot determine kubeadm state on CT 201." >&2
    exit 1
    ;;
esac

for index in 0 1 2; do
  guest "$index" "$((201 + index))" load-balancer "$index" "$K8S_VIP"
done

guest 0 201 init "10.2.1.201" "$K8S_VIP" "$init_mode"

join_node() {
  local index=$1 id=$2 role=$3 node_ip=$4 node_name=$5 state
  state=$(guest "$index" "$id" join-state "$role" "$node_ip" "$node_name") || return 1
  case "$state" in
    joined) return 0 ;;
    fresh) ;;
    *) echo "Cannot determine join status for $node_name." >&2; return 1 ;;
  esac

  local join
  join=$(guest 0 201 join-command "$role")
  [[ $join == "kubeadm join "* ]]
  if [[ $role == control-plane ]]; then
    join+=" --apiserver-advertise-address $node_ip"
  fi
  {
    cat guest.sh
    printf '\n%s --ignore-preflight-errors=SystemVerification 2>&1 | sed -E "s/[a-z0-9]{6}\\.[a-z0-9]{16}/[token]/g; s/[a-f0-9]{64}/[key]/g"\n' "$join"
    printf 'finish_join "$2"\n'
  } | remote "$index" exec "$id" join "$role" "$node_ip"
}

for index in 1 2; do
  join_node "$index" "$((201 + index))" control-plane "10.2.1.$((201 + index))" "k8s-controll0$index"
done
for index in 0 1 2; do
  join_node "$index" "$((204 + index))" worker "10.2.1.$((204 + index))" "k8s-worker0$index"
done
for index in 0 1 2; do
  guest "$index" "$((201 + index))" control-plane-health "10.2.1.$((201 + index))" "k8s-controll0$index"
done
guest 0 201 verify
