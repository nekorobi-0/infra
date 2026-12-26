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

# Configure the underlying containers and install kubeadm before forming etcd.
pids=()
for index in 0 1 2; do
  (
    for id in "$((201 + index))" "$((204 + index))"; do
      remote "$index" prepare "$id" < /dev/null
      guest "$index" "$id" install
    done
  ) &
  pids+=("$!")
done
result=0
for pid in "${pids[@]}"; do
  wait "$pid" || result=1
done
(( result == 0 )) || exit "$result"

for index in 0 1 2; do
  guest "$index" "$((201 + index))" load-balancer "$index" "$K8S_VIP"
done

guest 0 201 init "10.2.1.201" "$K8S_VIP"

join_node() {
  local index=$1 id=$2 role=$3
  if ! guest "$index" "$id" joined "$role"; then
    local join
    join=$(guest 0 201 join-command "$role")
    [[ $join == "kubeadm join "* ]]
    if [[ $role == control-plane ]]; then
      join+=" --apiserver-advertise-address 10.2.1.$id"
    fi
    {
      cat guest.sh
      printf '\n%s --ignore-preflight-errors=SystemVerification 2>&1 | sed -E "s/[a-z0-9]{6}\\.[a-z0-9]{16}/[token]/g; s/[a-f0-9]{64}/[key]/g"\n' "$join"
    } | remote "$index" exec "$id" join "$role" "10.2.1.$id"
  fi
}

for index in 1 2; do
  join_node "$index" "$((201 + index))" control-plane
done
for index in 0 1 2; do
  join_node "$index" "$((204 + index))" worker
done
guest 0 201 verify
