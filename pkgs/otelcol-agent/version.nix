# The version of the agent build (pkgs/otelcol-agent) and the tag of any image made from it: the OpenTelemetry release of the cotl builder-config.yaml, then the
# component set. Bump the suffix whenever the component set of the cotl release changes: a node that imports a new image under an old tag keeps running the old binary, and a pod that
# meets a config naming a component its binary lacks does not start. Plain data, readable without a package set.
"0.155.0-agent2"
