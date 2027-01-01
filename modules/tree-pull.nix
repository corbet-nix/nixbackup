# SPDX-License-Identifier: MIT OR Apache-2.0
# tree-pull.nix — copy a whole FOLDER of a remote host home, on a schedule, with its SQLite databases as ordinary, checked files.
#
# For the data of an app that runs on a machine this host can read but that must not be able to reach this host: this host reaches OUT over
# ssh and only READS (the same trust direction as filesPull and btrbkPull). filesPull copies a short list and proves it by sha256; this one
# takes a tree of any size and transfers what changed. One run per job:
#
#   1. the remote is asked for the paths of `must`. A folder whose volume is not mounted looks like an empty folder, and an empty folder
#      would empty the copy: without all of them nothing is touched;
#   2. `rsync` brings the tree into <destination>/files. rsync compares the checksum of every file it transferred, so its exit code is the
#      proof of the transfer;
#   3. each database that Litestream copies as it changes (`databases`) is put together from its replica folder, checked by SQLite
#      (integrity_check, at least one table) and renamed into <destination>/databases/<name>. So the copy opens without Litestream, and every
#      run is a restore proof. The replica keeps changing while it is read (Litestream merges its small files and drops the old ones), so a
#      copy that cannot be put together is fetched again, three times in all;
#   4. a list of what arrived (`.nixbackup-tree-pull`) is written last; the arrival proof (nixbackup.backups) checks the destination against it.
#
# The destination holds the CURRENT copy only; its history is the snapshots of the dataset it lives on (pair it with whatever takes local
# snapshots there). A failed step is a failed unit, never a silent partial copy.
{ config, lib, pkgs, ... }:

