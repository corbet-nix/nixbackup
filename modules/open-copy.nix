# SPDX-License-Identifier: MIT OR Apache-2.0
# nixbackup.openCopy -- on a schedule, the Git clones that hold something locked with cflk, copied as they lie open on this machine's disk
# (`cbkp open-copy copy`), and the arrival proof that the copy is what they are (`cbkp open-copy check`).
#
# Everywhere but on that disk the content of those folders is locked, and every locked copy was written by one program. This is the one copy
# that program had no part in: plain files, made by rsync, to be read with anything. What is taken and left out, and when nothing is
# deleted, is written down in `cbkp` (src/open_copy.rs).
#
# `destination` holds the present state; its history is the snapshots of the dataset it lies on (pair it with whatever takes local
# snapshots there, and let this run before that).
{ config, lib, pkgs, ... }:

let
  cfg = config.nixbackup.openCopy;
  script =
    name: words:
    pkgs.writeShellScript "nixbackup-${name}" ''
      export PATH=${lib.makeBinPath [ pkgs.rsync ]}
      exec ${cfg.cbkpPackage}/bin/cbkp open-copy ${words}
    '';
  places = lib.escapeShellArgs [ cfg.source cfg.destination ];
in
{
  imports = [ ./backups.nix ];

  options.nixbackup.openCopy = {
    enable = lib.mkEnableOption "the scheduled copy of the Git clones that hold something locked with cflk, as they lie open (cbkp open-copy)";
    cbkpPackage = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = "Package providing bin/cbkp (`open-copy`, from 0.1.5 on). Required when enabled.";
    };
    source = lib.mkOption {
      type = lib.types.str;
      example = "/srv/clones";
      description = "Where the clones lie, at `<a>/<b>` or `<a>/<b>/<c>` below it (absolute).";
    };
    destination = lib.mkOption {
      type = lib.types.str;
      example = "/tank/backups/files/desk/srv/clones";
      description = "The local directory that receives them, at the same places (absolute). It must exist: the dataset is the operator's.";
    };
    schedule = lib.mkOption {
      type = lib.types.str;
      default = "daily";
      example = "02:00";
      description = "systemd OnCalendar of the copy (Persistent: a missed run is made up).";
    };
    runMinutes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 5;
      description = "The run time assumed for the arrival proof's limit until a run has been measured.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.cbkpPackage != null;
        message = "nixbackup.openCopy: set cbkpPackage (it provides `cbkp open-copy`)";
      }
      {
        assertion = lib.hasPrefix "/" cfg.source && lib.hasPrefix "/" cfg.destination;
        message = "nixbackup.openCopy: `source` and `destination` are absolute paths";
      }
    ];

    systemd.services.nixbackup-open-copy = {
      description = "Copy the clones with something locked, as they lie open, to ${cfg.destination} (nixbackup.openCopy)";
      unitConfig.RequiresMountsFor = [ cfg.source cfg.destination ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = script "open-copy" "copy ${places}";
        # Root, because every file keeps its owner and its rights. So it gets nothing beyond that: it writes into the copy and nowhere
        # else, and it has no network.
        ProtectSystem = "strict";
        ReadWritePaths = [ cfg.destination ];
        ProtectHome = "read-only";
        PrivateNetwork = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
      };
    };
    systemd.timers.nixbackup-open-copy = {
      description = "When the clones with something locked are copied open";
      wantedBy = [ "timers.target" ];
      timerConfig = { OnCalendar = cfg.schedule; Persistent = true; };
    };

    # What changed in a clone since the run began is the next run's; anything else that is not the same is a failed proof.
    nixbackup.backups.open-copy = {
      unit = "nixbackup-open-copy";
      inherit (cfg) runMinutes;
      proof = script "open-copy-proof" ''check ${places} "$1"'';
    };
  };
}
