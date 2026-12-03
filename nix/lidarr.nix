# Lidarr: finds albums through Jackett, downloads them with Transmission (both
# in the vpn namespace, vpn-netns.nix), and copies each finished one into the
# music library Jellyfin already scans. Needs media.nix and vpn-netns.nix.
#
# Lidarr itself stays on the host's normal uplink: it only talks to its
# metadata API and MusicBrainz, and to Transmission and Jackett over the veth
# (whose host side Transmission's rpc-whitelist already lets in). It listens
# on localhost:8687; Caddy's LAN-only site on 8686, Lidarr's usual port, is the
# only way in. (Caddy's wildcard bind can't share a port with Lidarr's.)
#
# Its login is set here, not in the first-run dialog: until that dialog is
# done, Lidarr hands its API key to anyone who loads the page. Forms login is
# required for every client, LAN included (everything arrives through Caddy,
# so "disabled for local addresses" would let the whole LAN in), with the API
# key and the login from root-only files.
#
# The rest is set in its UI (see docs/runbook.md): Transmission and Jackett
# as download client and indexers, the music library as root folder, and
# "Use Hardlinks instead of Copy" off, so downloads stay put and keep seeding.
{ config, lib, pkgs, ... }:

let
  inherit (lib) mkOption mkEnableOption types;
  cfg = config.services.mediaStack.lidarr;
  port = 8687;
  lanPort = 8686;
  dataRoot = "/var/lib/lidarr";
  # systemd splits these settings on spaces, so quote each path.
  quote = p: ''"${p}"'';

  # Sets the login from credentialsFile through Lidarr's API, on every start.
  setLogin = pkgs.writeShellScript "lidarr-credentials" ''
    set -eu
    export PATH=${lib.makeBinPath [ pkgs.curl pkgs.jq pkgs.gnugrep pkgs.coreutils ]}
    key=$(grep -m1 '^LIDARR__AUTH__APIKEY=' "$CREDENTIALS_DIRECTORY/env" | cut -d= -f2-)
    [ -n "$key" ] || { echo "no LIDARR__AUTH__APIKEY in environmentFile"; exit 1; }
    api=http://127.0.0.1:${toString port}/api/v1
    for _ in $(seq 120); do
      curl -fsS -o /dev/null http://127.0.0.1:${toString port}/ping && break
      sleep 1
    done
    host=$(curl -fsS -H "X-Api-Key: $key" "$api/config/host")
    echo "$host" | jq --slurpfile login "$CREDENTIALS_DIRECTORY/login" '
      .authenticationMethod = "forms"
      | .authenticationRequired = "enabled"
      | .username = $login[0].username
      | .password = $login[0].password
      | .passwordConfirmation = $login[0].password' \
    | curl -fsS -o /dev/null -X PUT -H "X-Api-Key: $key" -H 'Content-Type: application/json' \
        --data-binary @- "$api/config/host/$(echo "$host" | jq -r .id)"
    echo "login set for $(jq -r .username "$CREDENTIALS_DIRECTORY/login")"
  '';
in
{
  options.services.mediaStack.lidarr = {
    enable = mkEnableOption "Lidarr, LAN-only, importing into an existing music library";
    musicDir = mkOption {
      type = types.str;
      example = "/mnt/media/Music";
      description = ''
        The music library Jellyfin scans, and Lidarr's root folder. It must be
        writable by the `media` group (setgid, 2775); Lidarr creates
        Artist/Album folders in it and never touches what's already there.
      '';
    };
    downloadDir = mkOption {
      type = types.str;
      default = config.services.vpnNamespace.downloadDir;
      defaultText = lib.literalExpression "config.services.vpnNamespace.downloadDir";
      description = "Where finished downloads land: Lidarr copies from here, so it needs the same path Transmission reports.";
    };
    environmentFile = mkOption {
      type = types.str;
      example = "/var/lib/secrets/lidarr.env";
      description = ''
        Root-only file with `LIDARR__AUTH__APIKEY=<32 hex characters>`
        (`openssl rand -hex 16`). Outside the Nix store, which anyone on the
        host can read. Setting it replaces any key Lidarr generated itself.
      '';
    };
    credentialsFile = mkOption {
      type = types.str;
      example = "/var/lib/secrets/lidarr-login.json";
      description = ''
        Root-only JSON, `{"username": "...", "password": "..."}`: the login
        for Lidarr's UI, set on every start.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = map (f: {
      assertion = !(lib.hasPrefix builtins.storeDir cfg.${f});
      message = "services.mediaStack.lidarr.${f} must be outside the Nix store, which anyone on the host can read.";
    }) [ "environmentFile" "credentialsFile" ];

    services.lidarr = {
      enable = true;
      openFirewall = false;
      environmentFiles = [ cfg.environmentFile ];
      settings = {
        server = {
          bindaddress = "127.0.0.1";
          inherit port;
        };
        auth = {
          method = "Forms";
          required = "Enabled";
          # The tailnet is CGNAT space (100.64.0.0/10); it gets no pass either.
          trustcgnatipaddresses = false;
        };
      };
    };
    users.users.lidarr.extraGroups = [ "media" ];

    services.mediaStack.lanSites.${toString lanPort} = "127.0.0.1:${toString port}";

    systemd.services.lidarr = {
      # Without the drive, fail rather than fill the root disk under the empty
      # mountpoint.
      unitConfig.RequiresMountsFor = map quote [ cfg.musicDir cfg.downloadDir ];
      serviceConfig = {
        UMask = "0002"; # imports stay writable for the rest of `media`
        # Of the data drives, only the library and the downloads exist for
        # Lidarr: the usual mount roots are empty tmpfs, with those two bound
        # back in at their own paths. Nothing else there is reachable, by any
        # path.
        TemporaryFileSystem = [ "/mnt:ro" "/media:ro" "/srv:ro" "/run/media:ro" ];
        BindPaths = map quote [ cfg.musicDir cfg.downloadDir ];
        ProtectSystem = "strict";
        ReadWritePaths = map quote [ dataRoot cfg.musicDir cfg.downloadDir ];
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        RestrictNamespaces = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        # .NET reads interface state over netlink.
        RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK" ];
        CapabilityBoundingSet = "";
        SystemCallFilter = [ "@system-service" "~@privileged" ];
        SystemCallArchitectures = "native";
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        RestrictRealtime = true;
        RemoveIPC = true;
        # Not MemoryDenyWriteExecute: .NET's JIT writes code at run time.
      };
    };

    systemd.services.lidarr-credentials = {
      description = "Set Lidarr's login from its credentials file";
      wantedBy = [ "lidarr.service" ];
      partOf = [ "lidarr.service" ];
      after = [ "lidarr.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = setLogin;
        LoadCredential = [ "env:${cfg.environmentFile}" "login:${cfg.credentialsFile}" ];
        DynamicUser = true;
        # It only ever talks to Lidarr on localhost.
        IPAddressAllow = "localhost";
        IPAddressDeny = "any";
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
        CapabilityBoundingSet = "";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        SystemCallFilter = [ "@system-service" "~@privileged" ];
      };
    };
  };
}
