# Plex Media Server VM on box01 (vmid 301), with the iGPU passed through for QuickSync.
{ lib, pkgs, ... }:
let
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
    # At least NAS1's version: its migrated database can't be opened by an older server. Drop once nixpkgs catches up.
    package = pkgs.plex.override {
      plexRaw = pkgs.plexRaw.overrideAttrs (_: rec {
        version = "1.43.5.11079-b3b13e506";
        src = pkgs.fetchurl {
          url = "https://downloads.plex.tv/plex-media-server-new/${version}/debian/plexmediaserver_${version}_amd64.deb";
          hash = "sha256-dOmnHJfgbW6SXMQ5gnkUH9g47p30RvkOdpYU+iyHogY=";
        };
      });
    };
  };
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

  fileSystems = lib.mapAttrs (_: device: {
    inherit device;
    fsType = "nfs";
    options = [
      "nfsvers=4.1"
      "ro"
      "_netdev"
    ];
  }) mediaMounts;
  # Never start against an empty mountpoint: a scan would mark the whole library missing.
  systemd.services.plex.unitConfig.RequiresMountsFor = lib.attrNames mediaMounts;
}
