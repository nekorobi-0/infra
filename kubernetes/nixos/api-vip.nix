{ lib, pkgs, cluster, name, node, ... }:

let
  servers = lib.filterAttrs (_: entry: entry.role == "server") cluster.nodes;
  peers = lib.filterAttrs (host: _: host != name) servers;
  priority = 150 - 10 * (node.id - cluster.nodes.${cluster.seed}.id);
in
lib.mkIf (node.role == "server") {
  services.haproxy = {
    enable = true;
    config = ''
      defaults
        mode tcp
        timeout connect 3s
        timeout client 10m
        timeout server 10m

      listen k3s-api
        bind :${toString cluster.apiPort}
        option tcp-check
        default-server inter 2s fall 2 rise 2
      ${lib.concatStringsSep "\n" (lib.mapAttrsToList (
        host: entry: "  server ${host} ${entry.ip}:6443 check"
      ) servers)}
    '';
  };

  services.keepalived = {
    enable = true;
    enableScriptSecurity = true;
    extraGlobalDefs = "script_user root";
    extraConfig = ''
      vrrp_script haproxy_ready {
        script "${lib.getExe' pkgs.systemd "systemctl"} is-active --quiet haproxy.service"
        interval 2
        timeout 1
        fall 2
        init_fail
      }
      vrrp_instance K3S_API {
        state BACKUP
        interface ${cluster.interface}
        virtual_router_id 207
        priority ${toString priority}
        advert_int 1
        unicast_src_ip ${node.ip}
        unicast_peer {
      ${lib.concatStringsSep "\n" (lib.mapAttrsToList (_: peer: "    ${peer.ip}") peers)}
        }
        virtual_ipaddress {
          ${cluster.vip}/32 dev ${cluster.interface}
        }
        track_script {
          haproxy_ready
        }
      }
    '';
  };
}
