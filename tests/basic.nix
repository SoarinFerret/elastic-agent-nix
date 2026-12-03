{ self }:
{
  name = "elastic-agent-basic";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ self.nixosModules.default ];
      virtualisation.memorySize = 2048;
      services.elastic-agent = {
        enable = true;
        # No Fleet in the VM: enrollment is expected to fail.
        fleet.url = "https://fleet.invalid:8220";
        fleet.enrollmentTokenFile = pkgs.writeText "token" "dummy-token";
        fleet.extraEnrollArgs = [
          "--enroll-timeout"
          "5s"
        ];
      };
    };

  testScript = ''
    machine.wait_for_unit("multi-user.target")

    machine.succeed("test -d /opt/Elastic/Agent")
    machine.succeed("systemctl cat elastic-agent.service")
    # Where the journald input looks for journalctl by default.
    machine.succeed("/usr/bin/journalctl --version")

    # The CLI wrapper points at the same state directory as the daemon.
    machine.succeed("elastic-agent version --binary-only")

    # Enrollment ran (and failed against the bogus URL) without creating the
    # marker that would make the agent Fleet-upgradeable.
    machine.wait_until_succeeds("journalctl -u elastic-agent | grep -qi enroll", timeout=120)
    machine.succeed("test -f /opt/Elastic/Agent/elastic-agent.yml")
    machine.fail("test -e /opt/Elastic/Agent/.installed")
    machine.fail("test -e /opt/Elastic/Agent/fleet.enc")
  '';
}
