{ lib }:

let
  apex = "odarah.org";

  toAcmeUpdateOwner =
    domain:
    if domain == apex then
      "_acme-challenge.${apex}."
    else
      let
        sub = lib.removeSuffix ".${apex}" domain;
      in
      "${builtins.replaceStrings [ "." ] [ "-" ] sub}._acme-challenge.${apex}.";

  profiles = {
    nginx = {
      domain = "matrix.odarah.org";
      extraDomainNames = [
        "odarah.org"
        "cinny.matrix.odarah.org"
        "element.matrix.odarah.org"
        "meet.odarah.org"
        "rtc.matrix.odarah.org"
        "sable.matrix.odarah.org"
        "push.matrix.odarah.org"
        "dav.odarah.org"
      ];
      pubkeySha256 = "b6691bdac9607f2d47df771acbb6b0bc231baf680435997b92b74ce2cbbb060c";
    };

    prosody = {
      domain = "xmpp.odarah.org";
      extraDomainNames = [
        "conference.xmpp.odarah.org"
        "share.xmpp.odarah.org"
      ];
      pubkeySha256 = "63b7ac93e4d7f23b04359d2892e3ead081d5fcf632bf266d099b3c351bca4b6e";
    };

    rtc = {
      domain = "turn.odarah.org";
      extraDomainNames = [ ];
      pubkeySha256 = "fdb58517af42dcbf5ac5ae62082c7797bee5845bfd8ba9fa128a6f2d4880f041";
    };
  };

  allDomains = p: [ p.domain ] ++ p.extraDomainNames;
in
{
  inherit apex profiles;

  acmeUpdateOwners = name: map toAcmeUpdateOwner (allDomains profiles.${name});

  ctMonitorCertificates = lib.mapAttrsToList (name: p: {
    inherit name;
    inherit (p) pubkeySha256;
    dnsNames = lib.sort builtins.lessThan (allDomains p);
  }) profiles;
}
