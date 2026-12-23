# Internet-only destination exclusions shared with tofu/acls.tf.
# Put any required local-service exceptions before matching these sets.
let
  ipv4 = builtins.fromJSON (builtins.readFile ../non-public-ipv4.json);
  ipv6 = builtins.fromJSON (builtins.readFile ../non-public-ipv6.json);
  # Unbound needs explicit ULA, link-local, and multicast exclusions too,
  # whereas nftables whitelists 2000::/3 and Incus ACL handles them separately.
  ipv6LocalAndMulticast = [
    "fc00::/7"
    "fe80::/10"
    "ff00::/8"
  ];
in
{
  inherit ipv4 ipv6;
  all = ipv4 ++ ipv6 ++ ipv6LocalAndMulticast;
}
