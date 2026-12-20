# SPDX-License-Identifier: MIT OR Apache-2.0
{
  pkgs,
  otelcol,
  name ? "corbet/otelcol",
  tag ? otelcol.version,
}:
pkgs.dockerTools.buildLayeredImage {
  inherit name tag;
  contents = [ pkgs.cacert ];
  config = {
    Entrypoint = [ "${otelcol}/bin/otelcol-corbet" ];
    User = "65534:65534";
  };
}
