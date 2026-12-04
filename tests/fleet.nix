# End-to-end: Elasticsearch + Kibana (containers) and Fleet Server (this
# flake's package, in container mode) on one node; the module enrolls a second
# node into Fleet. Checks enrollment, policy updates delivered by Fleet, and
# that Fleet cannot upgrade the Nix-managed agent.
{ self, pkgs }:
let
  version = self.packages.${pkgs.stdenv.hostPlatform.system}.elastic-agent.version;
  images = pkgs.lib.importJSON ./images.json;
  password = "changeme";

  kibanaConfig = pkgs.writeText "kibana.yml" (
    builtins.toJSON {
      "server.host" = "0.0.0.0";
      "server.name" = "kibana";
      "elasticsearch.hosts" = [ "http://localhost:9200" ];
      "xpack.encryptedSavedObjects.encryptionKey" = "nixos-test-encryption-key-0123456789abcdef";
      "xpack.fleet.isAirGapped" = true;
      "xpack.fleet.fleetServerHosts" = [
        {
          id = "default-fleet-server";
          name = "Default";
          is_default = true;
          host_urls = [ "http://elastic:8220" ];
        }
      ];
      "xpack.fleet.outputs" = [
        {
          id = "default-output";
          name = "Default";
          type = "elasticsearch";
          is_default = true;
          is_default_monitoring = true;
          hosts = [ "http://elastic:9200" ];
        }
      ];
      "xpack.fleet.packages" = [
        {
          name = "fleet_server";
          version = "latest";
        }
      ];
      "xpack.fleet.agentPolicies" = [
        {
          id = "fleet-server-policy";
          name = "Fleet Server policy";
          namespace = "default";
          is_default_fleet_server = true;
          monitoring_enabled = [ ];
          package_policies = [
            {
              id = "fleet-server-1";
              name = "fleet_server-1";
              package.name = "fleet_server";
            }
          ];
        }
        {
          id = "agent-policy";
          name = "Agent policy";
          namespace = "default";
          is_managed = false;
          monitoring_enabled = [ ];
        }
      ];
    }
  );

  # Kibana and Fleet Server credentials are minted at test time.
  esCurl = "curl -sf -u elastic:${password}";
  kbnCurl = "curl -sf -u elastic:${password} -H 'kbn-xsrf: true' -H 'Content-Type: application/json'";
