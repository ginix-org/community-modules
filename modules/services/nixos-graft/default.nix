# Runs NixOS service modules on finix.
#
# The NixOS configuration is evaluated on its own, as a real NixOS system, rather than imported
# here: finix declares some of the same options (`systemd.*`, `users.*`) with other types, and
# NixOS modules read options finix does not have. What that evaluation adds over a NixOS with
# nothing configured is translated into finix options. See README.md for what translates.
{
  config,
  options,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixosGraft;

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

  nixosEval = evalNixos [ cfg.config ];
  nixos = nixosEval.config;
  # Polkit is ginix's to run. When the configuration enables it, so does the baseline, and
  # NixOS's polkit daemon, rules, PAM service and user drop out of what is translated.
  wantsPolkit = nixos.security.polkit.enable;
  baseline = (evalNixos (lib.optional wantsPolkit { security.polkit.enable = true; })).config;
  ginixPolkit = (config.services.polkit or { }).enable or false;

  # services the configuration enables that ginix has a module of its own for
  nativelyAvailable = lib.filter (
    name:
    let
      enabled = c: (builtins.tryEval (c.services.${name}.enable or false == true)).value;
    in
    enabled nixos && !(enabled baseline)
  ) (lib.attrNames (lib.intersectAttrs options.services nixosEval.options.services));

  # ---- networking.firewall ----

  portKinds = [
    "allowedTCPPorts"
    "allowedTCPPortRanges"
    "allowedUDPPorts"
    "allowedUDPPortRanges"
  ];

  addedPorts =
    ports: base: lib.genAttrs portKinds (kind: lib.subtractLists (base.${kind} or [ ]) ports.${kind});

  # finix's firewall has no per-interface ports, so these stay closed
  interfacePorts = lib.filterAttrs (_: ports: lib.any (p: p != [ ]) (lib.attrValues ports)) (
    lib.mapAttrs (
      name: ports: addedPorts ports (baseline.networking.firewall.interfaces.${name} or { })
    ) nixos.networking.firewall.interfaces
  );

  showPorts =
    ports:
    lib.concatStringsSep ", " (
      lib.concatMap (
        kind:
        map (
          p:
          "${if lib.isAttrs p then "${toString p.from}-${toString p.to}" else toString p}/${
            if lib.hasInfix "TCP" kind then "tcp" else "udp"
          }"
        ) ports.${kind}
      ) portKinds
    );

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
  # A user service is translated once per user in nixosGraft.users; each copy carries the
  # user it runs for as `graftUser`.
  graftUserOf = service: service.graftUser or null;

  homeOf = user: config.users.users.${user}.home or "/home/${user}";

  # Where a user service's StateDirectory= and friends live: the XDG defaults, as in systemd's
  # user manager. RuntimeDirectory= has no fixed path without $XDG_RUNTIME_DIR.
  userBasesOf = user: {
    StateDirectory = "${homeOf user}/.local/state";
    CacheDirectory = "${homeOf user}/.cache";
    LogsDirectory = "${homeOf user}/.local/state/log";
    ConfigurationDirectory = "${homeOf user}/.config";
  };

  specifiersOf =
    name: service:
    let
      user = userOf name service;
      graftUser = graftUserOf service;
      common = {
        "%%" = "%";
        "%n" = "${name}.service";
        "%N" = name;
        "%p" = name;
        "%T" = "/tmp";
        "%V" = "/var/tmp";
      };
    in
    common
    // (
      if graftUser != null then
        {
          "%S" = (userBasesOf graftUser).StateDirectory;
          "%C" = (userBasesOf graftUser).CacheDirectory;
          "%L" = (userBasesOf graftUser).LogsDirectory;
          "%E" = (userBasesOf graftUser).ConfigurationDirectory;
          "%h" = homeOf graftUser;
          "%u" = graftUser;
        }
      else
        {
          "%t" = "/run";
          "%S" = "/var/lib";
          "%C" = "/var/cache";
          "%L" = "/var/log";
          "%E" = "/etc";
          "%h" = if user == null then "/root" else nixos.users.users.${user}.home or "/var/empty";
          "%u" = if user == null then "root" else user;
        }
    );

  expand =
    name: service: s:
    let
      specifiers = specifiersOf name service;
    in
    builtins.replaceStrings (lib.attrNames specifiers) (lib.attrValues specifiers) s;

  unknownSpecifiersIn =
    name: service: s:
    lib.subtractLists (lib.attrNames (specifiersOf name service)) (
      lib.concatMap lib.toList (lib.filter lib.isList (builtins.split "(%.)" (toString s)))
    );

  # systemd reads `$$` as a literal `$`; the shell would expand it to its PID
  commandOf =
    name: service: line:
    builtins.replaceStrings [ "$$" ] [ "\\$" ] (expand name service (stripFlags line));

  shellLine =
    name: service: line:
    let
      command = commandOf name service line;
    in
    if lib.hasInfix "-" (flagsOf line) then "${command} || true" else command;

  typeOf =
    service: get service "Type" (if getList service "ExecStart" == [ ] then "oneshot" else "simple");

  # A user service runs as the user whose tree it is in, so it names no user
  userOf =
    name: service:
    if graftUserOf service != null then
      null
    else
      get service "User" (if get service "DynamicUser" false then name else null);

  groupOf =
    name: service:
    get service "Group" (if get service "DynamicUser" false then userOf name service else null);

  # A systemd time span such as `90`, `5min` or `1min 30s`, in whole seconds, rounded up.
  # `null` for none, zero, `infinity` or anything unparseable.
  seconds =
    value:
    let
      microseconds = {
        "" = 1000000;
        us = 1;
        usec = 1;
        ms = 1000;
        msec = 1000;
        s = 1000000;
        sec = 1000000;
        second = 1000000;
        seconds = 1000000;
        m = 60000000;
        min = 60000000;
        minute = 60000000;
        minutes = 60000000;
        h = 3600000000;
        hr = 3600000000;
        hour = 3600000000;
        hours = 3600000000;
        d = 86400000000;
        day = 86400000000;
        days = 86400000000;
        w = 604800000000;
        week = 604800000000;
        weeks = 604800000000;
      };
      parts = builtins.split "([0-9]+) *([a-z]*)" (toString value);
      terms = lib.filter lib.isList parts;
      gapsAreBlank = lib.all (gap: builtins.match " *" gap != null) (lib.filter lib.isString parts);
      known = lib.all (term: microseconds ? ${lib.elemAt term 1}) terms;
      total = lib.foldl' (
        sum: term: sum + lib.toIntBase10 (lib.elemAt term 0) * microseconds.${lib.elemAt term 1}
      ) 0 terms;
    in
    if value == null || terms == [ ] || !gapsAreBlank || !known || total == 0 then
      null
    else
      (total + 999999) / 1000000;

  # A byte count with systemd's base-1024 suffixes, e.g. `64M`. `null` if unparseable.
  bytes =
    value:
    let
      m = builtins.match " *([0-9]+) *([KMGTPE]?) *" value;
      scale = {
        "" = 1;
        K = 1024;
        M = 1048576;
        G = 1073741824;
        T = 1099511627776;
        P = 1125899906842624;
        E = 1152921504606846976;
      };
    in
    if m == null then null else lib.toIntBase10 (lib.elemAt m 0) * scale.${lib.elemAt m 1};

  # Limit*= as `ulimit` flags. bash scales these values, outside POSIX mode, by `scale` bytes.
  ulimitKinds =
    let
      count = v: if builtins.match " *[0-9]+ *" v == null then null else lib.toIntBase10 v;
      kib = v: lib.mapNullable (b: (b + 1023) / 1024) (bytes v);
      kinds = flag: parse: { inherit flag parse; };
    in
    {
      LimitNOFILE = kinds "n" count;
      LimitNPROC = kinds "u" count;
      LimitLOCKS = kinds "x" count;
      LimitSIGPENDING = kinds "i" count;
      LimitRTPRIO = kinds "r" count;
      LimitCPU = kinds "t" seconds;
      LimitMSGQUEUE = kinds "q" bytes;
      LimitAS = kinds "v" kib;
      LimitCORE = kinds "c" kib;
      LimitDATA = kinds "d" kib;
      LimitFSIZE = kinds "f" kib;
      LimitMEMLOCK = kinds "l" kib;
      LimitRSS = kinds "m" kib;
      LimitSTACK = kinds "s" kib;
    };

  # A Limit*= value as `{ soft; hard; }` for ulimit. `null` if unparseable.
  ulimitValueOf =
    key: value:
    let
      limit = v: if v == "infinity" then "unlimited" else ulimitKinds.${key}.parse v;
      parts = map limit (lib.splitString ":" (toString value));
    in
    if lib.elem null parts || lib.length parts > 2 then
      null
    else
      {
        soft = toString (lib.head parts);
        hard = toString (lib.last parts);
      };

  # The service sets its own limits, so it can lower them but not raise them above what it
  # inherits. Soft first, so a lowered hard limit is never below the soft one; soft again,
  # in case it only fit under the new hard limit.
  ulimitLinesOf =
    service:
    lib.concatLists (
      lib.mapAttrsToList (
        key: value:
        let
          v = ulimitValueOf key value;
          flag = ulimitKinds.${key}.flag;
        in
        lib.optionals (v != null) [
          "ulimit -S -${flag} ${v.soft} || true"
          "ulimit -H -${flag} ${v.hard} || true"
          "ulimit -S -${flag} ${v.soft} || true"
        ]
      ) (lib.intersectAttrs ulimitKinds service.serviceConfig)
    );

  # The commands a unit runs, as one script: environment files, umask, working directory,
  # ExecStartPre, then ExecStart. A service execs its ExecStart so the supervisor sees it.
  # A scheduler `task` has no environment of its own, so its script exports the unit's.
  scriptOf =
    name: service: kind:
    let
      exports = lib.optionals (kind == "task") (
        lib.mapAttrsToList (k: v: "export ${lib.toShellVar k v}") (
          environmentOf service // { PATH = lib.makeBinPath (pathOf service); }
        )
      );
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
      workDir = get service "WorkingDirectory" null;
      start = getList service "ExecStart";
    in
    pkgs.writeShellScript "${name}-${kind}" (
      lib.concatLines (
        [ "set -e" ]
        ++ exports
        ++ map envFile (getList service "EnvironmentFile")
        ++ lib.optional (umask != null) "umask ${toString umask}"
        # A user's directories are not tmpfiles' to create: they live in the user's home
        ++ lib.optionals (graftUserOf service != null) (
          lib.concatLists (
            lib.mapAttrsToList (
              kind: base: map (path: "mkdir -p ${lib.escapeShellArg path}") (directoryPathsOf service kind base)
            ) (directoryBasesOf service)
          )
        )
        ++ ulimitLinesOf service
        ++ lib.optional (workDir != null) (
          let
            dir = lib.removePrefix "~" (stripFlags workDir);
          in
          "cd ${if dir == "" then "\"$HOME\"" else lib.escapeShellArg (expand name service dir)}"
        )
        ++ map line (getList service "ExecStartPre")
        ++ (
          if kind == "service" then
            [ "exec ${commandOf name service (lib.last start)}" ]
          else
            map line (start ++ getList service "ExecStartPost")
        )
      )
    );

  dinitBackend = (config.providers.services.backend or null) == "dinit";

  # `$MAINPID` is systemd's. Here it comes from a pid file, or from dinit, which reports a
  # system unit's process ID in `dinitctl status`. `null` if neither has it.
  mainPidOf =
    name: service:
    let
      pidFile = get service "PIDFile" null;
    in
    if pidFile != null then
      "$(cat ${pidFile})"
    else if dinitBackend && graftUserOf service == null then
      "$(${lib.getExe' config.dinit.package "dinitctl"} status ${name} | ${lib.getExe pkgs.gnused} -n 's/^ *Process ID: //p')"
    else
      null;

  # ExecReload or ExecStop as one script. `null` if there are none, or if they need
  # `$MAINPID` and nothing has it.
  pidScriptOf =
    name: service: key:
    let
      lines = getList service key;
      mainPid = mainPidOf name service;
      withPid =
        l:
        if mainPid == null then
          l
        else
          builtins.replaceStrings [ "$MAINPID" "\${MAINPID}" ] [ mainPid mainPid ] l;
      usesPid = lib.any (l: lib.hasInfix "MAINPID" l) lines;
    in
    if lines == [ ] || (usesPid && mainPid == null) then
      null
    else
      pkgs.writeShellScript "${name}-${lib.toLower (lib.removePrefix "Exec" key)}" ''
        set -e
        ${lib.concatMapStringsSep "\n" (l: withPid (shellLine name service l)) lines}
      '';

  reloadOf = name: service: pidScriptOf name service "ExecReload";

  # ---- restart and stop, where providers.services has them ----

  # A providers.services feature newer ginix has. Missing is the same as unsupported, so this
  # evaluates against a ginix without them too.
  supports = feature: config.providers.services.supportedFeatures.${feature} or false;

  # Restart= in the contract's terms. on-abnormal, on-abort and on-watchdog are failures of
  # kinds the contract does not tell apart. `null` for on-success, which it cannot express.
  restartValues = {
    no = "never";
    always = "always";
    on-failure = "on-failure";
    on-abnormal = "on-failure";
    on-abort = "on-failure";
    on-watchdog = "on-failure";
  };

  restartOf = service: restartValues.${get service "Restart" "no"} or null;

  stopSignals = [
    "HUP"
    "INT"
    "QUIT"
    "TERM"
    "KILL"
    "USR1"
    "USR2"
  ];

  # KillSignal= by name, without `SIG`. `null` for TERM, the default, and for what the contract
  # has no name for.
  stopSignalOf =
    service:
    let
      signal = lib.removePrefix "SIG" (toString (get service "KillSignal" "SIGTERM"));
    in
    if signal != "TERM" && lib.elem signal stopSignals then signal else null;

  stopCommandOf = name: service: pidScriptOf name service "ExecStop";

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
      # ready once its BusName is taken on the system bus
      dbus =
        let
          busName = get service "BusName" null;
        in
        if busName == null then
          "fork"
        else
          [
            {
              waitFor.check.command = pkgs.writeShellScript "${busName}-on-bus" ''
                until ${pkgs.dbus}/bin/dbus-send --system --print-reply=literal \
                  --dest=org.freedesktop.DBus /org/freedesktop/DBus \
                  org.freedesktop.DBus.NameHasOwner string:${lib.escapeShellArg busName} 2>/dev/null \
                  | ${pkgs.gnugrep}/bin/grep -q true; do
                  ${pkgs.coreutils}/bin/sleep 0.1
                done
              '';
            }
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

  directoryBasesOf =
    service: if graftUserOf service != null then userBasesOf (graftUserOf service) else directoryKinds;

  # A unit's directories of one kind. `source:destination` makes a symlink in newer systemd;
  # the source is the directory.
  directoryPathsOf =
    service: kind: base:
    map (entry: "${base}/${lib.head (lib.splitString ":" entry)}") (
      lib.filter (d: d != "") (lib.concatMap (lib.splitString " ") (getList service kind))
    );

  # `$STATE_DIRECTORY` and friends, which systemd sets and NixOS modules read
  directoryVariablesOf =
    service:
    lib.concatMapAttrs (
      kind: base:
      let
        paths = directoryPathsOf service kind base;
        variable = {
          StateDirectory = "STATE_DIRECTORY";
          RuntimeDirectory = "RUNTIME_DIRECTORY";
          CacheDirectory = "CACHE_DIRECTORY";
          LogsDirectory = "LOGS_DIRECTORY";
          ConfigurationDirectory = "CONFIGURATION_DIRECTORY";
        };
      in
      lib.optionalAttrs (paths != [ ]) { ${variable.${kind}} = lib.concatStringsSep ":" paths; }
    ) (directoryBasesOf service);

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

  # NixOS renders `path` into `environment.PATH`; the unit takes `path` itself instead
  environmentOf =
    service:
    directoryVariablesOf service
    // lib.mapAttrs (_: toString) (
      lib.filterAttrs (_: v: v != null) (removeAttrs service.environment [ "PATH" ])
    )
    // lib.listToAttrs (
      map (
        assignment:
        let
          parts = lib.splitString "=" (lib.removePrefix "\"" (lib.removeSuffix "\"" assignment));
        in
        lib.nameValuePair (lib.head parts) (lib.concatStringsSep "=" (lib.tail parts))
      ) (getList service "Environment")
    );

  # NixOS's default path ends in systemd, whose tools have nothing to talk to here
  pathOf = service: lib.remove nixos.systemd.package service.path;

  # A unit with neither ExecStart= nor Type= only adds to the unit file a package ships in
  # systemd.packages. That file is not read, so nothing here says what the unit runs.
  fromUnitFile = service: getList service "ExecStart" == [ ] && get service "Type" null == null;

  # Template units (`foo@.service`) are instantiated by something else in NixOS, and have no
  # instance here.
  defined = lib.filterAttrs (name: service: service.enable && !(lib.hasInfix "@" name)) (
    added nixos.systemd.services baseline.systemd.services
  );

  candidates = lib.filterAttrs (_: service: !(fromUnitFile service)) defined;
  unitFileOnly = lib.attrNames (lib.filterAttrs (_: fromUnitFile) defined);

  # ---- PAM ----

  # PAM services are ginix's to define; NixOS's files are not carried over
  pamWanted = lib.attrNames (
    lib.filterAttrs (
      name: service:
      service.enable or true && (baseline.security.pam.services.${name}.text or null) != service.text
    ) nixos.security.pam.services
  );

  targets = lib.filterAttrs (_: target: target.enable) (
    added nixos.systemd.targets baseline.systemd.targets
  );

  # what a unit asks to be pulled in by
  pullers = unit: unit.wantedBy ++ unit.requiredBy ++ unit.upheldBy or [ ];

  # targets systemd reaches on sleep, shutdown or rescue, never on a normal boot
  nonBootTargets = [
    "sleep.target"
    "suspend.target"
    "hibernate.target"
    "hybrid-sleep.target"
    "suspend-then-hibernate.target"
    "shutdown.target"
    "halt.target"
    "poweroff.target"
    "reboot.target"
    "kexec.target"
    "final.target"
    "umount.target"
    "rescue.target"
    "emergency.target"
  ];

  bootPullers = unit: lib.subtractLists nonBootTargets (pullers unit);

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

  # wanted by a target reached at boot: multi-user.target, or one of this configuration's own
  started =
    lib.attrNames (lib.filterAttrs (_: service: bootPullers service != [ ]) candidates)
    ++ servicesOf (
      lib.mapAttrsToList (name: _: "${name}.target") (
        lib.filterAttrs (_: t: bootPullers t != [ ]) targets
      )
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

  # not started by anything here: socket-, D-Bus- or path-activated, or wanted only by a target
  # that is not reached at boot
  skipped = lib.attrNames (
    removeAttrs candidates (lib.attrNames translated ++ lib.attrNames scheduled)
  );

  # what a unit runs, and how it starts, stops and reloads
  lifecycleOf =
    name: service:
    let
      kind = if typeOf service == "oneshot" then "oneshot" else "service";
    in
    {
      ${kind} = {
        command = scriptOf name service kind;
        restartIfChanged = service.restartIfChanged or true;
        reloadTriggers = service.restartTriggers or [ ] ++ service.reloadTriggers or [ ];
        startTimeout = seconds (get service "TimeoutStartSec" (get service "TimeoutSec" null));
      }
      // lib.optionalAttrs (kind == "service") (
        {
          readiness = readinessOf service;
          reload = reloadOf name service;
          stopTimeout = seconds (get service "TimeoutStopSec" (get service "TimeoutSec" null));
        }
        // lib.optionalAttrs (supports "restart") { restart = restartOf service; }
        // lib.optionalAttrs (supports "stopCommand") { stopCommand = stopCommandOf name service; }
        // lib.optionalAttrs (supports "stopSignal") { stopSignal = stopSignalOf service; }
      );
    };

  descriptionOf = name: service: if service.description != "" then service.description else name;

  unitOf =
    name: service:
    let
      directories = directoriesOf name service;
      deps = lib.unique (lib.remove name (orderedAfter service));
    in
    {
      description = descriptionOf name service;
      user = userOf name service;
      group = groupOf name service;
      environment = environmentOf service;
      path = pathOf service;

      requires =
        lib.filter (n: translated ? ${n}) deps
        ++ config.providers.services.lib.present (
          lib.filter (n: !(translated ? ${n})) deps
          ++ lib.optional (lib.elem "network-online.target" service.after) "network-online"
          ++ [ "syslogd" ]
        )
        ++ lib.optional (directories != [ ]) "tmpfiles-setup";

      type = lifecycleOf name service;
    };

  # ---- systemd.user.services ----

  userDefined = lib.filterAttrs (name: service: service.enable && !(lib.hasInfix "@" name)) (
    added nixos.systemd.user.services baseline.systemd.user.services
  );

  userCandidates = lib.filterAttrs (_: service: !(fromUnitFile service)) userDefined;

  # A user's tree starts with their session. These are the targets a session reaches in
  # systemd's user manager; graphical-session.target only in a graphical one.
  sessionTargets = [
    "default.target"
    "graphical-session.target"
  ];

  # the user services among unit names; user targets are not followed
  userServicesIn =
    units:
    lib.filter (n: userCandidates ? ${n}) (
      map (lib.removeSuffix ".service") (lib.filter (lib.hasSuffix ".service") units)
    );

  # started with the session, and what those pull in
  userTranslated = lib.genAttrs (map (x: x.key) (
    builtins.genericClosure {
      startSet = map (key: { inherit key; }) (
        lib.attrNames (
          lib.filterAttrs (
            _: service: lib.any (t: lib.elem t sessionTargets) (pullers service)
          ) userCandidates
        )
      );
      operator =
        { key }:
        let
          service = userCandidates.${key};
        in
        map (key: { inherit key; }) (userServicesIn (service.requires ++ service.wants ++ service.bindsTo));
    }
  )) (name: userCandidates.${name});

  userSkipped = lib.attrNames (removeAttrs userCandidates (lib.attrNames userTranslated));

  # A user's copy of a user service. Its tree holds only the user's units, so it requires only
  # those; ordering against system units is left to the session starting after boot.
  userUnitOf =
    user: name: service':
    let
      service = service' // {
        graftUser = user;
      };
    in
    {
      description = descriptionOf name service;
      environment = environmentOf service;
      path = pathOf service;
      requires = lib.filter (n: userTranslated ? ${n}) (
        lib.unique (lib.remove name (userServicesIn service.after))
      );
      type = lifecycleOf name service;
    };

  # Warnings name a user service once, as translated for the first user. Only specifiers and
  # directories differ between users, and neither changes what is unsupported.
  userWarningsOf =
    name: service:
    lib.optionals (cfg.users != [ ]) (
      unsupportedOf name (
        service
        // {
          graftUser = lib.head cfg.users;
        }
      )
    );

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

  # Without effect here: output goes to the unit's log, readiness is translated, and there
  # is no API filesystem setup to skip.
  quietPrefixes = [
    "Standard"
    "Syslog"
    "LogLevelMax"
    "UtmpIdentifier"
    "NotifyAccess"
    "MountAPIVFS"
    "RuntimeDirectoryPreserve"
  ];

  # systemd's sandboxing; providers.services has none of it
  sandboxingPrefixes = [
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
    "ExecPaths"
    "NoExecPaths"
    "ProcSubset"
    "RemoveIPC"
    "KeyringMode"
    "SecureBits"
    "IPAddress"
  ];

  hasPrefixIn = prefixes: key: lib.any (p: lib.hasPrefix p key) prefixes;

  # settings that are translated, but not with this value
  untranslatedValuesOf =
    service:
    let
      setting = key: "${key}=${toString service.serviceConfig.${key}}";
      unparsed = key: service.serviceConfig ? ${key} && seconds (get service key null) == null;
      limits = lib.filter (
        key:
        lib.hasPrefix "Limit" key
        && (!(ulimitKinds ? ${key}) || ulimitValueOf key service.serviceConfig.${key} == null)
      ) (lib.attrNames service.serviceConfig);
    in
    map (key: "ignores ${setting key}, which ulimit cannot express") limits
    ++ lib.optional (
      typeOf service != "oneshot"
      && supports "restart"
      && service.serviceConfig ? Restart
      && restartOf service == null
    ) "ignores ${setting "Restart"}, which providers.services cannot express"
    ++ lib.optional (
      typeOf service != "oneshot"
      && supports "stopSignal"
      && service.serviceConfig ? KillSignal
      && stopSignalOf service == null
      && lib.removePrefix "SIG" (toString service.serviceConfig.KillSignal) != "TERM"
    ) "is stopped with TERM, not ${setting "KillSignal"}"
    ++ map (key: "uses the default timeout, not ${setting key}") (
      lib.filter unparsed [
        "TimeoutSec"
        "TimeoutStartSec"
      ]
      ++ lib.optional (typeOf service != "oneshot" && unparsed "TimeoutStopSec") "TimeoutStopSec"
    );

  unsupportedOf =
    name: service:
    let
      # translated only for services, and only where providers.services has them
      featureKeys = lib.optionals (typeOf service != "oneshot") (
        lib.optional (supports "restart") "Restart"
        ++ lib.optional (supports "stopSignal") "KillSignal"
        ++ lib.optional (supports "stopCommand") "ExecStop"
      );
      handled =
        key:
        lib.elem key handledKeys
        || lib.elem key featureKeys
        || hasPrefixIn quietPrefixes key
        || hasPrefixIn sandboxingPrefixes key
        || lib.hasPrefix "Limit" key;
      keys = lib.filter (k: !(handled k)) (lib.attrNames service.serviceConfig);
      sandboxing = lib.filter (hasPrefixIn sandboxingPrefixes) (lib.attrNames service.serviceConfig);
      privileged = lib.filter (l: lib.hasInfix "+" (flagsOf l) || lib.hasInfix "!" (flagsOf l)) (
        getList service "ExecStartPre" ++ getList service "ExecStart" ++ getList service "ExecStartPost"
      );
      unknownSpecifiers = lib.unique (
        lib.concatMap (unknownSpecifiersIn name service) (
          lib.concatMap (getList service) [
            "ExecStartPre"
            "ExecStart"
            "ExecStartPost"
            "ExecReload"
            "EnvironmentFile"
            "WorkingDirectory"
          ]
        )
      );
    in
    lib.optional (
      sandboxing != [ ]
    ) "runs without systemd's sandboxing: ${lib.concatStringsSep ", " sandboxing}"
    ++ untranslatedValuesOf service
    ++ lib.optional (keys != [ ]) "ignores ${lib.concatStringsSep ", " keys}"
    ++ lib.optional (
      unknownSpecifiers != [ ]
    ) "leaves systemd specifiers unexpanded: ${lib.concatStringsSep ", " unknownSpecifiers}"
    ++ lib.optional (
      typeOf service != "oneshot" && getList service "ExecStartPost" != [ ]
    ) "does not run ExecStartPost"
    ++ lib.optional (
      getList service "ExecStop" != [ ]
      && !(typeOf service != "oneshot" && supports "stopCommand" && stopCommandOf name service != null)
    ) "does not run ExecStop"
    ++ lib.optional (
      dinitBackend
      && !(supports "restart")
      && typeOf service != "oneshot"
      && get service "Restart" "no" == "no"
    ) "is restarted by dinit whenever it exits; systemd would leave it stopped (Restart=no)"
    ++ lib.optional (
      graftUserOf service != null && getList service "RuntimeDirectory" != [ ]
    ) "gets no RuntimeDirectory as a user service, which has no fixed path without $XDG_RUNTIME_DIR"
    ++ lib.optional (privileged != [ ]) "runs `+`/`!` commands as the unit's user, not root"
    ++ lib.optional (
      getList service "ExecReload" != [ ] && reloadOf name service == null
    ) "restarts instead of reloading: ExecReload needs $MAINPID and there is no PIDFile";

  warnings =
    lib.concatLists (
      lib.mapAttrsToList (
        name: service: map (w: "nixosGraft: ${name} ${w}") (unsupportedOf name service)
      ) (translated // scheduled)
    )
    ++ lib.optional (skipped != [ ]) ''
      nixosGraft: not started at boot by anything finix can translate (socket-, D-Bus- or path-activated, or wanted only by sleep, shutdown or rescue targets), so left out: ${lib.concatStringsSep ", " skipped}
    ''
    ++ lib.optional (untranslatedRules != [ ]) ''
      nixosGraft: tmpfiles rules of a type finix has no equivalent for are left out: ${lib.concatStringsSep "; " untranslatedRules}
    ''
    ++ lib.mapAttrsToList (name: _: ''
      nixosGraft: ${name} runs on a timer providers.scheduler has no interval for (OnCalendar `${toString (calendarOf name)}`); left out
    '') (lib.filterAttrs (name: _: intervalOf name == null) scheduled)
    ++ lib.optional (added nixos.systemd.sockets baseline.systemd.sockets != { }) ''
      nixosGraft: socket units are not translated: ${lib.concatStringsSep ", " (lib.attrNames (added nixos.systemd.sockets baseline.systemd.sockets))}
    ''
    ++ lib.mapAttrsToList (
      name: ports:
      "nixosGraft: ports for interface ${name} stay closed (${showPorts ports}): ginix's firewall opens ports on every interface or none"
    ) interfacePorts
    ++ map (
      name:
      "nixosGraft: services.${name} is enabled here, but ginix has a services.${name} module of its own. Enabled in both places, their units conflict; enable it in one place only."
    ) nativelyAvailable
    ++ lib.optional (unitFileOnly != [ ]) ''
      nixosGraft: defined by a unit file a package ships, which is not read, so left out: ${lib.concatStringsSep ", " unitFileOnly}. Write their providers.services.units yourself.
    ''
    ++ lib.concatLists (
      lib.mapAttrsToList (
        name: service: map (w: "nixosGraft: user service ${name} ${w}") (userWarningsOf name service)
      ) userTranslated
    )
    ++ lib.optional (cfg.users == [ ] && userTranslated != { }) ''
      nixosGraft: user services are translated for the users in nixosGraft.users, which is empty, so left out: ${lib.concatStringsSep ", " (lib.attrNames userTranslated)}
    ''
    ++ lib.optional (userSkipped != [ ]) ''
      nixosGraft: user services not started with the session (wanted by neither default.target nor graphical-session.target, nor pulled in by one that is), so left out: ${lib.concatStringsSep ", " userSkipped}
    ''
    ++ lib.optional (userUnitFileOnly != [ ]) ''
      nixosGraft: user services defined by a unit file a package ships, which is not read, so left out: ${lib.concatStringsSep ", " userUnitFileOnly}
    ''
    ++ lib.optional (userOtherUnits != [ ]) ''
      nixosGraft: user timer and socket units are not translated: ${lib.concatStringsSep ", " userOtherUnits}
    ''
    ++ lib.optional (pamWanted != [ ]) ''
      nixosGraft: PAM is managed by ginix, so these NixOS PAM services are left out: ${lib.concatStringsSep ", " pamWanted}. Define what you need in security.pam.services.
    ''
    ++ lib.optional (wantsPolkit && !ginixPolkit) ''
      nixosGraft: the NixOS configuration enables polkit, which runs from ginix's own module. Enable services.polkit.
    ''
    ++ lib.optional (nixos.security.polkit.extraConfig != baseline.security.polkit.extraConfig) ''
      nixosGraft: polkit rules from security.polkit.extraConfig are left out. Add them to services.polkit.extraConfig.
    ''
    ++ map (w: "nixosGraft: ${w}") (lib.subtractLists baseline.warnings nixos.warnings);

  userUnitFileOnly = lib.attrNames (lib.filterAttrs (_: fromUnitFile) userDefined);

  userOtherUnits =
    map (n: "${n}.timer") (lib.attrNames (added nixos.systemd.user.timers baseline.systemd.user.timers))
    ++ map (n: "${n}.socket") (
      lib.attrNames (added nixos.systemd.user.sockets baseline.systemd.user.sockets)
    );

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

  # each configured rule with the line it came from, which names it in warnings
  configuredRules =
    map
      (line: {
        inherit line;
        rule = parseRule line;
      })
      (
        lib.filter (line: builtins.match "[[:space:]]*(#.*)?" line == null) (
          lib.subtractLists baseline.systemd.tmpfiles.rules nixos.systemd.tmpfiles.rules
        )
      )
    ++ lib.concatLists (
      lib.mapAttrsToList (
        _: paths:
        lib.concatLists (
          lib.mapAttrsToList (
            path: types:
            lib.mapAttrsToList (type: rule: {
              line = "${type} ${path}";
              rule = ruleOf type path rule.mode rule.user rule.group rule.argument;
            }) types
          ) paths
        )
      ) (added nixos.systemd.tmpfiles.settings baseline.systemd.tmpfiles.settings)
    );

  untranslatedRules = map (r: r.line) (lib.filter (r: r.rule == null) configuredRules);

  tmpfilesRules =
    map (r: r.rule) (lib.filter (r: r.rule != null) configuredRules)
    ++ lib.concatLists (lib.mapAttrsToList directoriesOf (translated // scheduled));
in
{
  options.nixosGraft = {
    enable = lib.mkEnableOption "running services from NixOS modules";

    users = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      example = [ "alice" ];
      description = ''
        Users the configuration's `systemd.user.services` run for. In NixOS they run for every
        user; here each of these users gets a copy in
        {option}`providers.services.users.<name>.units`, started with their session.

        Empty leaves user services out, with a warning.
      '';
    };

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
        it adds to NixOS's defaults is translated: systemd services (user services for
        {option}`nixosGraft.users`), users and groups, `/etc`
        entries, tmpfiles rules, packages, D-Bus packages, wrappers and firewall ports. PAM and
        polkit are left to ginix. Everything else, such as kernel modules, is ignored.
        Sandboxing is dropped.
      '';
    };

    evaluation = lib.mkOption {
      type = lib.types.raw;
      readOnly = true;
      description = ''
        The NixOS evaluation of {option}`nixosGraft.config`, for inspection.
      '';
    };
  };

  config = lib.mkMerge [
    { nixosGraft.evaluation = nixosEval; }

    (lib.mkIf cfg.enable {
      inherit warnings;

      assertions = map (message: {
        assertion = false;
        message = "nixosGraft: ${message}";
      }) (lib.subtractLists (failedAssertions baseline) (failedAssertions nixos));

      providers.services.units = lib.mapAttrs unitOf translated;

      providers.services.users = lib.mkIf (userTranslated != { }) (
        lib.genAttrs cfg.users (user: {
          units = lib.mapAttrs (userUnitOf user) userTranslated;
        })
      );

      providers.scheduler.tasks = lib.mapAttrs (name: service: {
        interval = intervalOf name;
        command = scriptOf name service "task";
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

      environment.etc =
        lib.mapAttrs
          (
            _: entry:
            {
              inherit (entry) source target mode;
            }
            // lib.optionalAttrs (entry.mode != "symlink") {
              inherit (entry) user group;
            }
          )
          (
            lib.filterAttrs (name: e: e.enable && !(lib.hasPrefix "pam.d/" name)) (
              added nixos.environment.etc baseline.environment.etc
            )
          );

      environment.systemPackages = lib.subtractLists baseline.environment.systemPackages nixos.environment.systemPackages;

      # NixOS adds its whole system profile, systemd's D-Bus services included
      services.dbus.packages = lib.remove nixos.system.path (
        lib.subtractLists baseline.services.dbus.packages nixos.services.dbus.packages
      );

      security.wrappers = lib.mapAttrs (_: wrapper: {
        inherit (wrapper)
          enable
          source
          program
          owner
          group
          permissions
          capabilities
          setuid
          setgid
          ;
      }) (added nixos.security.wrappers baseline.security.wrappers);

      providers.firewall = addedPorts nixos.networking.firewall baseline.networking.firewall;
    })
  ];
}
