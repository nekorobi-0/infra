#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 2 || -z $1 || ! $2 =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
  echo "Usage: bash $0 <kubeconfig-context> <NFS-gateway-DNS-name-or-IPv4>" >&2
  exit 2
fi

context=$1
server=$2
share=/kubernetes-pvc
chart_version=4.13.6
storage_dir=$(cd -- "$(dirname -- "$0")" && pwd)
kubectl_cmd=(kubectl --context="$context")

worker_label='infra.node-restriction.kubernetes.io/nfs-worker'
for worker in k8s-worker00 k8s-worker01 k8s-worker02; do
  labeled=$("${kubectl_cmd[@]}" get node "$worker" -o "go-template={{index .metadata.labels \"$worker_label\"}}")
  if [[ $labeled != true ]]; then
    echo "Worker $worker has not been configured for NFS by Atlantis." >&2
    exit 1
  fi
done

# An existing class keeps its backend and data-retention policy.
class_fields='{.provisioner}{"|"}{.parameters.server}{"|"}{.parameters.share}{"|"}{.reclaimPolicy}{"|"}{.parameters.onDelete}{"|"}{.volumeBindingMode}'
expected_class="nfs.csi.k8s.io|$server|$share|Retain|retain|Immediate"
existing_class=$("${kubectl_cmd[@]}" get storageclass ceph-nfs --ignore-not-found -o "jsonpath=$class_fields")
if [[ -n $existing_class && $existing_class != "$expected_class" ]]; then
  echo 'StorageClass ceph-nfs already has a different backend or retention policy.' >&2
  exit 1
fi

helm upgrade --install csi-driver-nfs csi-driver-nfs \
  --repo https://raw.githubusercontent.com/kubernetes-csi/csi-driver-nfs/master/charts \
  --version "$chart_version" --kube-context "$context" --namespace kube-system \
  --values "$storage_dir/nfs-csi-values.yaml" --wait --timeout 5m

for worker in k8s-worker00 k8s-worker01 k8s-worker02; do
  "${kubectl_cmd[@]}" wait --timeout=2m \
    --for='jsonpath={.spec.drivers[?(@.name=="nfs.csi.k8s.io")].name}=nfs.csi.k8s.io' "csinode/$worker"
done

"${kubectl_cmd[@]}" apply --server-side -f - <<YAML
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: ceph-nfs
  annotations:
    storageclass.kubernetes.io/is-default-class: "false"
provisioner: nfs.csi.k8s.io
parameters:
  server: "$server"
  share: "$share"
  onDelete: retain
reclaimPolicy: Retain
volumeBindingMode: Immediate
mountOptions:
  - nfsvers=4.1
  - proto=tcp
  - hard
  - nosuid
  - nodev
YAML
