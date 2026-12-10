# Lib functions for host creation
{
  inputs,
  customPackageOverlay,
}:
let
  linuxSystem = "x86_64-linux";
  lib = inputs.nixpkgs.lib;

  nixpkgs-unstable = import inputs.nixpkgs {
    system = linuxSystem;
    config.allowUnfreePredicate =
      pkg:
      builtins.elem (lib.getName pkg) [
        "claude-code"
      ];
  };

  # Common modules shared across all host types
  commonModules =
    withSops:
    [
      inputs.homeManager-stable.nixosModules.home-manager
    ]
    ++ lib.optionals withSops [ inputs.sops-nix.nixosModules.sops ];

  # Pin nixpkgs registry to stable
  pinRegistry =
    { ... }:
    {
      nix.registry.nixpkgs.flake = inputs.nixpkgs-stable;
    };

  # Default home-manager setup for a user
  mkHomeManagerConfig =
    {
      username,
      homeModule,
      sopsModule ? null,
      withGUI ? false,
      withSops ? true,
      gitSigningKey ? null,
      obsidian_dir ? null,
      win_home_dir ? null,
      extraSpecialArgs ? { },
    }:
    {
      home-manager = {
        useGlobalPkgs = true;
        extraSpecialArgs = {
          inherit
            withGUI
            gitSigningKey
            nixpkgs-unstable
            obsidian_dir
            win_home_dir
            ;
        }
        // extraSpecialArgs;
        users.${username} = {
          imports = [ homeModule ] ++ lib.optionals (withSops && sopsModule != null) [ sopsModule ];
        };
        sharedModules = lib.optionals withSops [
          inputs.sops-nix.homeManagerModules.sops
        ];
      };
    };

  # Base host configuration builder
  mkHost =
    {
      hostname,
      system ? linuxSystem,
      stateVersion,
      withSops ? true,
      modules,
      specialArgs ? { },
    }:
    let
      proxmox-nixos = inputs.proxmox-nixos or null;
    in
    inputs.nixpkgs-stable.lib.nixosSystem {
      inherit system;
      specialArgs = {
        inherit
          inputs
          customPackageOverlay
          nixpkgs-unstable
          hostname
          stateVersion
          proxmox-nixos
          ;
      }
      // specialArgs;
      modules = [
        pinRegistry
      ]
      ++ (commonModules withSops)
      # nix-cache-substituters needs system sops; tie it to withSops rather
      # than a separate flag. Hosts with withSops on are expected to have
      # the system.yaml netrc decryptable.
      ++ lib.optionals withSops [ ../hosts/modules/nix-cache-substituters.nix ]
      ++ modules;
    };

  # WSL-specific host builder
  mkWSLHost =
    {
      hostname,
      stateVersion,
      withDocker ? true,
      withGUI ? false,
      # Options for nixconf.bommaNode (hosts/modules/bomma-node.nix); null leaves the node off.
      bommaNode ? null,
      gitSigningKey,
      obsidian_dir ? null,
      win_home_dir ? null,
      extraModules ? [ ],
      extraSpecialArgs ? { },
    }:
    mkHost {
      inherit hostname stateVersion;
      specialArgs = {
        inherit withDocker;
      }
      // extraSpecialArgs;
      modules = [
        ../hosts/modules/bomma-node.nix
        ../hosts/commonWSL-configuration.nix
        (mkHomeManagerConfig {
          username = "deepak";
          homeModule = ../home/deepak/home.nix;
          sopsModule = ../home/deepak/sops.nix;
          inherit
            withGUI
            gitSigningKey
            obsidian_dir
            win_home_dir
            ;
        })
        inputs.NixOS-WSL-stable.nixosModules.wsl
      ]
      ++ lib.optional (bommaNode != null) {
        nixconf.bommaNode = bommaNode // {
          enable = true;
        };
      }
      ++ extraModules;
    };

  # VM-specific host builder with QEMU agent and VM niceties
  mkVMHost =
    {
      hostname,
      stateVersion,
      withDocker ? false,
      withGUI ? false,
      withSops ? false,
      gitSigningKey,
      # VM-specific options
      withQemuAgent ? true,
      withCloudInit ? false,
      withGrowpart ? true,
      withSerialConsole ? true,
      extraModules ? [ ],
      extraSpecialArgs ? { },
    }:
    mkHost {
      inherit
        hostname
        stateVersion
        withSops
        ;
      specialArgs = {
        inherit
          withDocker
          withQemuAgent
          withCloudInit
          withGrowpart
          withSerialConsole
          ;
      }
      // extraSpecialArgs;
      modules = [
        ../hosts/commonVM-configuration.nix
        (mkHomeManagerConfig {
          username = "deepak";
          homeModule = ../home/deepak/home.nix;
          sopsModule = ../home/deepak/sops.nix;
          inherit withGUI withSops gitSigningKey;
        })
      ]
      ++ extraModules;
    };

  # Single-purpose server VM builder: commonServer-configuration.nix only, no personal home-manager environment.
  mkServerHost =
    {
      hostname,
      stateVersion,
      extraModules ? [ ],
      extraSpecialArgs ? { },
    }:
    mkHost {
      inherit hostname stateVersion;
      withSops = false;
      specialArgs = extraSpecialArgs;
      modules = [ ../hosts/commonServer-configuration.nix ] ++ extraModules;
    };

  # Desktop/physical host builder
  mkDesktopHost =
    {
      hostname,
      stateVersion,
      hardwareConfig,
      withDocker ? true,
      withGUI ? true,
      gitSigningKey,
      extraModules ? [ ],
      extraSpecialArgs ? { },
    }:
    mkHost {
      inherit hostname stateVersion;
      specialArgs = {
        inherit withDocker;
      }
      // extraSpecialArgs;
      modules = [
        hardwareConfig
        (mkHomeManagerConfig {
          username = "deepak";
          homeModule = ../home/deepak/home.nix;
          sopsModule = ../home/deepak/sops.nix;
          inherit withGUI gitSigningKey;
        })
      ]
      ++ extraModules;
    };

  # Proxmox-NixOS bare-metal host builder
  # Runs Proxmox VE services on top of a NixOS kernel.
  # Use for physical servers where the Proxmox installer kernel is problematic.
  mkProxmoxHost =
    {
      hostname,
      stateVersion,
      hardwareConfig,
      ipAddress,
      withDocker ? false,
      withGUI ? false,
      withSops ? true,
      gitSigningKey,
      # Proxmox-specific options
      bridges ? [ "vmbr0" ],
      vms ? { },
      # LAN CIDR this host advertises as a tailnet subnet router
      lanSubnet ? "192.168.1.0/24",
      # Physical NIC enslaved to vmbr0; also where tailscale offloads are tuned
      uplinkInterface ? "eno4",
      # GRUB target, as a stable /dev/disk/by-id path (no default — it is per-machine)
      bootDevice,
      extraModules ? [ ],
      extraSpecialArgs ? { },
    }:
    mkHost {
      inherit
        hostname
        stateVersion
        withSops
        ;
      specialArgs = {
        inherit
          withDocker
          ipAddress
          bridges
          vms
          lanSubnet
          uplinkInterface
          bootDevice
          ;
      }
      // extraSpecialArgs;
      modules = [
        hardwareConfig
        ../hosts/proxmox-configuration.nix
        (mkHomeManagerConfig {
          username = "deepak";
          homeModule = ../home/deepak/home.nix;
          sopsModule = ../home/deepak/sops.nix;
          inherit withGUI withSops gitSigningKey;
        })
        # proxmox-nixos overlay and module are applied in proxmox-configuration.nix
        # via the inputs.proxmox-nixos reference passed through specialArgs
      ]
      ++ extraModules;
    };

  # Standalone home-manager configuration builder (for flake outputs)
  # Usage: home-manager switch --flake .#username
  mkHomeConfiguration =
    {
      username,
      homeModule,
      sopsModule ? null,
      system ? linuxSystem,
      withGUI ? false,
      withSops ? true,
      gitSigningKey ? null,
      obsidian_dir ? null,
      win_home_dir ? null,
      extraSpecialArgs ? { },
    }:
    let
      # Allow unfree packages like Discord, Obsidian for GUI configs
      unfreePackages = [
        "claude-code"
        "discord"
        "obsidian"
      ];
      pkgs = import inputs.nixpkgs-stable {
        inherit system;
        overlays = [ customPackageOverlay ];
        config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) unfreePackages;
      };
      pkgs-unstable = import inputs.nixpkgs {
        inherit system;
        overlays = [ customPackageOverlay ];
        config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) unfreePackages;
      };
    in
    inputs.homeManager-stable.lib.homeManagerConfiguration {
      inherit pkgs;
      extraSpecialArgs = {
        inherit
          withGUI
          username
          gitSigningKey
          obsidian_dir
          win_home_dir
          ;
        nixpkgs-unstable = pkgs-unstable;
      }
      // extraSpecialArgs;
      modules = [
        homeModule
      ]
      ++ lib.optionals withSops (
        [ inputs.sops-nix.homeManagerModules.sops ] ++ lib.optionals (sopsModule != null) [ sopsModule ]
      );
    };

in
{
  inherit
    mkHost
    mkWSLHost
    mkVMHost
    mkServerHost
    mkDesktopHost
    mkProxmoxHost
    mkHomeConfiguration
    nixpkgs-unstable
    ;
}
