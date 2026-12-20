# otelcol-agent: the fleet's one agent, a minimal OpenTelemetry Collector (the binary keeps the name otelcol-corbet).
# It is the release of the cotl repository (one static x86_64 Linux binary built with ocb from that repository's builder-config.yaml, when it was shipped),
# fetched by version and checksum. Nothing is compiled here. To move to a new release, change the version and the hash together: the hash is the release's
# SHA256SUMS line for the asset, as SRI (`nix hash convert --hash-algo sha256 --to sri <hex>`). The image tag of version.nix is separate: bump its suffix whenever
# the component set changes (a node that imports a new image under an old tag keeps running the old binary).
# Callers may build it with their own package set: `pkgs.callPackage "${nixwatch}/pkgs/otelcol-agent" { }`.
{
  lib,
  stdenvNoCC,
  fetchurl,
}:
stdenvNoCC.mkDerivation rec {
  pname = "otelcol-corbet";
  version = "0.1.0";
  src = fetchurl {
    url = "https://git.corbet.ch/corbet-telemetry/cotl/releases/download/v${version}/otelcol-corbet-v${version}-x86_64-unknown-linux-musl";
    hash = "sha256-cxd/9NwVJm2MCcKoGnA/+lzAL9IcjkgsjAeKUk5ScPk=";
  };
  dontUnpack = true;
  dontBuild = true;
  # the binary stays byte-identical to the release (static: nothing to patch, already stripped)
  dontFixup = true;
  installPhase = ''
    runHook preInstall
    install -Dm755 $src $out/bin/otelcol-corbet
    runHook postInstall
  '';
  meta = {
    description = "Minimal OpenTelemetry Collector of the Corbet fleet (the cotl release)";
    mainProgram = "otelcol-corbet";
    license = lib.licenses.asl20;
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
