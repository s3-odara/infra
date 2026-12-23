{ lib }:

let
  apex = "odarah.org";
  pushEndpointHost = "updates.push.${apex}";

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
        "dav.odarah.org"
        "push.${apex}"
        pushEndpointHost
      ];
      pubkeySha256 = "bf1a054c0f4e0477ba4b4016ad97e936eca3acd96f93ac6d5b0a20573032b215";
    };

    prosody = {
      domain = "xmpp.odarah.org";
      extraDomainNames = [
        "conference.xmpp.odarah.org"
        "share.xmpp.odarah.org"
      ];
      pubkeySha256 = "b28d146a7c48c9d6ed550b601266375f3659fce2992b7b169e601add4462d290";
    };

    rtc = {
      domain = "turn.odarah.org";
      extraDomainNames = [ ];
      pubkeySha256 = "47a2bac93cf6bec26953ddb018016e0387b77f1792c0e578404cf722b49743d6";
    };
  };

  allDomains = p: [ p.domain ] ++ p.extraDomainNames;
in
{
  inherit
    apex
    profiles
    pushEndpointHost
    ;

  profileDomains = name: allDomains profiles.${name};

  acmeUpdateOwners = name: map toAcmeUpdateOwner (allDomains profiles.${name});

  ctMonitorCertificates = lib.mapAttrsToList (name: p: {
    inherit name;
    inherit (p) pubkeySha256;
    dnsNames = lib.sort builtins.lessThan (allDomains p);
  }) profiles;
}
