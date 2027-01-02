{ lib, pkgs, modulesPath, cluster, name, node, ... }:

let
  isServer = node.role == "server";
  isSeed = name == cluster.seed;
  joinToken = "/etc/rancher/k3s/join-token";
in
{
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
    ./api-vip.nix
  ];

  system.stateVersion = "26.11";
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  image.baseName = "nixos-${name}";
  proxmoxLXC.privileged = true;
  services.openssh.enable = false;

  # Filtering on the cluster network is handled outside the guests.
  networking.firewall.enable = false;
  boot.kernel.sysctl."net.ipv4.ip_forward" = 1;

  services.k3s = {
    enable = true;
    package = pkgs.k3s_1_35;
    role = node.role;
    nodeName = name;
    nodeIP = node.ip;
    clusterInit = isSeed;
    serverAddr = lib.optionalString (!isSeed) "https://${cluster.vip}:${toString cluster.apiPort}";
    tokenFile = if isSeed then null else joinToken;

    # The conntrack sysctls are managed by the Proxmox kernel.
    extraKubeProxyConfig.conntrack = {
      maxPerCore = 0;
      tcpCloseWaitTimeout = "0s";
      tcpEstablishedTimeout = "0s";
    };

    disable = lib.optionals isServer [ "traefik" "servicelb" "local-storage" ];
    nodeTaint = lib.optionals isServer [ "node-role.kubernetes.io/control-plane=true:NoSchedule" ];
    extraFlags = [
      "--flannel-iface=${cluster.interface}"
    ] ++ lib.optionals isServer [
      "--tls-san=${cluster.vip}"
      "--advertise-address=${node.ip}"
      "--cluster-cidr=10.244.0.0/16"
      "--service-cidr=10.96.0.0/12"
      "--cluster-dns=10.96.0.10"
      "--flannel-backend=vxlan"
    ];
  };

  # CSI needs shared mount propagation between kubelet and the driver pods.
  systemd.services.k3s = {
    unitConfig.ConditionPathExists = lib.mkIf (!isSeed) joinToken;
    serviceConfig.ExecStartPre = "${lib.getExe' pkgs.util-linux "mount"} --make-rshared /";
  };
}
