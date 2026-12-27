# SPDX-License-Identifier: MIT OR Apache-2.0
# nixbackup.pgDump -- nightly logical dumps of a PostgreSQL cluster made on the
# receiving host from a local replica (`cbkp pgdump home`), the optional
# forced-command SSH receiver for dumps pushed from another cluster
# (`cbkp pgdump receive`), the run's arrival proof (`cbkp pgdump proof`), and
# the per-database arrival stamps read by nixbackup.monitor
# (`cbkp pgdump arrival`).
#
# All dump, receive, proof and arrival logic lives in the caller-supplied `cbkp`
# package; this module wires the systemd units, timer, receiver account,
# optional ZFS dataset guards, and monitor integration from values only.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.nixbackup.pgDump;
  esc = lib.escapeShellArg;
  cbkpBin = if cfg.cbkpPackage == null then "cbkp" else "${cfg.cbkpPackage}/bin/cbkp";

  datasetGuard =
    path: onMismatch:
    lib.optionalString (cfg.dataset != null) ''
      src=$(${pkgs.util-linux}/bin/findmnt -n -o SOURCE -M ${esc path}) || src=
      [ "$src" = ${esc cfg.dataset} ] || {
        echo "REFUSED: ${path} is not the data set ${cfg.dataset} (mounted there: ''${src:-nothing}); nothing is written or bound" >&2
        ${onMismatch}
      }
    '';

  homeDumpScript = pkgs.writeShellScript cfg.unitName ''
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        cfg.kubectlPackage
        cfg.postgresqlPackage
      ]
    }
    export DBS_BACKUP_DIR=${esc cfg.directory}
    export PGPOD=${esc cfg.pod}
    export PGNS=${esc cfg.namespace}
    ${lib.optionalString (cfg.kubeconfig != null) "export KUBECONFIG=${esc cfg.kubeconfig}"}
    ${lib.optionalString cfg.receive.enable ''
      # current/ must belong to the receiver account on every run, whoever created
      # it first (root can write there regardless).
      install -d -o ${esc cfg.receive.user} -g ${esc cfg.receive.group} -m 0700 ${esc "${cfg.directory}/current"}
    ''}
    exec ${cbkpBin} pgdump home
  '';

  # cbkp removes its scratch directory when a run ends by itself, not when it is killed (TimeoutStartSec, a stop, a shutdown: no signal
  # handler). The partial dumps would stay in current/ for good and go into every snapshot, so the unit removes them after each run, as the
  # shell program's EXIT trap did. systemd runs one instance of the unit at a time, so no other run of it owns such a directory.
  sweepScript = pkgs.writeShellScript "${cfg.unitName}-sweep" ''
    exec ${pkgs.coreutils}/bin/rm -rf -- ${esc "${cfg.directory}/current"}/.home.*
  '';

  proofScript = pkgs.writeShellScript "${cfg.unitName}-proof" ''
    export DBS_BACKUP_DIR=${esc cfg.directory}
    exec ${cbkpBin} pgdump proof "$1"
  '';

  receiveScript = pkgs.writeShellScript "${cfg.unitName}-receive" ''
    export DBS_BACKUP_DIR=${esc cfg.receive.directory}
    ${datasetGuard cfg.receive.directory "exit 6"}
    exec ${cbkpBin} pgdump receive
  '';

  databasesJson = pkgs.writeText "${cfg.unitName}-databases.json" (builtins.toJSON cfg.databases);
  arrivalStamps = "/run/${cfg.arrival.runtimeDirectory}";

  arrivalScript = pkgs.writeShellScript "${cfg.unitName}-arrival" ''
    export DUMP_STAMPS=${esc arrivalStamps}
    ${datasetGuard cfg.directory "${pkgs.coreutils}/bin/rm -f ${esc arrivalStamps}/current-dump-of-*; exit 0"}
    export DBS_BACKUP_DIR=${esc cfg.directory}
    export DUMP_LIST=${esc "${databasesJson}"}
    exec ${cbkpBin} pgdump arrival
  '';
