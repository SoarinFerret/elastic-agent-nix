{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  zlib,
}:

let
  sources = lib.importJSON ./sources.json;
in
stdenv.mkDerivation (finalAttrs: {
  pname = "elastic-agent";
  inherit (sources) version;

  src = fetchurl { inherit (sources) url hash; };

  nativeBuildInputs = [ autoPatchelfHook ];
  buildInputs = [
    stdenv.cc.cc.lib
    zlib
  ];

  # Elastic's binaries must stay byte-identical where they verify themselves,
  # and stripping only risks breaking them.
  dontStrip = true;
  dontConfigure = true;
  dontBuild = true;
  # We run autoPatchelf ourselves so endpoint-security can be excluded.
  dontAutoPatchelf = true;

  installPhase = ''
    runHook preInstall

    mkdir -p $out/share/elastic-agent $out/bin
    cp -a . $out/share/elastic-agent/
    ln -s ../share/elastic-agent/elastic-agent $out/bin/elastic-agent

    test -d $out/share/elastic-agent/data/elastic-agent-${finalAttrs.passthru.buildHash} \
      || { echo "buildHash in sources.json does not match tarball layout" >&2; exit 1; }

    runHook postInstall
  '';

  # endpoint-security copies itself into /opt/Elastic/Endpoint and is left
  # unpatched; it runs via nix-ld when Elastic Defend is enabled.
  postFixup = ''
    components=$out/share/elastic-agent/data/elastic-agent-${finalAttrs.passthru.buildHash}/components
    aside=$(mktemp -d)
    if [ -e $components/endpoint-security ]; then
      mv $components/endpoint-security $aside/
    fi
    autoPatchelf $out
    if [ -e $aside/endpoint-security ]; then
      mv $aside/endpoint-security $components/
    fi
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    $out/bin/elastic-agent version --binary-only
    runHook postInstallCheck
  '';

  passthru = {
    inherit (sources) buildHash;
    componentsPath = "share/elastic-agent/data/elastic-agent-${sources.buildHash}/components";
  };

  meta = {
    description = "Elastic Agent: unified agent for Elastic Observability and Security";
    homepage = "https://www.elastic.co/elastic-agent";
    license = lib.licenses.elastic20;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "elastic-agent";
  };
})
