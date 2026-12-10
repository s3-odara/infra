let
  topology = builtins.fromJSON (builtins.readFile ../topology.json);
  gateway_ipv4 = builtins.head (builtins.split "/" topology.network_ipv4);
  octets = builtins.filter builtins.isString (builtins.split "\\." gateway_ipv4);
  prefix24 = "${builtins.elemAt octets 0}.${builtins.elemAt octets 1}.${builtins.elemAt octets 2}";
in
{
  inherit (topology)
    network_ipv4
    hosts
    guests
    ;
  inherit gateway_ipv4;
  guestAddress = name: "${prefix24}.${toString topology.guests.${name}.host_id}";
}
