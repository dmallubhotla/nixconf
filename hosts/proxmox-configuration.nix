# Base configuration for bare-metal Proxmox-NixOS hosts.
# Runs Proxmox VE services on top of a NixOS kernel, avoiding the
# Proxmox installer kernel entirely. Useful when the PVE kernel causes
# hardware issues (MCEs, driver conflicts) that the NixOS kernel handles.
{
  pkgs,
  lib,
  customPackageOverlay,
  hostname,
  stateVersion,
  proxmox-nixos,
  ipAddress,
  bridges ? [ "vmbr0" ],
  vms ? { },
  withDocker ? false,
  lanSubnet,
  uplinkInterface,
  bootDevice,
  ...
}:
let
  custom-fonts = import ../fonts { inherit pkgs; };
in
{
  imports = [
    # Proxmox VE NixOS module
    proxmox-nixos.nixosModules.proxmox-ve
  ];

  nixpkgs.overlays = [
    customPackageOverlay
    proxmox-nixos.overlays.x86_64-linux
  ];

  # Use the binary cache for proxmox-nixos to avoid expensive rebuilds
  nix.settings = {
    substituters = [
      "https://cache.nixos.org"
      "https://cache.saumon.network/proxmox-nixos"
    ];
    trusted-public-keys = [
      "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
      "proxmox-nixos:D9RYSWpQQC/msZUWphOY2I5RLH5Dd6yQcaHIuug7dWM="
    ];
    trusted-users = [
      "root"
      "@wheel"
    ];
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    download-buffer-size = 524288000;
  };

  # Proxmox VE service configuration
  services.proxmox-ve = {
    enable = true;
    inherit ipAddress;
    inherit bridges;
    vms = lib.mkIf (vms != { }) vms;
  };
  # proxmox-nixos wraps pve-manager with zstd, rsync and lvm2 for backups but not tar, so every vzdump fails with "unable to find command 'tar'".
  # pvescheduler runs the scheduled jobs and pvedaemon the ones started from the UI or API.
  systemd.services.pvescheduler.path = [ pkgs.gnutar ];
  systemd.services.pvedaemon.path = [ pkgs.gnutar ];
  # Without it there is no mount.nfs helper, so NFS storages like alan_nigel never mount.
  boot.supportedFilesystems = [ "nfs" ];

  # Boot: bare metal, not a VM.
  # Address the disk by stable /dev/disk/by-id path — bare sdX names shift when install media is present,
  # which is how this ended up pointing at a nonexistent /dev/sdb and failing every grub-install.
  boot.loader.grub = {
    enable = true;
    device = bootDevice;
  };
  # boot.loader.efi.canTouchEfiVariables = true;

  # Dell PowerEdge hardware support
  boot.initrd.availableKernelModules = [
    # SCSI/SATA controllers (PERC H730, PERC H310, etc.)
    "megaraid_sas"
    "mpt3sas"
    "ahci"
    "xhci_pci"
    # Network
    "igb"
    "bnx2"
    "bnx2x"
    "be2net"
    "tg3"
    # Storage
    "sd_mod"
    "sr_mod"
  ];

  boot.kernelModules = [
    "kvm-intel" # or kvm-amd depending on CPU
    "megaraid_sas"
    "ipmi_devintf"
    "ipmi_si" # iDRAC/IPMI support
    "dm-thin-pool" # LVM thin provisioning for local-lvm
  ];

  # Enable IP forwarding for VM networking
  boot.kernel.sysctl = {
    "net.ipv4.ip_forward" = 1;
    "net.ipv6.conf.all.forwarding" = 1;
  };

  networking.hostName = hostname;
  networking.useDHCP = lib.mkDefault false; # Proxmox manages networking

  # The bridge vmbr0 is configured here; Proxmox just references it by name.
  # Set uplinkInterface per host to match the hardware — `ip link` on the installed system.
  networking.bridges.vmbr0.interfaces = [ uplinkInterface ];
  networking.interfaces.vmbr0 = {
    useDHCP = lib.mkDefault true;
  };

  system.stateVersion = stateVersion;

  # User account (same pattern as commonVM)
  users.users.deepak = {
    isNormalUser = true;
    home = "/home/deepak";
    description = "Deepak Mallubhotla";
    extraGroups = [
      "wheel"
      "networkmanager"
      "users"
    ]
    ++ lib.optionals withDocker [ "docker" ];
    shell = pkgs.zsh;
    initialHashedPassword = "$y$j9T$cVagC4LC8iTozPVAW5uE10$vZiit3Ohx/fwA87p0C.9tzfz0D3ytec.hClUvOjnjF1";
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC+yAxaiQ+98tfV2aAkwDVvWzEz5UCnkunrXzSkG8omp dmallubhotla@gmail.com"
    ];
  };

  # Terraform/OpenTofu service account for Proxmox API (PAM auth)
  users.users.terraform = {
    isNormalUser = true;
    home = "/home/terraform";
    shell = pkgs.bash;
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC+yAxaiQ+98tfV2aAkwDVvWzEz5UCnkunrXzSkG8omp dmallubhotla@gmail.com"
    ];
  };

  programs.zsh.enable = true;

  environment.systemPackages = with pkgs; [
    wget
    vim
    git
    htop
    iotop
    pciutils
    usbutils
    ipmitool # Dell iDRAC/IPMI management
    smartmontools # Disk health
    lm_sensors # Hardware temperature monitoring
    tailscale
    gnupg
    pinentry-curses
    # needed for lvm on proxmox
    gptfdisk # provides sgdisk
    lvm2 # provides pvcreate, vgcreate etc.
  ];

  fonts.packages = with pkgs; [
    fira-code
    fira-code-symbols
    custom-fonts.custom-fonts
  ];

  programs.gnupg.agent = {
    enable = true;
    pinentryPackage = pkgs.pinentry-curses;
    enableSSHSupport = true;
  };

  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
    };
  };

  # Bare-metal Proxmox hosts double as the tailnet's subnet routers, so remote
  # access to the LAN never depends on a VM or on the k8s cluster being up.
  # Both hosts advertise the same CIDR; tailscale fails over between them.
  services.tailscale = {
    enable = true;
    port = 62532;
    # "server" enables the IP-forwarding sysctls a subnet router / exit node needs.
    # Without it the routes below are advertised but silently never forward.
    useRoutingFeatures = "server";
    extraSetFlags = [
      "--operator=deepak"
      "--advertise-routes=${lanSubnet}"
      "--advertise-exit-node"
    ];
  };

  # Without UDP GRO forwarding the kernel re-segments forwarded tailscale traffic
  # and subnet-router/exit-node throughput drops hard.
  # Applied to the physical uplink rather than vmbr0 — offload knobs don't exist on a bridge.
  systemd.services.tailscale-uplink-offload = {
    description = "Tune ${uplinkInterface} offloads for tailscale subnet routing";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.ethtool}/bin/ethtool -K ${uplinkInterface} rx-udp-gro-forwarding on rx-gro-list off";
    };
  };

  # A rebuild that restarts vmbr0-netdev deletes and recreates the bridge, and every running VM's tap is left with no master: the VMs keep running, unplugged.
  # Proxmox plugs taps only at VM start, so re-plug any orphaned tap whenever the bridge comes back.
  # Bound to the device, not vmbr0-netdev: during a switch, ordering after netdev let this run before the new bridge existed.
  systemd.services.pve-tap-reattach = {
    description = "Re-attach orphaned VM taps after vmbr0 is recreated";
    wantedBy = [ "sys-subsystem-net-devices-vmbr0.device" ];
    bindsTo = [ "sys-subsystem-net-devices-vmbr0.device" ];
    after = [ "sys-subsystem-net-devices-vmbr0.device" ];
    path = with pkgs; [
      iproute2
      gnused
      gnugrep
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      shopt -s nullglob
      for dev in /sys/class/net/tap*; do
        tap=''${dev##*/}
        [[ $tap =~ ^tap([0-9]+)i([0-9]+)$ ]] || continue
        [ -e "$dev/master" ] && continue
        vmid=''${BASH_REMATCH[1]}
        net=net''${BASH_REMATCH[2]}
        conf=/etc/pve/local/qemu-server/$vmid.conf
        # Snapshot sections follow the first [name] line and carry their own netN.
        line=$(sed -n "/^\[/q; s/^$net: //p" "$conf" 2>/dev/null || true)
        bridge=$(grep -oP '(^|,)bridge=\K[^,]+' <<<"$line" || true)
        if [ -z "$bridge" ]; then
          echo "$tap: no bridge for $net in $conf, left unplugged"
          continue
        fi
        # Firewall and VLAN NICs plug through fwbr/bridge vlan, which a bare master set would get wrong.
        if grep -qE '(^|,)(firewall=1|tag=|trunks=)' <<<"$line"; then
          echo "$tap: firewall or VLAN NIC, re-plug by hand"
          continue
        fi
        if [ ! -e "/sys/class/net/$bridge" ]; then
          echo "$tap: bridge $bridge does not exist, left unplugged"
          continue
        fi
        ip link set "$tap" master "$bridge"
        ip link set "$tap" up
        echo "$tap: re-attached to $bridge"
      done
    '';
  };

  # Scraped by the homelab cluster's Prometheus on :9633 (vmbr0 is trusted).
  # Autoscan finds the directly attached SSD and, as megaraid,N, the disks behind the PERC.
  services.prometheus.exporters.smartctl.enable = true;
  # smartctl mknods this node on first use, which the exporter's sandbox can't; disks behind a PERC are read through it.
  systemd.services.megaraid-ioctl-node = {
    wantedBy = [ "prometheus-smartctl-exporter.service" ];
    before = [ "prometheus-smartctl-exporter.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      major=$(sed -n 's/^ *\([0-9]*\) megaraid_sas_ioctl$/\1/p' /proc/devices)
      [ -n "$major" ] || exit 0
      [ -e /dev/megaraid_sas_ioctl_node ] || mknod /dev/megaraid_sas_ioctl_node c "$major" 0
      chgrp disk /dev/megaraid_sas_ioctl_node
      chmod 0660 /dev/megaraid_sas_ioctl_node
    '';
  };
  systemd.services.prometheus-smartctl-exporter.serviceConfig = {
    DeviceAllow = lib.mkOverride 40 [
      "block-blkext rw"
      "block-sd rw"
      "char-nvme rw"
      "char-megaraid_sas_ioctl rw"
    ];
    # smartctl's megaraid scan gives up when it can't read /proc/devices.
    ProcSubset = lib.mkForce "all";
  };

  networking.firewall = {
    enable = true;
    allowedTCPPorts = [
      22 # SSH
      8006 # Proxmox web UI
      3128 # Proxmox SPICE proxy
    ];
    allowedUDPPorts = [
      62532 # Tailscale
      5405 # Corosync (cluster, if joining Alan)
    ];
    # Allow all traffic on the bridge interface (VM networking)
    trustedInterfaces = [
      "vmbr0"
      "tailscale0"
    ];
  };

  time.timeZone = "America/Chicago";

  virtualisation.docker = lib.mkIf withDocker {
    enable = true;
    package = pkgs.docker_29;
  };

  nixpkgs.config.allowUnfree = false;

  documentation = {
    dev.enable = true;
    man.cache.enable = true;
    nixos.enable = true;
  };
}
