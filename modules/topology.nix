let
  topology = builtins.fromJSON (builtins.readFile ../topology.json);
  gateway_ipv4 = builtins.head (builtins.split "/" topology.network_ipv4);
  octets = builtins.filter builtins.isString (builtins.split "\\." gateway_ipv4);
  prefix64 = builtins.head (builtins.split "::1/64$" topology.network_ipv6);
  hextets64 = builtins.filter builtins.isString (builtins.split ":" prefix64);
  ulaPrefix48 = "${builtins.elemAt hextets64 0}:${builtins.elemAt hextets64 1}:${builtins.elemAt hextets64 2}";
  bridgeSubnetId = builtins.elemAt hextets64 3;
  hexDigit = n: builtins.substring n 1 "0123456789abcdef";
  hexByte =
    n:
    let
      hi = builtins.div n 16;
    in
    (if hi == 0 then "" else hexDigit hi) + hexDigit (n - hi * 16);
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
  guestAddressIPv6 = name: "${prefix64}::${hexByte topology.guests.${name}.host_id}";
  ulaSubnetPrefix =
    subnet:
    assert subnet != bridgeSubnetId;
    "${ulaPrefix48}:${subnet}::";

}
