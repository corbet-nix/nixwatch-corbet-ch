# otelcol-agent: a minimal OpenTelemetry Collector built with ocb from builder-config.yaml (the binary is named otelcol-corbet).
# Two derivations, because ocb must resolve Go modules over the network:
#   gen  fixed-output: ocb generates the main module, `go mod tidy` + `go mod vendor` fetch every dependency into the output.
#        Bumping a component or the manifest changes outputHash (build once with lib.fakeHash, copy the printed hash).
#   the binary builds offline from the vendored tree (-mod=vendor), no network.
# Callers may build it with their own package set: `pkgs.callPackage "${nixwatch}/pkgs/otelcol-agent" { }`.
{ lib, stdenv, buildGoModule, opentelemetry-collector-builder, go, cacert, git }:
let
  version = import ./version.nix;
  gen = stdenv.mkDerivation {
    name = "otelcol-corbet-src-${version}";
    nativeBuildInputs = [ opentelemetry-collector-builder go cacert git ];
    dontUnpack = true;
    dontFixup = true;
    outputHashMode = "recursive";
    outputHashAlgo = "sha256";
    outputHash = "sha256-qlUjS0HOVfDKR1VsAWFlUomEwxGz+nJcyT0MjQTw4Z8=";
    buildPhase = ''
      export HOME=$TMPDIR GOPATH=$TMPDIR/go GOFLAGS=-modcacherw GOTOOLCHAIN=local SSL_CERT_FILE=${cacert}/etc/ssl/certs/ca-bundle.crt
      cp ${./builder-config.yaml} builder-config.yaml
      ocb --config builder-config.yaml --skip-compilation
      cd build
      go mod tidy
      go mod vendor
    '';
    installPhase = ''
      cp -r . $out
      rm -rf $out/.cache
    '';
  };
in
buildGoModule {
  pname = "otelcol-corbet";
  inherit version;
  src = gen;
  vendorHash = null; # the vendor tree is part of src
  env.CGO_ENABLED = "0";
  # Prometheus' service discovery plugins are the bulk of the binary (the receiver links github.com/prometheus/prometheus/plugins): only static, file
  # and http (always in) and kubernetes (the receiver imports it directly) are kept; the other ~25 cloud SDs are left out.
  tags = [ "remove_all_sd" ];
  ldflags = [ "-s" "-w" ];
  subPackages = [ "." ];
  postInstall = ''
    mv $out/bin/* $out/bin/otelcol-corbet 2>/dev/null || true
  '';
  doCheck = false;
  meta = {
    description = "Minimal OpenTelemetry Collector of the Corbet fleet (ocb build)";
    mainProgram = "otelcol-corbet";
    license = lib.licenses.asl20;
  };
}
