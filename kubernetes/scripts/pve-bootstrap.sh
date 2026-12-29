#!/usr/bin/env bash
set -euo pipefail

# Install on each Proxmox host as the Atlantis SSH key's forced command.
read -r -a request <<< "${SSH_ORIGINAL_COMMAND:-}"
action=${request[0]:-}
id=${request[1]:-}
case "$(hostname -s):$id" in
  proxmox01:201|proxmox01:204|proxmox02:202|proxmox02:205|proxmox03:203|proxmox03:206) ;;
  *) exit 64 ;;
esac

config="/etc/pve/local/lxc/$id.conf"
grep -Eq '^tags: ([^;]+;)*k8s-atlantis(;|$)' "$config"
case "$action" in
  prepare)
    modprobe overlay
    modprobe br_netfilter
    modprobe vxlan
    modprobe nf_conntrack
    if [[ $id == 20[456] ]]; then
      modprobe nfs
    fi
    if ! grep -Fxq 'lxc.mount.entry: /dev/kmsg dev/kmsg none bind,ro,create=file' "$config"; then
      if pct status "$id" | grep -qx 'status: running'; then
        pct shutdown "$id" --timeout 60
      fi
      pct set "$id" --features nesting=1
      # pmxcfs stores LXC's native directives in the guest config.
      cat >> "$config" <<'PROFILE'
lxc.apparmor.profile: unconfined
lxc.cap.drop:
lxc.cgroup2.devices.allow: c 1:11 r
lxc.mount.auto: proc:rw sys:rw
lxc.mount.entry: /dev/kmsg dev/kmsg none bind,ro,create=file
PROFILE
    fi
    if pct status "$id" | grep -qx 'status: stopped'; then
      pct start "$id"
    fi
    ;;
  exec)
    for argument in "${request[@]:2}"; do
      [[ $argument =~ ^[0-9A-Za-z.:_-]+$ ]] || exit 64
    done
    exec pct exec "$id" -- /bin/bash -s -- "${request[@]:2}"
    ;;
  *) exit 64 ;;
esac
