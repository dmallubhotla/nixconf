# Lean base for single-purpose server VMs on Proxmox (OVMF, q35, virtio-scsi).
# Unlike commonVM-configuration.nix this carries no personal dev environment: no home-manager, fonts, docker or agent services.
# The disk layout matches nixpkgs' qemu-efi image, so `system.build.images.qemu-efi` bootstraps the VM and nixos-rebuild takes over.
{
  config,
  lib,
  modulesPath,
  hostname,
  stateVersion,
  ...
}:
{
  imports = [ (modulesPath + "/profiles/qemu-guest.nix") ];

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.growPartition = true;
  boot.kernelParams = [
    "console=ttyS0,115200"
    "console=tty1"
  ];

  fileSystems."/" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "ext4";
    autoResize = true;
  };
  fileSystems."/boot" = {
    device = "/dev/disk/by-label/ESP";
    fsType = "vfat";
  };

  networking.hostName = hostname;
  networking.useDHCP = lib.mkDefault true;
  networking.firewall.enable = true;

  services.qemuGuest.enable = true;
  services.fstrim.enable = true;

  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
    };
  };

  # Each host sets users.users.deepak.openssh.authorizedKeys.keys with its own <source>_to_<host> keys.
  users.users.deepak = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
  };
  assertions = [
    {
      assertion = config.users.users.deepak.openssh.authorizedKeys.keys != [ ];
      message = "${hostname}: set users.users.deepak.openssh.authorizedKeys.keys, or SSH is locked out.";
    }
  ];
  # Key-only SSH and no password set, so nixos-rebuild --target-host can sudo unattended.
  security.sudo.wheelNeedsPassword = false;

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    trusted-users = [ "@wheel" ];
  };
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 30d";
  };

  time.timeZone = "America/Chicago";
  system.stateVersion = stateVersion;
}