in
{
  imports = [ ./backups.nix ];

  options.nixbackup.pgDump = {
    enable = lib.mkEnableOption "nightly logical PostgreSQL dumps, optional forced-command receiver, arrival proof, and monitor arrival stamps (cbkp pgdump)";

    cbkpPackage = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = "Package providing bin/cbkp (pgdump home|receive|proof|arrival). Required when enabled.";
    };

    kubectlPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.kubectl;
      defaultText = lib.literalExpression "pkgs.kubectl";
      description = "kubectl used by cbkp pgdump home to reach the PostgreSQL pod.";
    };

    postgresqlPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.postgresql;
      defaultText = lib.literalExpression "pkgs.postgresql";
      description = "PostgreSQL client package providing pg_restore for dump verification.";
    };

    unitName = lib.mkOption {
      type = lib.types.str;
      default = "nixbackup-pg-dump";
      description = "Name of the systemd service, timer, and nixbackup.backups entry.";
    };

    directory = lib.mkOption {
      type = lib.types.str;
      example = "/tank/backups/pg-dumps";
      description = "Root directory holding current/ and stamp-complete. Must start with / and not be /.";
    };

    dataset = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "tank/backups/pg-dumps";
      description = "Optional ZFS dataset name checked with findmnt before receive (exits 6 on mismatch) and arrival (clears stamps on mismatch). Must not start with /.";
    };

    pod = lib.mkOption {
      type = lib.types.str;
      example = "pg-example-1";
      description = "PGPOD -- PostgreSQL pod name dumped by cbkp pgdump home.";
    };

    namespace = lib.mkOption {
      type = lib.types.str;
      default = "dbs";
      description = "PGNS -- Kubernetes namespace holding the PostgreSQL pod.";
    };

    kubeconfig = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/etc/rancher/k3s/k3s.yaml";
      description = "Optional KUBECONFIG path passed to cbkp pgdump home.";
    };

    schedule = lib.mkOption {
      type = lib.types.str;
      default = "*-*-* 01:20:00";
      description = "OnCalendar= expression for the dump timer (Persistent = true).";
    };

    timeoutStartSec = lib.mkOption {
      type = lib.types.str;
      default = "2h";
      description = "TimeoutStartSec= for the dump service.";
    };

    runMinutes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 15;
      description = "Assumed run time in minutes for nixbackup.backups until measured.";
    };

    after = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Extra after= units for the dump service (merged with zfs-mount.service).";
    };

    receive = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Create the unprivileged receiver account and its restricted forced-command SSH key(s).";
      };

      user = lib.mkOption {
        type = lib.types.str;
        default = "pg-backup";
        description = "System user owning the receiver door.";
      };

      group = lib.mkOption {
        type = lib.types.str;
        default = cfg.receive.user;
        defaultText = lib.literalExpression "config.nixbackup.pgDump.receive.user";
        description = "Group owning the receiver door.";
      };

      directory = lib.mkOption {
        type = lib.types.str;
        default = cfg.directory;
        defaultText = lib.literalExpression "config.nixbackup.pgDump.directory";
        description = "DBS_BACKUP_DIR and home directory of the receiver account (may be a bind mount outside a private parent directory).";
      };

      from = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "192.0.2.20" ];
        description = "Source address patterns for the SSH from= restriction. Required non-empty when receive.enable.";
      };

      authorizedKeys = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "ssh-ed25519 AAAAEXAMPLE sender@example.org" ];
        description = "SSH public keys allowed to run cbkp pgdump receive. Required non-empty when receive.enable.";
      };
    };

    databases = lib.mkOption {
      type = lib.types.attrsOf lib.types.ints.positive;
      default = { };
      example = {
        alpha = 26;
      };
      description = "Expected database name to maximum dump age in hours for cbkp pgdump arrival.";
    };

    arrival = {
      runtimeDirectory = lib.mkOption {
        type = lib.types.str;
        default = "${cfg.unitName}-arrival";
        defaultText = lib.literalExpression ''"''${config.nixbackup.pgDump.unitName}-arrival"'';
        description = "Relative RuntimeDirectory= name under /run for arrival stamp files.";
      };

      monitorTarget = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "example-pg-dumps";
        description = "When non-null and nixbackup.monitor is enabled, register nixbackup.monitor.targets.<monitorTarget>.";
      };

      maxAgeHours = lib.mkOption {
        type = lib.types.ints.positive;
        default = 26;
        description = "maxAgeHours of the registered stampfile monitor target.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.cbkpPackage != null;
        message = "nixbackup.pgDump.enable requires nixbackup.pgDump.cbkpPackage";
      }
      {
        assertion = lib.hasPrefix "/" cfg.directory && cfg.directory != "/";
        message = "nixbackup.pgDump.directory must start with / and must not be /";
      }
      {
        assertion = cfg.pod != "";
        message = "nixbackup.pgDump.pod must be non-empty";
      }
      {
        assertion = cfg.dataset == null || (cfg.dataset != "" && !(lib.hasPrefix "/" cfg.dataset));
        message = "nixbackup.pgDump.dataset must be non-empty and must not start with / when set";
      }
      {
        assertion =
          !cfg.receive.enable
          || (
            cfg.receive.from != [ ]
            && cfg.receive.authorizedKeys != [ ]
            && lib.all (k: k != "") cfg.receive.authorizedKeys
            && lib.hasPrefix "/" cfg.receive.directory
            && cfg.receive.directory != "/"
          );
        message = "nixbackup.pgDump.receive: enable requires non-empty from, non-empty authorizedKeys, and a non-root absolute directory";
      }
      {
        assertion =
          cfg.databases == { }
          || (
            cfg.arrival.runtimeDirectory != ""
            && !(lib.hasInfix "/" cfg.arrival.runtimeDirectory)
            && cfg.arrival.runtimeDirectory != "."
            && cfg.arrival.runtimeDirectory != ".."
          );
        message = "nixbackup.pgDump.arrival.runtimeDirectory must be a plain directory name (no /, not . or ..)";
      }
    ];

    nixbackup.backups.${cfg.unitName} = {
      unit = cfg.unitName;
      runMinutes = cfg.runMinutes;
      proof = proofScript;
    };

    systemd.services.${cfg.unitName} = {
      description = "Nightly logical dump of PostgreSQL databases (${cfg.unitName})";
      after = lib.unique ([ "zfs-mount.service" ] ++ cfg.after);
      # Timer-driven oneshot: a switch must never start it or wait for it.
      restartIfChanged = false;
      stopIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = homeDumpScript;
        ExecStopPost = "-${sweepScript}";
        Nice = 19;
        CPUWeight = "idle";
        IOSchedulingClass = "idle";
        TimeoutStartSec = cfg.timeoutStartSec;
      };
    };

    systemd.timers.${cfg.unitName} = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.schedule;
        Persistent = true;
      };
    };

    users.groups = lib.mkIf cfg.receive.enable {
      ${cfg.receive.group} = { };
    };

    users.users = lib.mkIf cfg.receive.enable {
      ${cfg.receive.user} = {
        isSystemUser = true;
        group = cfg.receive.group;
        home = cfg.receive.directory;
        shell = "${pkgs.bash}/bin/bash"; # sshd runs the forced command through the login shell
        hashedPassword = "*"; # no password login; "*" (not "!") because sshd refuses accounts whose password field is locked
        openssh.authorizedKeys.keys = map (
          k: ''restrict,from="${lib.concatStringsSep "," cfg.receive.from}",command="${receiveScript}" ${k}''
        ) cfg.receive.authorizedKeys;
      };
    };

    systemd.tmpfiles.rules = lib.optionals cfg.receive.enable [
      "d ${cfg.directory} 0700 ${cfg.receive.user} ${cfg.receive.group} -"
      "d ${cfg.directory}/current 0700 ${cfg.receive.user} ${cfg.receive.group} -"
    ];

    systemd.services.nixbackup-monitor = lib.mkIf (config.nixbackup.monitor.enable && cfg.databases != { }) {
      serviceConfig = {
        RuntimeDirectory = [ cfg.arrival.runtimeDirectory ];
        ExecStartPre = [ "-${arrivalScript}" ];
      };
    };

    nixbackup.monitor.targets = lib.mkIf (config.nixbackup.monitor.enable && cfg.arrival.monitorTarget != null) {
      ${cfg.arrival.monitorTarget} = {
        kind = "stampfile";
        maxAgeHours = cfg.arrival.maxAgeHours;
        paths = [
          "${cfg.directory}/stamp-complete"
        ]
        ++ map (n: "${arrivalStamps}/current-dump-of-${n}") (builtins.attrNames cfg.databases);
      };
    };
  };
}
