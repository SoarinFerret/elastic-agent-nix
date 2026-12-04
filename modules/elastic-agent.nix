{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.elastic-agent;
  inherit (lib)
    mkOption
    mkEnableOption
    mkIf
    types
    escapeShellArg
    escapeShellArgs
    optionals
    ;

  stateDir = "/opt/Elastic/Agent";

  # Global path flags shared by the daemon, enrollment and the CLI wrapper.
  # Binaries and components stay in the Nix store; all state lives in stateDir.
  # No `.installed` marker is ever created, so Fleet sees the agent as
  # not upgradeable and versions stay under Nix's control.
  agentFlags = [
    "--path.home"
    stateDir
    "--path.config"
    stateDir
    "--path.logs"
    "${stateDir}/data/logs"
    "--path.downloads"
    "${stateDir}/data/downloads"
  ];

  enrollArgs = [
    "--url"
    cfg.fleet.url
    "--force"
    "--skip-daemon-reload"
  ]
  ++ optionals (cfg.fleet.caFile != null) [
    "--certificate-authorities"
    (toString cfg.fleet.caFile)
  ]
  ++ optionals cfg.fleet.insecure [ "--insecure" ]
  ++ lib.concatMap (t: [
    "--tag"
    t
  ]) cfg.fleet.tags
  ++ cfg.fleet.extraEnrollArgs;

  agent = lib.getExe cfg.package;

  cliWrapper = pkgs.writeShellScriptBin "elastic-agent" ''
    exec ${agent} ${escapeShellArgs agentFlags} "$@"
  '';

  # Endpoint's installer writes its unit into /run/systemd/system (see
  # BindPaths below), so enabling it must also go to /run rather than the
  # read-only /etc.
  endpointSystemctl = pkgs.writeShellScript "systemctl" ''
    case "$1" in
      enable | disable | reenable)
        verb=$1
        shift
        set -- "$verb" --runtime "$@"
        ;;
    esac
    exec ${config.systemd.package}/bin/systemctl "$@"
  '';
in
{
  options.services.elastic-agent = {
    enable = mkEnableOption "Elastic Agent, enrolled in Fleet";

    package = mkOption {
      type = types.package;
      description = "The elastic-agent package. Fleet-initiated upgrades are disabled; bump this instead.";
    };

    stateDir = mkOption {
      type = types.str;
      default = stateDir;
      readOnly = true;
      description = "Agent state directory. Fixed, because Elastic Defend only runs from ${stateDir}.";
    };

    fleet = {
      url = mkOption {
        type = types.str;
        example = "https://fleet.example.com:8220";
        description = "Fleet Server URL to enroll into.";
      };

      enrollmentTokenFile = mkOption {
        type = types.path;
        example = "/run/secrets/elastic-agent-enrollment-token";
        description = ''
          File containing the Fleet enrollment token. Read at runtime, so it
          never enters the Nix store, and only until the agent is enrolled: it
          may be removed afterwards.
        '';
      };

      caFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "CA certificate(s) used to verify the Fleet Server.";
      };

      insecure = mkOption {
        type = types.bool;
        default = false;
        description = "Skip TLS verification of the Fleet Server.";
      };

      tags = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Tags to attach to this agent in Fleet.";
      };

      extraEnrollArgs = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [
          "--proxy-url"
          "http://proxy:3128"
        ];
        description = "Extra arguments passed to `elastic-agent enroll`.";
      };
    };

    defend.enable = mkEnableOption ''
      host prerequisites for Elastic Defend. The integration itself is added
      to the agent policy in Fleet; this lets the agent install and run
      Elastic Endpoint'';
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = pkgs.stdenv.hostPlatform.system == "x86_64-linux";
        message = "services.elastic-agent currently only supports x86_64-linux.";
      }
    ];

    environment.systemPackages = [ cliWrapper ];

    programs.nix-ld.enable = mkIf cfg.defend.enable true;

    systemd.tmpfiles.rules = [
      "d /opt/Elastic 0755 root root -"
      "d ${stateDir} 0750 root root -"
      "d ${stateDir}/data 0750 root root -"
      # Never let the agent consider itself "installed" (which would let
      # Fleet replace the binaries).
      "r ${stateDir}/.installed - - - -"
      # The journald input runs journalctl from /usr/bin by default
      # (`journalctl_path`), which NixOS doesn't have.
      "L+ /usr/bin/journalctl - - - - ${config.systemd.package}/bin/journalctl"
    ]
    # Endpoint's installer runs these by absolute path.
    ++ optionals cfg.defend.enable [
      "L+ /bin/systemctl - - - - ${endpointSystemctl}"
      "L+ /bin/bash - - - - ${pkgs.bash}/bin/bash"
    ];

    systemd.services.elastic-agent = {
      description = "Elastic Agent";
      documentation = [ "https://www.elastic.co/guide/en/fleet/current/index.html" ];
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];

      path = with pkgs; [
        coreutils
        systemd
        util-linux
        iproute2
      ];

      # Enroll once; Fleet then delivers policy updates to the running agent.
      # Delete ${stateDir}/fleet.enc to force re-enrollment.
      # Enrollment runs in the main process rather than ExecStartPre: it can
      # back off for minutes while Fleet is unreachable, which must neither
      # block boot nor trip the start timeout. On failure, Restart= retries.
      script = ''
        if [ ! -e ${stateDir}/elastic-agent.yml ]; then
          install -m 0600 ${cfg.package}/share/elastic-agent/elastic-agent.yml ${stateDir}/elastic-agent.yml
        fi
        if [ ! -e ${stateDir}/fleet.enc ]; then
          # Not LoadCredential=: that fails the unit whenever the file is
          # missing, even once the agent is enrolled and no longer needs it.
          token_file=${escapeShellArg (toString cfg.fleet.enrollmentTokenFile)}
          if [ ! -s "$token_file" ]; then
            echo "Enrollment token $token_file is missing or empty" >&2
            exit 1
          fi
          ${agent} enroll ${escapeShellArgs (agentFlags ++ enrollArgs)} \
            --enrollment-token "$(cat "$token_file")"
        fi
        exec ${agent} run --environment systemd ${escapeShellArgs agentFlags}
      '';

      serviceConfig = {
        Restart = "always";
        RestartSec = 120;
        # SIGTERM to the agent only (it stops its own components), then
        # SIGKILL anything left, including an in-flight enroll.
        KillMode = "mixed";
        LimitNOFILE = 65536;
        WorkingDirectory = stateDir;
        # Endpoint's installer writes ElasticEndpoint.service to
        # /etc/systemd/system and refuses to run if the unit already exists,
        # so it can't be declared in Nix. Redirect the write to systemd's
        # runtime unit directory. The unit is gone after a reboot, and the
        # agent reinstalls Endpoint when it starts.
        BindPaths = mkIf cfg.defend.enable [ "/run/systemd/system:/etc/systemd/system" ];
      };

      # A new package means a new agent version; restart onto it.
      restartTriggers = [ cfg.package ];
    };
  };
}