in
{
  name = "elastic-agent-fleet";

  nodes.elastic =
    { pkgs, ... }:
    {
      virtualisation = {
        memorySize = 6144;
        cores = 4;
        diskSize = 20480;
        oci-containers.backend = "podman";
        oci-containers.containers = {
          elasticsearch = {
            image = "docker.elastic.co/elasticsearch/elasticsearch:${version}";
            imageFile = pkgs.dockerTools.pullImage images.elasticsearch;
            extraOptions = [ "--network=host" ];
            environment = {
              "discovery.type" = "single-node";
              "network.host" = "0.0.0.0";
              "xpack.security.enabled" = "true";
              "xpack.security.http.ssl.enabled" = "false";
              "xpack.security.transport.ssl.enabled" = "false";
              "xpack.license.self_generated.type" = "basic";
              ELASTIC_PASSWORD = password;
              ES_JAVA_OPTS = "-Xms1g -Xmx1g";
            };
          };
          kibana = {
            image = "docker.elastic.co/kibana/kibana:${version}";
            imageFile = pkgs.dockerTools.pullImage images.kibana;
            autoStart = false;
            extraOptions = [ "--network=host" ];
            volumes = [ "${kibanaConfig}:/usr/share/kibana/config/kibana.yml:ro" ];
            environmentFiles = [ "/run/kibana.env" ];
          };
        };
      };

      boot.kernel.sysctl."vm.max_map_count" = 262144;
      networking.firewall.enable = false;
      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
      ];

      # Fleet Server, bootstrapped by the agent's container mode.
      systemd.services.fleet-server = {
        description = "Fleet Server (elastic-agent container mode)";
        environment = {
          STATE_PATH = "/var/lib/fleet-server";
          FLEET_SERVER_ENABLE = "1";
          FLEET_SERVER_ELASTICSEARCH_HOST = "http://localhost:9200";
          FLEET_SERVER_POLICY_ID = "fleet-server-policy";
          FLEET_SERVER_INSECURE_HTTP = "1";
          FLEET_SERVER_HOST = "0.0.0.0";
          FLEET_URL = "http://elastic:8220";
          FLEET_INSECURE = "1";
        };
        serviceConfig = {
          ExecStart = "${
            pkgs.lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.elastic-agent
          } container";
          EnvironmentFile = "/run/fleet-server.env";
          StateDirectory = "fleet-server";
        };
      };
    };

  nodes.agent =
    { pkgs, ... }:
    {
      imports = [ self.nixosModules.default ];
      virtualisation.memorySize = 4096;
      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
      ];
      services.elastic-agent = {
        enable = true;
        defend.enable = true;
        fleet.url = "http://elastic:8220";
        fleet.insecure = true;
        fleet.enrollmentTokenFile = "/run/fleet-enrollment-token";
        fleet.tags = [ "nixos-test" ];
      };
    };

  testScript = ''
    import json
    from datetime import timedelta

    long = timedelta(minutes=10)

    def kbn(method, path, body=None):
        data = f"-d '{json.dumps(body)}'" if body is not None else ""
        out = elastic.succeed(f"${kbnCurl} -X {method} {data} http://localhost:5601{path}")
        return json.loads(out)

    def agents():
        return kbn("GET", "/api/fleet/agents?kuery=policy_id:agent-policy")["items"]

    def wait_for_endpoint():
        try:
            agent.wait_until_succeeds(
                "elastic-agent status --output json"
                " | jq -e '.components[] | select(.id | startswith(\"endpoint\")) | .state == 2'",
                timeout=long,
            )
        finally:
            print(agent.execute("elastic-agent status --output full")[1])
            print(agent.execute("systemctl status ElasticEndpoint --no-pager; journalctl -u ElasticEndpoint --no-pager | tail -n 50")[1])
            print(agent.execute("grep -rhi endpoint /opt/Elastic/Agent/data/logs --include='*.ndjson' | grep -iE 'error|fail|warn' | tail -n 50")[1])
            print(agent.execute("tail -n 50 /opt/Elastic/Endpoint/state/log/endpoint-*.log")[1])
        agent.succeed("systemctl is-active ElasticEndpoint.service")

    start_all()

    with subtest("Elasticsearch comes up"):
        elastic.wait_until_succeeds("${esCurl} http://localhost:9200/_cluster/health?wait_for_status=yellow", timeout=long)

    with subtest("Kibana comes up with Fleet preconfigured"):
        token = json.loads(elastic.succeed(
            "${esCurl} -X POST http://localhost:9200/_security/service/elastic/kibana/credential/token/nixos-test"
        ))["token"]["value"]
        elastic.succeed(f"echo ELASTICSEARCH_SERVICEACCOUNTTOKEN={token} > /run/kibana.env")
        elastic.succeed("systemctl start podman-kibana.service")
        elastic.wait_until_succeeds(
            "${kbnCurl} http://localhost:5601/api/status | jq -e '.status.overall.level == \"available\"'",
            timeout=long,
        )
        elastic.wait_until_succeeds(
            "${kbnCurl} http://localhost:5601/api/fleet/agent_policies/agent-policy", timeout=long
        )

    with subtest("Fleet Server (from this flake's package) becomes healthy"):
        token = json.loads(elastic.succeed(
            "${esCurl} -X POST http://localhost:9200/_security/service/elastic/fleet-server/credential/token/nixos-test"
        ))["token"]["value"]
        elastic.succeed(f"echo FLEET_SERVER_SERVICE_TOKEN={token} > /run/fleet-server.env")
        elastic.succeed("systemctl start fleet-server.service")
        elastic.wait_until_succeeds(
            "curl -sf http://localhost:8220/api/status | jq -e '.status == \"HEALTHY\"'", timeout=long
        )
        agent.wait_until_succeeds("curl -sf http://elastic:8220/api/status", timeout=timedelta(minutes=2))

    with subtest("NixOS module enrolls the agent"):
        keys = kbn("GET", "/api/fleet/enrollment_api_keys")["items"]
        key = next(k["api_key"] for k in keys if k["policy_id"] == "agent-policy")
        agent.succeed(f"echo -n {key} > /run/fleet-enrollment-token")
        agent.succeed("systemctl restart elastic-agent.service")
        agent.wait_until_succeeds("test -e /opt/Elastic/Agent/fleet.enc", timeout=long)
        elastic.wait_until_succeeds(
            "${kbnCurl} 'http://localhost:5601/api/fleet/agents?kuery=policy_id:agent-policy'"
            " | jq -e '.items[0].status == \"online\"'",
            timeout=long,
        )
        a = agents()[0]
        print(json.dumps(a, indent=2))
        meta = a["local_metadata"]["elastic"]["agent"]
        assert meta["version"] == "${version}", meta
        assert meta["upgradeable"] is False, meta
        assert "nixos-test" in a.get("tags", []), a
        print(agent.succeed("elastic-agent status"))

    with subtest("Policy changes made in Fleet reach the agent"):
        updated = kbn("PUT", "/api/fleet/agent_policies/agent-policy", {
            "name": "Agent policy",
            "namespace": "default",
            "description": "updated by the NixOS test",
            "monitoring_enabled": ["logs"],
        })["item"]
        rev = updated["revision"]
        elastic.wait_until_succeeds(
            "${kbnCurl} 'http://localhost:5601/api/fleet/agents?kuery=policy_id:agent-policy'"
            f" | jq -e '.items[0].policy_revision == {rev}'",
            timeout=long,
        )

    with subtest("Fleet cannot upgrade the Nix-managed agent"):
        a = agents()[0]
        before = agent.succeed("readlink -f /proc/$(systemctl show -p MainPID --value elastic-agent)/exe")
        kbn("POST", f"/api/fleet/agents/{a['id']}/upgrade", {"version": "${version}", "force": True})
        # The agent rejects the action and reports it back to Fleet. (Fleet
        # marks the action itself COMPLETE once acked; the failure is in the
        # agent's upgrade_details.)
        elastic.wait_until_succeeds(
            "${kbnCurl} 'http://localhost:5601/api/fleet/agents?kuery=policy_id:agent-policy'"
            " | jq -e '.items[0].upgrade_details"
            " | .state == \"UPG_FAILED\" and (.metadata.error_msg | contains(\"cannot be upgraded\"))'",
            timeout=timedelta(minutes=3),
        )
        a = agents()[0]
        print(json.dumps(a["upgrade_details"], indent=2))
        assert a["status"] == "online", a["status"]
        assert a["local_metadata"]["elastic"]["agent"]["version"] == "${version}"
        after = agent.succeed("readlink -f /proc/$(systemctl show -p MainPID --value elastic-agent)/exe")
        assert before == after and after.startswith("/nix/store/"), (before, after)
        agent.fail("test -e /opt/Elastic/Agent/.installed")

    with subtest("Elastic Defend installs and runs"):
        endpoint_version = kbn("GET", "/api/fleet/epm/packages/endpoint")["item"]["version"]
        kbn("POST", "/api/fleet/package_policies", {
            "name": "defend",
            "namespace": "default",
            "policy_ids": ["agent-policy"],
            "package": {"name": "endpoint", "version": endpoint_version},
            "inputs": [{
                "type": "ENDPOINT_INTEGRATION_CONFIG",
                "enabled": True,
                "streams": [],
                "config": {"_config": {"value": {"type": "endpoint", "endpointConfig": {"preset": "EDRComplete"}}}},
            }],
        })
        wait_for_endpoint()

    with subtest("Elastic Defend comes back after a reboot"):
        # Endpoint's unit lives in /run; the agent must reinstall it.
        agent.shutdown()
        agent.start()
        wait_for_endpoint()
  '';
}