let
  cfg = config.nixbackup.treePull;

  database = lib.types.submodule {
    options = {
      replica = lib.mkOption {
        type = lib.types.str;
        example = "litestream/app.db";
        description = "The folder below `root` that holds Litestream's replica of the database. It is left out of the copy of the tree.";
      };
      live = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/data/app/app.db";
        description = ''
          The database itself on the remote (absolute). With it the run fails when the last change (the time of its -wal file, or its own without one) is more than a day
          after the newest file of the replica: Litestream has stopped, and the replica would still restore without an error.
        '';
      };
    };
  };

  job = lib.types.submodule {
    options = {
      remote = lib.mkOption {
        type = lib.types.str;
        example = "root@[2001:db8::1]";
        description = "The ssh destination (user@host). The user must be able to read the tree; the remote needs rsync.";
      };
      sshOptions = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "-i" "/root/.ssh/id_ed25519" "-o" "HostKeyAlias=box" "-o" "UserKnownHostsFile=/etc/nixbackup/box.known_hosts" ];
        description = "Extra ssh arguments: the identity, the pinned host key. BatchMode and StrictHostKeyChecking=yes are always set. No argument may contain a space.";
      };
      rsyncPath = lib.mkOption {
        type = lib.types.str;
        default = "rsync";
        example = "/usr/local/bin/rsync";
        description = "The rsync program on the remote.";
      };
      root = lib.mkOption {
        type = lib.types.str;
        example = "/data/app";
        description = "The remote folder to copy (absolute).";
      };
      must = lib.mkOption {
        type = lib.types.nonEmptyListOf lib.types.str;
        example = [ "config.php" ];
        description = "Paths below `root` that always exist. Without all of them on the remote the run fails and the copy stays as it was.";
      };
      exclude = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "/cache" ];
        description = "rsync exclude patterns: what an app makes again by itself.";
      };
      xattrs = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Copy the files' extended attributes too, for an app that keeps its facts there (OpenCloud: the id, the parent and the owner of every file). A FreeBSD remote's `user` attributes arrive as `user.<name>`, the way Linux names them, and go back the same way with rsync -X. The destination's file system must hold them.";
      };
      databases = lib.mkOption {
        type = lib.types.attrsOf database;
        default = { };
        example = { "app.db" = { replica = "litestream/app.db"; }; };
        description = "SQLite databases, by the file name the copy gets in <destination>/databases.";
      };
      destination = lib.mkOption {
        type = lib.types.str;
        example = "/tank/backups/files/app";
        description = "The local directory that receives files/ and databases/ (it must exist: the dataset is the operator's).";
      };
      schedule = lib.mkOption {
        type = lib.types.str;
        default = "daily";
        description = "systemd OnCalendar of the pull (Persistent: a missed run is made up).";
      };
      runMinutes = lib.mkOption {
        type = lib.types.ints.positive;
        default = 5;
        description = "The run time assumed for the arrival proof's limit until a run has been measured.";
      };
      ssh = lib.mkOption {
        type = lib.types.str;
        default = lib.getExe pkgs.openssh;
        defaultText = lib.literalExpression "lib.getExe pkgs.openssh";
        internal = true;
        description = "The ssh program (the check runs the script without a network).";
      };
    };
  };

  esc = lib.escapeShellArg;
  # rsync splits its -e at spaces and knows no quoting of ours: the assertion below refuses an argument with a space
  sshWords = j: [ j.ssh "-o" "BatchMode=yes" "-o" "StrictHostKeyChecking=yes" ] ++ j.sshOptions;

  script = name: j: pkgs.writeShellScript "nixbackup-tree-pull-${name}" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.rsync pkgs.coreutils pkgs.findutils pkgs.litestream pkgs.sqlite ]}
    say() { echo "nixbackup-tree-pull-${name}: $*" >&2; }
    dest=${esc j.destination}
    [ -d "$dest" ] || { say "the destination $dest does not exist"; exit 1; }
    ssh_() { ${lib.escapeShellArgs (sshWords j)} ${esc j.remote} "$@"; }
    pull() { rsync -rlptgoD${lib.optionalString j.xattrs "X"} --numeric-ids --delete-delay --rsync-path=${esc j.rsyncPath} -e ${esc (lib.concatStringsSep " " (sshWords j))} "$@"; }

    # 1. the source is there
    ssh_ ${esc (lib.concatMapStringsSep " && " (p: "test -e ${esc "${j.root}/${p}"}") j.must)} \
      || { say "${j.remote}:${j.root} lacks one of: ${lib.concatStringsSep " " j.must}; the copy stays as it was"; exit 1; }

    # 2. the tree
    install -d -m 0700 "$dest/files"
    pull ${lib.escapeShellArgs (map (d: "--exclude=/${d.replica}") (lib.attrValues j.databases) ++ map (p: "--exclude=${p}") j.exclude)} \
      ${esc "${j.remote}:${j.root}/"} "$dest/files/"

    # 3. the databases
    rm -rf -- "$dest"/.incoming.* # of a run that was cut off
    work=$(mktemp -d "$dest/.incoming.XXXXXX"); trap 'rm -rf -- "$work"' EXIT
    install -d -m 0700 "$dest/databases"
    database() { # NAME REPLICA LIVE
      local try newest changed
      for try in 1 2 3; do
        rm -f -- "$work/db" "$work/db"-*
        # 24 = a file vanished while it was being read, which merging does all the time: the restore decides whether what came is whole
        pull "${j.remote}:${j.root}/$2/" "$work/$1.replica/" || [ $? = 24 ] || return 1
        if litestream restore -o "$work/db" "file://$work/$1.replica" >&2 \
          && [ "$(sqlite3 "$work/db" 'PRAGMA integrity_check')" = ok ] && [ "$(sqlite3 "$work/db" 'SELECT count(*) FROM sqlite_schema')" -gt 0 ]; then
          if [ -n "$3" ]; then
            newest=$(find "$work/$1.replica" -type f -printf '%T@\n' | sort -n | tail -n 1 | cut -d. -f1)
            # SQLite writes every change into the -wal file first. The database itself gets a new time also when it is only opened and
            # closed: an app that sleeps and is woken without any change looked like a Litestream that has stopped (1 January 2027)
            changed=$(ssh_ "if [ ! -e '$3' ]; then :; elif [ -s '$3-wal' ]; then date -r '$3-wal' +%s; else date -r '$3' +%s; fi")
            [ -n "$changed" ] || { say "$1: $3 is not there"; return 1; }
            [ "$changed" -le $((newest + 86400)) ] || { say "$1: the database changed more than a day after its replica: Litestream has stopped"; return 1; }
          fi
          mv -f -- "$work/db" "$dest/databases/$1" || return 1
          return 0
        fi
        say "$1: try $try gave no whole database"
      done
      return 1
    }
    ${lib.concatStrings (lib.mapAttrsToList (n: d: ''
      database ${esc n} ${esc d.replica} ${esc (if d.live == null then "" else d.live)} || { say "database ${n}: failed, its last good copy stays"; exit 1; }
    '') j.databases)}
    # 4. what arrived
    { (cd "$dest" && find databases -type f ! -name '*-*' -exec sha256sum -- {} +); } > "$work/list"
    (cd "$dest" && find files -type f | wc -l) > "$work/count"
    install -m 0600 "$work/list" "$dest/.nixbackup-tree-pull.sha256"
    install -m 0600 "$work/count" "$dest/.nixbackup-tree-pull"
    say "$(cat "$work/count") file(s) and ${toString (lib.length (lib.attrNames j.databases))} database(s) from ${j.remote}"
  '';
