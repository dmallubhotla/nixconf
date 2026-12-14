# A bommalata node run as deepak (a user service), so jobs share ~/projects, Claude Code's login and history, and the bomma CLI config.
# mkWSLHost imports this and enables it when given `bommaNode = { ... }`.
# The node connects to the server and with the key in ~/.config/bomma/config.toml, so nothing goes in sops.
{
  config,
  lib,
  inputs,
  pkgs,
  ...
}:
let
  cfg = config.nixconf.bommaNode;
  home = config.users.users.deepak.home;
  bomma = inputs.bommalata.packages.${pkgs.stdenv.hostPlatform.system}.bomma;
  workspaceDir = "${home}/.local/share/bomma/repos";
in
{
  options.nixconf.bommaNode = {
    enable = lib.mkEnableOption "a bommalata node running Claude Code jobs as deepak";

    dirs = lib.mkOption {
      type = lib.types.nonEmptyListOf lib.types.str;
      default = [ "${home}/projects" ];
      description = "Directories jobs may work in; the first is the default.";
    };

    driver = lib.mkOption {
      type = lib.types.enum [
        "print"
        "herdr"
      ];
      default = "print";
      description = "`print` refuses commands Claude Code's permissions don't allow; `herdr` stops the job and asks.";
    };

    allow = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Claude Code permission rules on top of ~/.claude/settings.json, which jobs already get.";
    };

    workspace = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Clone, on demand, any repository a task's GitHub App reaches into ~/.local/share/bomma/repos (`bomma node run --workspace`), so a new repository needs no checkout in ~/projects.";
    };

    maxJobs = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1;
      description = "Jobs the node runs at once; each is its own Claude Code session on the same subscription.";
    };

    sshKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "~/.ssh/nixosWSLEggYoke_to_github" ];
      description = "Passphrase-less keys git offers over ssh, since the shell's ssh-agent isn't reachable from a service.";
    };
  };

  config = lib.mkIf cfg.enable {
    # The node prunes idle clones in the workspace, so no directory it works in may hold or sit inside it.
    assertions = lib.optional cfg.workspace {
      assertion = lib.all (
        d:
        d != workspaceDir && !(lib.hasPrefix "${d}/" workspaceDir) && !(lib.hasPrefix "${workspaceDir}/" d)
      ) cfg.dirs;
      message = "nixconf.bommaNode: with workspace on, no dir may be ${workspaceDir}, hold it or be inside it.";
    };

    # Starts the user manager at boot, not first login, so the node is up whenever the distro is.
    users.users.deepak.linger = true;

    home-manager.users.deepak = {
      home.packages = [ bomma ];

      systemd.user.services.bomma-node = {
        Unit = {
          Description = "bommalata node running Claude Code jobs";
          After = [ "network-online.target" ];
        };
        Service = {
          ExecStart = lib.escapeShellArgs (
            [
              (lib.getExe bomma)
              "node"
              "run"
              "--driver"
              cfg.driver
              "--max-jobs"
              (toString cfg.maxJobs)
            ]
            ++ lib.optionals cfg.workspace [
              "--workspace"
              workspaceDir
            ]
            ++ lib.concatMap (dir: [
              "--dir"
              dir
            ]) cfg.dirs
            ++ lib.concatMap (rule: [
              "--allow"
              rule
            ]) cfg.allow
          );
          Environment = [
            # A user service doesn't read the shell profile; jobs need claude, git, herdr and the rest of the usual PATH.
            "PATH=/run/wrappers/bin:${home}/.nix-profile/bin:/etc/profiles/per-user/deepak/bin:/run/current-system/sw/bin"
            "DISABLE_AUTOUPDATER=1"
          ]
          # Quoted, or systemd splits the value at spaces and the service gets a bare `GIT_SSH_COMMAND=ssh`.
          ++ lib.optional (cfg.sshKeys != [ ]) (
            "\"GIT_SSH_COMMAND=ssh "
            + lib.concatMapStringsSep " " (k: "-i ${lib.replaceStrings [ "~" ] [ home ] k}") cfg.sshKeys
            + "\""
          );
          # The node reconnects by itself; this covers it being refused or the server being down.
          Restart = "always";
          RestartSec = 30;
        };
        Install.WantedBy = [ "default.target" ];
      };
    };
  };
}
