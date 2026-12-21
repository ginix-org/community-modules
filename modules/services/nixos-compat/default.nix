# Runs NixOS service modules on finix.
#
# The NixOS configuration is evaluated on its own, as a real NixOS system, rather than imported
# here: finix declares some of the same options (`systemd.*`, `users.*`) with other types, and
# NixOS modules read options finix does not have. What that evaluation adds over a NixOS with
# nothing configured is translated into finix options. See README.md for what translates.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixosCompat;

  evalNixos =
    modules:
    import (pkgs.path + "/nixos/lib/eval-config.nix") {
      inherit lib pkgs;
      inherit (pkgs.stdenv.hostPlatform) system;
      modules = [
        {
          # no bootloader, kernel or filesystems to configure
          boot.isContainer = true;
          networking.hostName = lib.mkDefault config.networking.hostName;
          system.stateVersion = lib.mkDefault lib.trivial.release;
        }
      ]
      ++ modules;
    };

  nixos = (evalNixos [ cfg.config ]).config;
  baseline = (evalNixos [ ]).config;

  # entries the configuration added
  added = attrs: base: lib.filterAttrs (name: _: !(base ? ${name})) attrs;

  # ---- systemd.services ----

  get =
    service: key: default:
    service.serviceConfig.${key} or default;

  # A systemd list setting. An empty string resets the list in systemd, so it is dropped.
  getList = service: key: lib.filter (v: v != "") (lib.toList (get service key [ ]));

  # The leading flags of an Exec*= line: `-` ignores failure, `+` and `!` skip privilege
  # dropping, `@` replaces argv[0].
  flagsOf = line: lib.head (builtins.match "([-@:+!]*).*" (lib.head (lib.splitString "\n" line)));
  stripFlags = line: lib.substring (lib.stringLength (flagsOf line)) (lib.stringLength line) line;

  # systemd's specifiers, for the ones that have a fixed meaning outside systemd
  expand =
    name: service: s:
    let
      user = userOf name service;
      specifiers = {
        "%%" = "%";
        "%n" = "${name}.service";
        "%N" = name;
        "%p" = name;
        "%t" = "/run";
        "%S" = "/var/lib";
        "%C" = "/var/cache";
        "%L" = "/var/log";
        "%E" = "/etc";
        "%T" = "/tmp";
        "%V" = "/var/tmp";
        "%h" = if user == null then "/root" else nixos.users.users.${user}.home or "/var/empty";
        "%u" = if user == null then "root" else user;
      };
    in
    builtins.replaceStrings (lib.attrNames specifiers) (lib.attrValues specifiers) s;

  shellLine =
    name: service: line:
    let
      command = expand name service (stripFlags line);
    in
    if lib.hasInfix "-" (flagsOf line) then "${command} || true" else command;

  typeOf =
    service: get service "Type" (if getList service "ExecStart" == [ ] then "oneshot" else "simple");

  userOf = name: service: get service "User" (if get service "DynamicUser" false then name else null);

  groupOf =
    name: service:
    get service "Group" (if get service "DynamicUser" false then userOf name service else null);

  # A systemd time span in seconds, for the simple forms. `null` for none or anything else.
  seconds =
    value:
    let
      m = builtins.match " *([0-9]+) *(s|sec|m|min|h)? *" (toString value);
      n = lib.toInt (lib.elemAt m 0);
      unit = lib.elemAt m 1;
      scale = {
        s = 1;
        sec = 1;
        m = 60;
        min = 60;
        h = 3600;
      };
    in
    if value == null || m == null || n == 0 then
      null
    else
      n * scale.${if unit == null then "s" else unit};

  # The commands a unit runs, as one script: environment files, umask, working directory,
  # ExecStartPre, then ExecStart. A service execs its ExecStart so the supervisor sees it.
  scriptOf =
    name: service: kind:
    let
      line = shellLine name service;
      envFile =
        file:
        let
          path = expand name service (stripFlags file);
          source = "set -a; . ${lib.escapeShellArg path}; set +a";
        in
        if lib.hasInfix "-" (flagsOf file) then
          "if [ -r ${lib.escapeShellArg path} ]; then ${source}; fi"
        else
          source;
      umask = get service "UMask" null;
      nofile = get service "LimitNOFILE" null;
      workDir = get service "WorkingDirectory" null;
      start = getList service "ExecStart";
    in
    pkgs.writeShellScript "${name}-${kind}" (
      lib.concatLines (
        [ "set -e" ]
        ++ map envFile (getList service "EnvironmentFile")
        ++ lib.optional (umask != null) "umask ${toString umask}"
        ++ lib.optional (nofile != null) (
          "ulimit -n ${if toString nofile == "infinity" then "unlimited" else toString nofile} || true"
        )
        ++ lib.optional (workDir != null) (
          let
            dir = lib.removePrefix "~" (stripFlags workDir);
          in
          "cd ${if dir == "" then "\"$HOME\"" else lib.escapeShellArg (expand name service dir)}"
        )
        ++ map line (getList service "ExecStartPre")
        ++ (
          if kind == "oneshot" then
            map line (start ++ getList service "ExecStartPost")
          else
            [ "exec ${expand name service (stripFlags (lib.last start))}" ]
        )
      )
    );

  # `$MAINPID` is systemd's; it is available here only through a pid file
  reloadOf =
    name: service:
    let
      lines = getList service "ExecReload";
      pidFile = get service "PIDFile" null;
      withPid =
        l:
        builtins.replaceStrings [ "$MAINPID" "\${MAINPID}" ] [ "$(cat ${pidFile})" "$(cat ${pidFile})" ] l;
      usesPid = lib.any (l: lib.hasInfix "MAINPID" l) lines;
    in
    if lines == [ ] || (usesPid && pidFile == null) then
      null
    else
      pkgs.writeShellScript "${name}-reload" ''
        set -e
        ${lib.concatMapStringsSep "\n" (l: withPid (shellLine name service l)) lines}
      '';

  readinessOf =
    service:
    {
      notify = [
        "notify"
        "fork"
      ];
      notify-reload = [
        "notify"
        "fork"
      ];
      forking =
        if get service "PIDFile" null != null then
          [
            { waitFor.pidfile.file = get service "PIDFile" null; }
            "fork"
          ]
        else
          "fork";
    }
    .${typeOf service} or "fork";

  directoryKinds = {
    StateDirectory = "/var/lib";
    RuntimeDirectory = "/run";
    CacheDirectory = "/var/cache";
    LogsDirectory = "/var/log";
    ConfigurationDirectory = "/etc";
  };

  # StateDirectory= and friends, as tmpfiles rules
  directoriesOf =
    name: service:
    lib.concatLists (
      lib.mapAttrsToList (
        kind: base:
        map (entry: {
          # `source:destination` makes a symlink in newer systemd; the source is the directory
          path = "${base}/${lib.head (lib.splitString ":" entry)}";
          type.directory = {
            mode = toString (get service "${kind}Mode" "0755");
            user = if kind == "ConfigurationDirectory" then null else userOf name service;
            group = if kind == "ConfigurationDirectory" then null else groupOf name service;
          };
        }) (lib.filter (d: d != "") (lib.concatMap (lib.splitString " ") (getList service kind)))
      ) directoryKinds
    );

  environmentOf =
    service:
    lib.mapAttrs (_: toString) (lib.filterAttrs (_: v: v != null) service.environment)
    // lib.listToAttrs (
      map (
        assignment:
        let
          parts = lib.splitString "=" (lib.removePrefix "\"" (lib.removeSuffix "\"" assignment));
        in
        lib.nameValuePair (lib.head parts) (lib.concatStringsSep "=" (lib.tail parts))
      ) (getList service "Environment")
    );

  # Template units (`foo@.service`) are instantiated by something else in NixOS, and have no
  # instance here.
  candidates = lib.filterAttrs (name: service: service.enable && !(lib.hasInfix "@" name)) (
    added nixos.systemd.services baseline.systemd.services
  );

  targets = lib.filterAttrs (_: target: target.enable) (
    added nixos.systemd.targets baseline.systemd.targets
  );

  # what a unit asks to be pulled in by
  pullers = unit: unit.wantedBy ++ unit.requiredBy ++ unit.upheldBy or [ ];

  # Unit names as the services they stand for. A target stands for what it pulls in and what
  # asks to be pulled in by it, as systemd orders a target after those.
  servicesOf =
    units:
    let
      membersOf =
        name:
        let
          target = targets.${name};
          by =
            attrs: suffix:
            lib.mapAttrsToList (n: _: "${n}${suffix}") (
              lib.filterAttrs (_: unit: lib.elem "${name}.target" (pullers unit)) attrs
            );
        in
        target.requires ++ target.wants ++ by candidates ".service" ++ by targets ".target";
      names = map (x: x.key) (
        builtins.genericClosure {
          startSet = map (key: { inherit key; }) units;
          operator =
            { key }:
            let
              name = lib.removeSuffix ".target" key;
            in
            lib.optionals (lib.hasSuffix ".target" key && targets ? ${name}) (
              map (key: { inherit key; }) (membersOf name)
            );
        }
      );
    in
    map (lib.removeSuffix ".service") (lib.filter (lib.hasSuffix ".service") names);

  # systemd separates pulling a unit in from ordering against it; finix's `requires` is both.
  # `after` gives the order, and the pulling decides only which services are translated.
  pulls = service: servicesOf (service.requires ++ service.wants ++ service.bindsTo);
  orderedAfter = service: servicesOf service.after;

  # Timers, by the service they start. NixOS turns `startAt` into a timer too.
  timers = lib.mapAttrs' (
    name: timer:
    lib.nameValuePair (lib.removeSuffix ".service" (timer.timerConfig.Unit or "${name}.service")) timer
  ) (lib.filterAttrs (_: timer: timer.enable) (added nixos.systemd.timers baseline.systemd.timers));

  # timer-started services become scheduled tasks rather than units
  scheduled = lib.filterAttrs (name: _: timers ? ${name}) candidates;

  # wanted by some target: multi-user.target, or one of this configuration's own
  started =
    lib.attrNames (lib.filterAttrs (_: service: pullers service != [ ]) candidates)
    ++ servicesOf (
      lib.mapAttrsToList (name: _: "${name}.target") (lib.filterAttrs (_: t: pullers t != [ ]) targets)
    );

  # what started units pull in, transitively, if this configuration defines it
  translated = lib.genAttrs (map (x: x.key) (
    builtins.genericClosure {
      startSet = map (key: { inherit key; }) (
        lib.filter (n: candidates ? ${n} && !(scheduled ? ${n})) started
      );
      operator =
        { key }:
        map (key: { inherit key; }) (
          lib.filter (n: candidates ? ${n} && !(scheduled ? ${n})) (pulls candidates.${key})
        );
    }
  )) (name: candidates.${name});

  # not started by anything here: socket- or D-Bus-activated, or started by a timer or path unit
  skipped = lib.attrNames (
    removeAttrs candidates (lib.attrNames translated ++ lib.attrNames scheduled)
  );

  unitOf =
    name: service:
    let
      kind = if typeOf service == "oneshot" then "oneshot" else "service";
      directories = directoriesOf name service;
      deps = lib.unique (lib.remove name (orderedAfter service));
    in
    {
      description = if service.description != "" then service.description else name;
      user = userOf name service;
      group = groupOf name service;
      environment = environmentOf service;

      requires =
        lib.filter (n: translated ? ${n}) deps
        ++ config.providers.services.lib.present (
          lib.filter (n: !(translated ? ${n})) deps
          ++ lib.optional (lib.elem "network-online.target" service.after) "network-online"
          ++ [ "syslogd" ]
        )
        ++ lib.optional (directories != [ ]) "tmpfiles-setup";

      type.${kind} = {
        command = scriptOf name service kind;
        restartIfChanged = service.restartIfChanged;
        reloadTriggers = service.restartTriggers ++ service.reloadTriggers;
        startTimeout = seconds (get service "TimeoutStartSec" (get service "TimeoutSec" null));
      }
      // lib.optionalAttrs (kind == "service") {
        readiness = readinessOf service;
        reload = reloadOf name service;
        stopTimeout = seconds (get service "TimeoutStopSec" (get service "TimeoutSec" null));
      };
    };

  # OnCalendar= values for the intervals providers.scheduler has
  intervals = {
    minutely = "minutely";
    hourly = "hourly";
    daily = "daily";
    weekly = "weekly";
    monthly = "monthly";
    "*:0/5" = "5m";
    "*:0/15" = "15m";
    "*:0/30" = "30m";
  };

  calendarOf = name: lib.toList (timers.${name}.timerConfig.OnCalendar or [ ]);

  intervalOf =
    name:
    let
      calendar = calendarOf name;
    in
    if lib.length calendar == 1 then intervals.${lib.head calendar} or null else null;

  # ---- what is translated, and what is not ----

  handledKeys = [
    "Type"
    "ExecStart"
    "ExecStartPre"
    "ExecStartPost"
    "ExecReload"
    "User"
    "Group"
    "DynamicUser"
    "Environment"
    "EnvironmentFile"
    "WorkingDirectory"
    "UMask"
    "LimitNOFILE"
    "PIDFile"
    "TimeoutSec"
    "TimeoutStartSec"
    "TimeoutStopSec"
    "RemainAfterExit"
    "BusName"
  ]
  ++ lib.concatMap (k: [
    k
    "${k}Mode"
  ]) (lib.attrNames directoryKinds);

  # Sandboxing, resource control and restart policy: dropped without a warning, since the
  # service runs without them and every NixOS module sets some.
  ignoredPrefixes = [
    "Protect"
    "Private"
    "Restrict"
    "SystemCall"
    "NoNewPrivileges"
    "LockPersonality"
    "MemoryDenyWriteExecute"
    "CapabilityBoundingSet"
    "Device"
    "ReadWritePaths"
    "ReadOnlyPaths"
    "InaccessiblePaths"
    "ProcSubset"
    "RemoveIPC"
    "KeyringMode"
    "IPAddress"
    "Slice"
    "CPU"
    "Memory"
    "IO"
    "Tasks"
    "Limit"
    "Restart"
    "StartLimit"
    "Kill"
    "SuccessExitStatus"
    "Standard"
    "SyslogIdentifier"
    "Nice"
    "OOMScoreAdjust"
    "Delegate"
    "NotifyAccess"
    "Watchdog"
    "UtmpIdentifier"
    "RuntimeDirectoryPreserve"
  ];

  unsupportedOf =
    name: service:
    let
      keys = lib.filter (
        k: !(lib.elem k handledKeys) && !(lib.any (p: lib.hasPrefix p k) ignoredPrefixes)
      ) (lib.attrNames service.serviceConfig);
      privileged = lib.filter (l: lib.hasInfix "+" (flagsOf l) || lib.hasInfix "!" (flagsOf l)) (
        getList service "ExecStartPre" ++ getList service "ExecStart" ++ getList service "ExecStartPost"
      );
    in
    lib.optional (keys != [ ]) "ignores ${lib.concatStringsSep ", " keys}"
    ++ lib.optional (
      typeOf service != "oneshot" && getList service "ExecStartPost" != [ ]
    ) "does not run ExecStartPost"
    ++ lib.optional (getList service "ExecStop" != [ ]) "does not run ExecStop"
    ++ lib.optional (privileged != [ ]) "runs `+`/`!` commands as the unit's user, not root"
    ++ lib.optional (
      getList service "ExecReload" != [ ] && reloadOf name service == null
    ) "restarts instead of reloading: ExecReload needs $MAINPID and there is no PIDFile";

  warnings =
    lib.concatLists (
      lib.mapAttrsToList (
        name: service: map (w: "nixosCompat: ${name} ${w}") (unsupportedOf name service)
      ) (translated // scheduled)
    )
    ++ lib.optional (skipped != [ ]) ''
      nixosCompat: not started by anything finix can translate, so left out: ${lib.concatStringsSep ", " skipped}
    ''
    ++ lib.mapAttrsToList (name: _: ''
      nixosCompat: ${name} runs on a timer providers.scheduler has no interval for (OnCalendar `${toString (calendarOf name)}`); left out
    '') (lib.filterAttrs (name: _: intervalOf name == null) scheduled)
    ++ lib.optional (added nixos.systemd.sockets baseline.systemd.sockets != { }) ''
      nixosCompat: socket units are not translated: ${lib.concatStringsSep ", " (lib.attrNames (added nixos.systemd.sockets baseline.systemd.sockets))}
    ''
    ++ map (w: "nixosCompat: ${w}") (lib.subtractLists baseline.warnings nixos.warnings);

  failedAssertions = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);

  # ---- users ----

  # DynamicUser= gets a static system user of the same name
  dynamicUsers = lib.filterAttrs (_: service: get service "DynamicUser" false) translated;

  userOptions =
    user:
    lib.filterAttrs (_: v: v != null && v != "") {
      inherit (user)
        isSystemUser
        isNormalUser
        uid
        group
        extraGroups
        home
        createHome
        description
        ;
    };

  # ---- tmpfiles ----

  dash = v: if v == null || v == "-" || v == "" then null else v;

  ruleOf =
    type: path: mode: user: group: argument:
    let
      kind = lib.substring 0 1 type;
      owner = {
        mode = dash (lib.removePrefix ":" (lib.removePrefix "~" (toString mode)));
        user = dash user;
        group = dash group;
      };
    in
    if
      lib.elem kind [
        "d"
        "D"
        "v"
        "q"
        "Q"
      ]
    then
      {
        inherit path;
        type.directory = owner;
      }
    else if kind == "f" || kind == "F" then
      {
        inherit path;
        type.file = owner // {
          argument = dash argument;
        };
      }
    else if kind == "L" then
      {
        inherit path;
        type.symlink.argument = argument;
      }
    else if kind == "z" || kind == "Z" then
      {
        inherit path;
        type.permissions = owner // {
          recursive = kind == "Z";
        };
      }
    else if kind == "r" || kind == "R" then
      {
        inherit path;
        type.remove.recursive = kind == "R";
      }
    else
      null;

  # `type path mode user group age argument`
  parseRule =
    line:
    let
      fields = lib.filter (f: f != "") (
        lib.splitString " " (builtins.replaceStrings [ "\t" ] [ " " ] line)
      );
      field = i: if lib.length fields > i then lib.elemAt fields i else "-";
    in
    ruleOf (field 0) (field 1) (field 2) (field 3) (field 4) (
      lib.concatStringsSep " " (lib.drop 6 fields)
    );

  settingsRules = lib.concatLists (
    lib.mapAttrsToList (
      _: paths:
      lib.concatLists (
        lib.mapAttrsToList (
          path: types:
          lib.mapAttrsToList (type: rule: ruleOf type path rule.mode rule.user rule.group rule.argument) types
        ) paths
      )
    ) (added nixos.systemd.tmpfiles.settings baseline.systemd.tmpfiles.settings)
  );

  tmpfilesRules =
    lib.filter (r: r != null) (
      map parseRule (lib.subtractLists baseline.systemd.tmpfiles.rules nixos.systemd.tmpfiles.rules)
      ++ settingsRules
    )
    ++ lib.concatLists (lib.mapAttrsToList directoriesOf (translated // scheduled));
in
{
  options.nixosCompat = {
    enable = lib.mkEnableOption "running services from NixOS modules";

    config = lib.mkOption {
      type = lib.types.deferredModule;
      default = { };
      example = lib.literalExpression ''
        {
          services.ntfy-sh = {
            enable = true;
            settings.base-url = "https://ntfy.example.org";
          };
        }
      '';
      description = ''
        NixOS configuration whose services run on this system.

        It is evaluated as a NixOS system of its own, with every NixOS module available. What
        it adds to NixOS's defaults is translated: systemd services, users and groups, `/etc`
        entries, tmpfiles rules, packages and D-Bus packages. Everything else, such as
        firewall ports or kernel modules, is ignored. Sandboxing is dropped.
      '';
    };

    evaluation = lib.mkOption {
      type = lib.types.raw;
      readOnly = true;
      description = ''
        The NixOS evaluation of {option}`nixosCompat.config`, for inspection.
      '';
    };
  };

  config = lib.mkMerge [
    { nixosCompat.evaluation = evalNixos [ cfg.config ]; }

    (lib.mkIf cfg.enable {
      inherit warnings;

      assertions = map (message: {
        assertion = false;
        message = "nixosCompat: ${message}";
      }) (lib.subtractLists (failedAssertions baseline) (failedAssertions nixos));

      providers.services.units = lib.mapAttrs unitOf translated;

      providers.scheduler.tasks = lib.mapAttrs (name: service: {
        interval = intervalOf name;
        command = scriptOf name service "oneshot";
        user = userOf name service;
        persistent = lib.elem (toString (timers.${name}.timerConfig.Persistent or false)) [
          "1"
          "true"
          "yes"
        ];
        randomDelay = timers.${name}.timerConfig.RandomizedDelaySec or null != null;
      }) (lib.filterAttrs (name: _: intervalOf name != null) scheduled);

      providers.services.tmpfiles.rules = tmpfilesRules;

      users.users =
        lib.mapAttrs (_: userOptions) (added nixos.users.users baseline.users.users)
        // lib.mapAttrs' (
          name: service:
          lib.nameValuePair (userOf name service) {
            isSystemUser = true;
            group = groupOf name service;
          }
        ) (lib.filterAttrs (name: s: !(nixos.users.users ? ${userOf name s})) dynamicUsers);

      users.groups =
        lib.mapAttrs (
          _: group:
          lib.filterAttrs (_: v: v != null && v != [ ]) {
            inherit (group) gid members;
          }
        ) (added nixos.users.groups baseline.users.groups)
        // lib.mapAttrs' (name: service: lib.nameValuePair (groupOf name service) { }) (
          lib.filterAttrs (name: s: !(nixos.users.groups ? ${groupOf name s})) dynamicUsers
        );

      environment.etc = lib.mapAttrs (
        _: entry:
        {
          inherit (entry) source target mode;
        }
        // lib.optionalAttrs (entry.mode != "symlink") {
          inherit (entry) user group;
        }
      ) (lib.filterAttrs (_: e: e.enable) (added nixos.environment.etc baseline.environment.etc));

      environment.systemPackages = lib.subtractLists baseline.environment.systemPackages nixos.environment.systemPackages;

      services.dbus.packages = lib.subtractLists baseline.services.dbus.packages nixos.services.dbus.packages;
    })
  ];
}
