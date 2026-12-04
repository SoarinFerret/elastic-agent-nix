# elastic-agent-nix

Elastic Agent for NixOS. The agent is enrolled in **Fleet** and receives its
policy and config from there, while **Nix owns the binaries**: Fleet-initiated
upgrades are disabled, and you change versions by bumping this flake.

x86_64-linux only. The agent version is pinned in `pkgs/elastic-agent/sources.json`.

## Usage

```nix
{
  inputs.elastic-agent.url = "github:SoarinFerret/elastic-agent-nix";
  # inputs.elastic-agent.inputs.nixpkgs.follows = "nixpkgs";

  outputs = { nixpkgs, elastic-agent, ... }: {
    nixosConfigurations.host = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        elastic-agent.nixosModules.default
        {
          services.elastic-agent = {
            enable = true;
            fleet.url = "https://fleet.example.com:8220";
            fleet.enrollmentTokenFile = "/run/secrets/elastic-agent-token"; # agenix / sops-nix
            # fleet.caFile = ./fleet-ca.pem;
            # fleet.tags = [ "nixos" ];
          };
        }
      ];
    };
  };
}
```

The module's default package is built with this flake's nixpkgs, with only
`elastic-agent` allowed as unfree (Elastic License 2.0). With the overlay you
must allow it yourself.

## How it works

- Binaries and components stay in `/nix/store`. All state (`fleet.enc`,
  `elastic-agent.yml`, logs, and so on) is in `/opt/Elastic/Agent`, passed via
  `--path.home`, `--path.config`, `--path.logs` and `--path.downloads`. Elastic
  Defend only runs from that path.
- On first start, the service runs `elastic-agent enroll`. The token file is read
  at runtime, so it never enters the store, and it isn't needed once enrolled.
- The agent is never "installed": the `.installed` marker is never created, and
  tmpfiles removes it if it appears. Fleet therefore reports the agent as not
  upgradeable, the same as deb/rpm installs, and upgrade actions are rejected.
- `elastic-agent` on `PATH` is a wrapper that adds the same path flags, so
  `elastic-agent status`, `inspect` and `diagnostics` talk to the running daemon.
- Changing `package` restarts the service on the new version.

**Re-enroll:** `rm /opt/Elastic/Agent/fleet.enc && systemctl restart elastic-agent`.

## Updating

```sh
scripts/update.sh          # latest 9.x release
scripts/update.sh 9.5.8    # specific version
```

The agent version must not be newer than your Fleet Server or Elastic stack.

## Elastic Defend

Set `services.elastic-agent.defend.enable = true`, then add the Elastic Defend
integration to the agent policy in Fleet. The agent installs Endpoint into
`/opt/Elastic/Endpoint` and runs it as `ElasticEndpoint.service`. The option
sets up what Endpoint's installer expects:

- `programs.nix-ld`, so the unpatched `endpoint-security` binary can find glibc.
  It is left out of autoPatchelf because it copies itself into `/opt/Elastic/Endpoint`.
- In the agent's mount namespace, `/etc/systemd/system` is backed by
  `/run/systemd/system`, so the installer can write its unit. The unit can't be
  declared in Nix, because the installer refuses to run if it already exists.
- `/bin/systemctl` adds `--runtime` to `enable`, and `/bin/bash` exists.

The unit lives in `/run`, so it is gone after a reboot. The agent reinstalls
Endpoint when it starts. `fleet-e2e` covers installation and the reboot.
The kernel needs eBPF with BTF (5.10.16 or newer), otherwise tracefs.

## Development

```sh
nix build .#elastic-agent
nix flake check   # package + VM tests (fleet-e2e pulls ~2 GB of images)
nix build .#checks.x86_64-linux.fleet-e2e -L   # just the Fleet end-to-end test
nix fmt
```

`fleet-e2e` boots Elasticsearch and Kibana (pinned images in `tests/images.json`)
plus Fleet Server, running this flake's own package, on one VM. On a second VM it
checks that the module enrolls the agent, that a policy change made in Fleet is
applied, and that a forced upgrade from Fleet is rejected (`UPG_FAILED`) with the
binaries untouched. It needs about 8 GB of RAM and takes about 3 minutes once
the images are cached.


## License

The Nix code in this repository is MIT licensed; see [LICENSE](LICENSE).
Elastic Agent itself, which this flake downloads, is distributed by Elastic under
the [Elastic License 2.0](https://www.elastic.co/licensing/elastic-license).
