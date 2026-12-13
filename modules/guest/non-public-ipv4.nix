# Internet-only destination exclusions shared with tofu/acls.tf.
# Put any required local-service exceptions before matching this set.
builtins.fromJSON (builtins.readFile ../../non-public-ipv4.json)
