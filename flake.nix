{
  description = "Elastic Agent for NixOS, enrolled in Fleet with Nix-managed binaries";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        config.allowUnfreePredicate = pkg: nixpkgs.lib.getName pkg == "elastic-agent";
      };
    in
    {
      packages.${system} = {
        elastic-agent = pkgs.callPackage ./pkgs/elastic-agent { };
        default = self.packages.${system}.elastic-agent;
      };

      overlays.default = final: _prev: {
        elastic-agent = final.callPackage ./pkgs/elastic-agent { };
      };

      nixosModules = {
        elastic-agent = {
          imports = [ ./modules/elastic-agent.nix ];
          services.elastic-agent.package = nixpkgs.lib.mkDefault self.packages.${system}.elastic-agent;
        };
        default = self.nixosModules.elastic-agent;
      };

      checks.${system} = {
        package = self.packages.${system}.elastic-agent;
        module-basic = pkgs.testers.runNixOSTest (import ./tests/basic.nix { inherit self; });
        # Heavy: pulls Elasticsearch + Kibana images (~2 GB) and boots two VMs.
        fleet-e2e = pkgs.testers.runNixOSTest (import ./tests/fleet.nix { inherit self pkgs; });
      };

      formatter.${system} = pkgs.nixfmt;
    };
}