in
{
  options.nixbackup.treePull.jobs = lib.mkOption {
    type = lib.types.attrsOf job;
    default = { };
    description = "Named pulls; each becomes nixbackup-tree-pull-<name>.service and its timer.";
  };

  imports = [ ./backups.nix ];

  config = lib.mkIf (cfg.jobs != { }) {
    # arrival proof: this run wrote its list, the files it counted are there and the databases are the ones it put together
    nixbackup.backups = lib.mapAttrs' (name: j: lib.nameValuePair "tree-pull-${name}" {
      unit = "nixbackup-tree-pull-${name}";
      inherit (j) runMinutes;
      proof = pkgs.writeShellScript "tree-pull-${name}-proof" ''
        set -uo pipefail
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.findutils ]}
        cd ${esc j.destination} || exit 1
        [ -e .nixbackup-tree-pull ] && [ "$(stat -c %Y .nixbackup-tree-pull)" -ge "$1" ] || { echo "tree-pull ${name}: no list of this run in the destination" >&2; exit 1; }
        [ "$(find files -type f | wc -l)" = "$(cat .nixbackup-tree-pull)" ] || { echo "tree-pull ${name}: files are missing or too many" >&2; exit 1; }
        ${lib.optionalString (j.databases != { }) "sha256sum --quiet -c .nixbackup-tree-pull.sha256"}
      '';
    }) cfg.jobs;

    assertions = lib.concatLists (lib.mapAttrsToList (name: j:
      let
        inside = p: !(lib.hasPrefix "/" p) && !(lib.elem ".." (lib.splitString "/" p)) && builtins.match ".*'.*" p == null;
        absolute = p: lib.hasPrefix "/" p && !(lib.elem ".." (lib.splitString "/" p)) && builtins.match ".*'.*" p == null;
      in [
        {
          assertion = lib.all inside (j.must ++ map (d: d.replica) (lib.attrValues j.databases));
          message = "nixbackup.treePull.jobs.${name}: `must` and `replica` are paths below `root`, without `..`";
        }
        {
          assertion = absolute j.root && lib.all (d: d.live == null || absolute d.live) (lib.attrValues j.databases);
          message = "nixbackup.treePull.jobs.${name}: `root` and `live` are absolute paths, without `..`";
        }
        {
          assertion = lib.all (n: builtins.match "[A-Za-z0-9_.]+" n != null) (lib.attrNames j.databases);
          message = "nixbackup.treePull.jobs.${name}: a database's name is a plain file name (letters, digits, `_`, `.`)";
        }
        {
          assertion = lib.all (o: builtins.match ".*[ '\"].*" o == null) j.sshOptions;
          message = "nixbackup.treePull.jobs.${name}: rsync splits the ssh command at spaces, so no sshOptions entry may contain one";
        }
      ]) cfg.jobs);

    systemd.services = lib.mapAttrs' (name: j: lib.nameValuePair "nixbackup-tree-pull-${name}" {
      description = "Pull ${j.root} from ${j.remote} with its databases checked (nixbackup.treePull.${name})";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig.RequiresMountsFor = [ j.destination ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = script name j;
        UMask = "0077";
      };
    }) cfg.jobs;

    systemd.timers = lib.mapAttrs' (name: j: lib.nameValuePair "nixbackup-tree-pull-${name}" {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnCalendar = j.schedule; Persistent = true; };
    }) cfg.jobs;
  };
}
