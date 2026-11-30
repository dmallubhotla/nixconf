# Plex Media Server VM on box01 (vmid 301), with the iGPU passed through for QuickSync.
{ lib, pkgs, ... }:
let
  # At least NAS1's version: its migrated database can't be opened by an older server. Drop once nixpkgs catches up.
  plexRaw = pkgs.plexRaw.overrideAttrs (_: rec {
    version = "1.43.5.11079-b3b13e506";
    src = pkgs.fetchurl {
      url = "https://downloads.plex.tv/plex-media-server-new/${version}/debian/plexmediaserver_${version}_amd64.deb";
      hash = "sha256-dOmnHJfgbW6SXMQ5gnkUH9g47p30RvkOdpYU+iyHogY=";
    };
  });
  # Plex's own build, with the `collating` FTS tokenizer its schema needs; stock sqlite3 can't check these databases.
  plexSqlite = "${plexRaw}/lib/plexmediaserver/Plex SQLite";
  backupDir = "/mnt/plex-backup";
  backupDays = 14;
  textfileDir = "/var/lib/node-exporter-textfile";
  # Mounted at the paths NAS1's Synology Plex sees, so migrated library definitions and the *arr "Map Paths" settings stay valid.
  mediaMounts = {
    "/volume1/nigelrichardsmapped/deluge" = "192.168.1.62:/volume2/deluge";
    "/volume1/nigelrichardsmapped/yt-dl" = "192.168.1.62:/volume2/yt-dl";
    "/volume1/media" = "192.168.1.61:/volume1/media";
  };
in
{
  nixpkgs.config.allowUnfreePredicate =
    pkg:
    builtins.elem (lib.getName pkg) [
      "plex"
      "plexmediaserver"
    ];

  # Static, below the router's DHCP pool. Mirrors what DHCP handed out: Pi-hole first, router as fallback.
  networking.useDHCP = false;
  networking.interfaces.ens18.ipv4.addresses = [
    {
      address = "192.168.1.9";
      prefixLength = 24;
    }
  ];
  networking.defaultGateway = "192.168.1.1";
  networking.nameservers = [
    "192.168.1.13"
    "192.168.1.1"
  ];
  networking.search = [ "home" ];

  users.users.deepak.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG0+y8k7BqbSP/SIUomYjlTrgSHO8oSnXkJIze9tAeQ1 nixosWSLEggYoke_to_plex"
  ];

  services.plex = {
    enable = true;
    openFirewall = true;
    accelerationDevices = [ "/dev/dri/renderD128" ];
    package = pkgs.plex.override { inherit plexRaw; };
  };
  # Scraped by the homelab cluster's Prometheus; its pods leave through the Talos node IPs (.70-.77).
  services.prometheus.exporters.node = {
    enable = true;
    enabledCollectors = [ "systemd" ];
    extraFlags = [ "--collector.textfile.directory=${textfileDir}" ];
  };
  # Not openFirewall + firewallFilter: that filter is also fed to ip6tables, which rejects an IPv4 source.
  networking.firewall.extraCommands = "iptables -A nixos-fw -p tcp -s 192.168.1.64/28 --dport 9100 -j nixos-fw-accept";
  # Owned by plex so plex-db-backup can publish its last-success timestamp there.
  systemd.tmpfiles.rules = [ "d ${textfileDir} 0755 plex plex -" ];

  users.users.plex.extraGroups = [
    "render"
    "video"
  ];

  # GuC/HuC firmware: without it HuC is off and QuickSync loses low-power encode and bitrate control.
  hardware.enableRedistributableFirmware = true;
  boot.kernelParams = [ "i915.enable_guc=3" ];

  # Plex ships its own VA driver; the media driver is for vainfo checks, the compute runtime is OpenCL for HDR tone mapping.
  hardware.graphics = {
    enable = true;
    extraPackages = [
      pkgs.intel-media-driver
      pkgs.intel-compute-runtime
    ];
  };
  environment.systemPackages = [
    pkgs.libva-utils
    pkgs.intel-gpu-tools
  ];

  fileSystems =
    lib.mapAttrs (_: device: {
      inherit device;
      fsType = "nfs";
      options = [
        "nfsvers=4.1"
        "ro"
        "_netdev"
      ];
    }) mediaMounts
    // {
      # Daily consistent snapshots of what can't be rebuilt; the weekly vzdump covers the rest.
      ${backupDir} = {
        device = "192.168.1.62:/volume2/plex_backup";
        fsType = "nfs";
        options = [
          "nfsvers=4.1"
          "_netdev"
          "noauto"
          "x-systemd.automount"
          "x-systemd.idle-timeout=600"
        ];
      };
    };
  # Never start against an empty mountpoint: a scan would mark the whole library missing.
  systemd.services.plex.unitConfig.RequiresMountsFor = lib.attrNames mediaMounts;

  systemd.services.plex-db-backup = {
    description = "Back up Plex's databases and Preferences.xml to nigel";
    unitConfig.RequiresMountsFor = [ backupDir ];
    path = [ pkgs.zstd ];
    serviceConfig = {
      Type = "oneshot";
      # As plex, so a run while Plex is stopped can't leave root-owned -wal/-shm files behind.
      User = "plex";
      Group = "plex";
      Nice = 10;
      IOSchedulingClass = "idle";
      PrivateTmp = true;
    };
    script = ''
      set -euo pipefail
      src="/var/lib/plex/Plex Media Server"
      out="${backupDir}/$(date +%F)"
      mkdir -p "$out"
      for f in com.plexapp.plugins.library.db com.plexapp.plugins.library.blobs.db; do
        # The online backup API gives a consistent snapshot while Plex writes; a file copy doesn't.
        "${plexSqlite}" "$src/Plug-in Support/Databases/$f" ".backup '/tmp/$f'"
        # A corrupt snapshot fails the unit; retention is by age, so it can't push good copies out.
        [ "$("${plexSqlite}" "/tmp/$f" "pragma quick_check;")" = ok ]
        zstd -q -f -T0 --rm "/tmp/$f" -o "$out/$f.zst"
      done
      zstd -q -f "$src/Preferences.xml" -o "$out/Preferences.xml.zst"
      find "${backupDir}" -mindepth 1 -maxdepth 1 -type d -mtime +${toString backupDays} -exec rm -rf {} +
      # Last, so a stale timestamp means no complete backup; written via rename so a scrape never reads half a file.
      echo "plex_db_backup_last_success_timestamp_seconds $(date +%s)" > "${textfileDir}/plex_db_backup.prom.tmp"
      mv "${textfileDir}/plex_db_backup.prom.tmp" "${textfileDir}/plex_db_backup.prom"
    '';
  };
  systemd.timers.plex-db-backup = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 04:00";
      Persistent = true;
      RandomizedDelaySec = "15m";
    };
  };
}
