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
# The rest is set in its UI (see docs/runbook.md): Transmission and Jackett
# as download client and indexers, the music library as root folder, and
# "Use Hardlinks instead of Copy" off, so downloads stay put and keep seeding.
{ config, lib, ... }:

let
  inherit (lib) mkOption mkEnableOption types;
  cfg = config.services.mediaStack.lidarr;
  port = 8687;
  lanPort = 8686;
  dataRoot = "/var/lib/lidarr";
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
  };

  config = lib.mkIf cfg.enable {
    services.lidarr = {
      enable = true;
      openFirewall = false;
      settings.server = {
        bindaddress = "127.0.0.1";
        inherit port;
      };
    };
    users.users.lidarr.extraGroups = [ "media" ];

    services.mediaStack.lanSites.${toString lanPort} = "127.0.0.1:${toString port}";

    systemd.services.lidarr = {
      # Without the drive, fail rather than fill the root disk under the empty
      # mountpoint.
      unitConfig.RequiresMountsFor = [ cfg.musicDir cfg.downloadDir ];
      serviceConfig = {
        UMask = "0002"; # imports stay writable for the rest of `media`
        # Of the data drives, only the library and the downloads exist for
        # Lidarr: the usual mount roots are empty tmpfs, with those two bound
        # back in at their own paths. Nothing else there is reachable, by any
        # path.
        TemporaryFileSystem = [ "/mnt:ro" "/media:ro" "/srv:ro" "/run/media:ro" ];
        BindPaths = [ cfg.musicDir cfg.downloadDir ];
        ProtectSystem = "strict";
        ReadWritePaths = [ dataRoot cfg.musicDir cfg.downloadDir ];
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
      };
    };
  };
}
