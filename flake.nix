{
  description = "NixOS k3s nodes for Proxmox LXC";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/32495c760d5d963a175b0048d9447612acc3574f";

  outputs = { nixpkgs, ... }:
    let
      system = "x86_64-linux";
      cluster = builtins.fromJSON (builtins.readFile ./kubernetes/cluster.json);
      nixosConfigurations = nixpkgs.lib.mapAttrs (
        name: node: nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = { inherit cluster name node; };
          modules = [ ./kubernetes/nixos/node.nix ];
        }
      ) cluster.nodes;
    in
    {
      inherit nixosConfigurations;
      packages.${system} = nixpkgs.lib.mapAttrs (
        _: host: host.config.system.build.tarball
      ) nixosConfigurations;
    };
}
