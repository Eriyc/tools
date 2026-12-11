# The outputs of a Go project's flake: its package for NixOS on x86_64 and arm64, the NixOS module that runs it, and
# the checks that build both and boot them.
{
  nixpkgs,
  go-overlay,
}:
{
  # The project's folder, as a path: `./.` in its flake.nix.
  src,
  # The package's name, the module's `services.<name>` and the unit's name.
  name,
  # null while go.mod requires nothing. With a dependency: set lib.fakeHash, build, and paste the hash the error
  # reports.
  vendorHash ? null,
  # The version last released, such as "1.3.0" or "1.3.0-rc.1": the project's CI tags the commit that sets a new one
  # v<version>. `release` is built with it, and `default` with <version>.dev-<commit>. Either reaches the program as
  # main.version, through -X. null builds one package, with neither.
  version ? null,
  # The commit being built, `self.rev or self.dirtyRev or null` in the project's flake: its first 8 characters end
  # the version of `default`. A flake has no commit when it is read as `path:`, and the version then ends in `local`.
  rev ? null,
  # No longer read: every project is built the same way. Kept so that flakes written before still evaluate.
  app ? null,
  extraFiles ? null,
  # A URL on the host that answers 2xx once the service works, such as "http://127.0.0.1:8080/up": the unit has
  # started only when it does. A deploy of a service that never answers then fails, and deploy-rs rolls the host
  # back. It is the default of the module's healthCheck.url, which a host can change.
  healthCheck ? null,
  # A NixOS module the service's module imports, for what is the project's own: options that set its environment,
  # more serviceConfig. Hosts and the checks get it with the module.
  extraModule ? { },
  # The folders of the tree that the service writes to, such as [ "storage" ]. The tree is read-only, so each is
  # kept in /var/lib/<name> instead, with a link in its place: the service still finds it beside the others.
  # What the folder held when it was built is copied there, without replacing what the service has written.
  state ? [ ],
  # The virtual machine check: a NixOS module for its node, with what the service needs to start, such as
  # services.<name>.database.createLocally = true, and Python that proves it works, such as
  # machine.wait_until_succeeds("curl -f http://localhost:8080/").
  vmNode ? { },
  vmTestScript ? "",
}:
let
  inherit (nixpkgs) lib;
  frontend = builtins.pathExists (src + "/package.json");
  # node_modules from bun.lock, for a frontend: this repository's bun2nix.
  bun2nix = pkgs: import ../bun2nix { inherit pkgs; };

  # The hosts are x86_64 NixOS; arm64 is built so the same service runs on an arm64 Linux. Nothing is built or
  # checked for any other system.
  forEachSystem =
    outputs:
    lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (system: outputs nixpkgs.legacyPackages.${system});

  # The Go toolchain is the exact release that .prototools names.
  goPin = (fromTOML (builtins.readFile (src + "/.prototools"))).go;
  goFor =
    pkgs:
    let
      goBin = go-overlay.lib.mkGoBin pkgs;
    in
    if goBin.hasVersion goPin then
      goBin.versions.${goPin}
    else
      throw "go-overlay in flake.lock has no Go ${goPin}: .prototools has to name an exact release, such as 1.27.4, and a new one needs `nix flake update go-overlay`";

  # A release is the commit that sets `version`, but a flake cannot see tags, so it builds both: `release` for the
  # tag, which CI pins in the cache and hosts deploy, and `default`, marked as the commit it is.
  devVersion =
    let
      commit =
        if rev == null then
          "local"
        else
          builtins.substring 0 8 rev + lib.optionalString (lib.hasSuffix "-dirty" rev) "-dirty";
    in
    "${version}.dev-${commit}";

  # Building it runs `go test ./...`: a failing test fails the build. A test that needs a development service has
  # to skip when that service's variable is unset, as it is here.
  packageFor =
    pkgs: stamp:
    let
      # What `bun install` writes, fetched on its own from bun.lock, so the build needs no network. Install scripts
      # do not run.
      nodeModules = (bun2nix pkgs).nodeModules {
        name = "${name}-node-modules";
        bunLock = src + "/bun.lock";
        src = lib.fileset.toSource {
          root = src;
          fileset = lib.fileset.unions [
            (src + "/package.json")
            (src + "/bun.lock")
          ];
        };
      };
    in
    (pkgs.buildGoModule.override { go = goFor pkgs; }) {
      inherit name vendorHash;
      # Every tracked file but what only Nix, CI and development read: what Go embeds, what the tests read and what
      # the service reads when it runs.
      src = lib.fileset.toSource {
        root = src;
        fileset = lib.fileset.difference src (
          lib.fileset.unions (
            map (file: lib.fileset.maybeMissing (src + "/${file}")) [
              "flake.nix"
              "flake.lock"
              ".github"
              "compose.yml"
              "dev.env"
            ]
          )
        );
      };
      # A static, stripped binary: no libc or other library comes with it.
      env.CGO_ENABLED = 0;
      ldflags = [
        "-s"
        "-w"
      ]
      ++ lib.optional (stamp != null) "-X main.version=${stamp}";
      meta.mainProgram = name;
      nativeBuildInputs = lib.optional frontend pkgs.bun;
      # With a package.json, bun builds the frontend before Go compiles, so Go can embed it. The script is
      # package.json's `build`, if it has one, and --bun runs what asks for `node` with bun. node_modules goes once
      # it is built, or Go would look for packages in it. This is preConfigure because the derivation that vendors
      # Go's dependencies inherits preBuild.
      preConfigure = lib.optionalString frontend ''
        cp -R ${nodeModules} node_modules
        chmod -R u+w node_modules
        HOME=$TMPDIR bun run --bun --if-present build
        rm -rf node_modules
      '';
      # The module starts bin/<name>. Go names a binary after its main package's folder, or after the module path's
      # last element when that package is the module's root, so a single binary is renamed to it. The tree is
      # installed in share/<name>, where the service runs.
      postInstall = ''
        if [ ! -e $out/bin/${name} ]; then
          binaries=$(ls $out/bin)
          if [ $(echo "$binaries" | wc -l) -ne 1 ]; then
            echo "Go built $(echo $binaries), none of them ${name}: name the service's main package's folder ${name}" >&2
            exit 1
          fi
          mv $out/bin/$binaries $out/bin/${name}
        fi
        # buildGoModule copies the vendored dependencies in read-only.
        if [ -d vendor ]; then chmod -R u+w vendor; rm -rf vendor; fi
        mkdir -p $out/share
        cp -R . $out/share/${name}
      ''
      # A folder the service writes to moves beside the tree, as what the unit first fills its state with, and a
      # link to that state takes its place.
      + lib.concatMapStrings (
        dir:
        let
          inTree = lib.escapeShellArg "share/${name}/${dir}";
          seed = lib.escapeShellArg "share/${name}-state/${dir}";
        in
        ''
          mkdir -p "$(dirname $out/${inTree})" "$(dirname $out/${seed})"
          if [ -d $out/${inTree} ]; then mv $out/${inTree} $out/${seed}; else mkdir $out/${seed}; fi
          ln -s ${lib.escapeShellArg "/var/lib/${name}/${dir}"} $out/${inTree}
        ''
      ) state;
    };

  packages = forEachSystem (
    pkgs:
    if version == null then
      { default = packageFor pkgs null; }
    else
      {
        default = packageFor pkgs devVersion;
        release = packageFor pkgs version;
      }
  );

  module =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.services.${name};
      # Asks the URL once a second until it answers 2xx, and fails when the timeout runs out first.
      probe = pkgs.writeShellScript "${name}-health" ''
        for _ in $(${pkgs.coreutils}/bin/seq ${toString cfg.healthCheck.timeout}); do
          ${lib.getExe pkgs.curl} --fail --silent --max-time 2 --output /dev/null ${lib.escapeShellArg cfg.healthCheck.url} && exit 0
          ${pkgs.coreutils}/bin/sleep 1
        done
        echo ${lib.escapeShellArg "${cfg.healthCheck.url} did not answer within ${toString cfg.healthCheck.timeout}s"} >&2
        exit 1
      '';
      # Fills the state with what the package holds for it. A file that is already there stays as it is.
      seedState = pkgs.writeShellScript "${name}-state" ''
        ${pkgs.coreutils}/bin/cp -R --update=none --no-preserve=mode,ownership \
          ${cfg.package}/share/${name}-state/. "$STATE_DIRECTORY"
      '';
    in
    {
      imports = [ extraModule ];

      options.services.${name} = {
        enable = lib.mkEnableOption name;
        package = lib.mkOption {
          type = lib.types.package;
          default = packages.${pkgs.stdenv.hostPlatform.system}.default;
          defaultText = lib.literalExpression "the flake's package for the host's system";
          description = ''
            The package to run. A host deploys a release, at its tag, with the flake's `release` package:
            `inputs.<name>.packages.''${pkgs.stdenv.hostPlatform.system}.release`, the build CI keeps in the cache.
          '';
        };
        environment = lib.mkOption {
          type = lib.types.attrsOf lib.types.str;
          default = { };
          example = {
            APP_ENV = "production";
          };
          description = "The service's environment variables: the names development sets, with this host's values.";
        };
        environmentFile = lib.mkOption {
          type = lib.types.nullOr lib.types.path;
          default = null;
          example = "/run/secrets/${name}.env";
          description = "A file of VAR=value lines for the secrets. It is read when the service starts and never enters the Nix store.";
        };
        database.createLocally = lib.mkEnableOption "a PostgreSQL database on this host, named after the service and owned by it, with DATABASE_URL set to it";
        healthCheck = {
          url = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = healthCheck;
            example = "http://127.0.0.1:8080/up";
            description = ''
              A URL that answers 2xx once the service works. The unit has started only when it does, so a switch, and a
              deploy-rs deploy, fails when the service does not come up, and deploy-rs rolls back. null starts it as soon
              as the process runs.
            '';
          };
          timeout = lib.mkOption {
            type = lib.types.ints.positive;
            default = 60;
            description = "Seconds the service has to answer at healthCheck.url before its start fails.";
          };
        };
      };

      config = lib.mkIf cfg.enable {
        # The service's user, which systemd names after the unit, logs in over the socket without a password.
        services.postgresql = lib.mkIf cfg.database.createLocally {
          enable = true;
          ensureDatabases = [ name ];
          ensureUsers = [
            {
              inherit name;
              ensureDBOwnership = true;
            }
          ];
        };
        # The URL names that user. A driver that is given none asks the system who it runs as, and the static binary
        # cannot find a DynamicUser, which is in no /etc/passwd: it would log in as no one.
        services.${name}.environment = lib.mkIf cfg.database.createLocally {
          DATABASE_URL = lib.mkDefault "postgres://${name}@/${name}?host=/run/postgresql";
        };

        systemd.services.${name} = {
          wantedBy = [ "multi-user.target" ];
          wants = [ "network-online.target" ];
          requires = lib.optional cfg.database.createLocally "postgresql.target";
          after = [ "network-online.target" ] ++ lib.optional cfg.database.createLocally "postgresql.target";
          inherit (cfg) environment;
          serviceConfig = {
            ExecStart = lib.getExe cfg.package;
            Restart = "on-failure";
            # Its own throwaway user, a read-only system and a private /tmp.
            DynamicUser = true;
            EnvironmentFile = lib.mkIf (cfg.environmentFile != null) cfg.environmentFile;
            # The start job waits for the probe, so systemctl and switch-to-configuration report a service that
            # never answers as failed.
            ExecStartPre = lib.mkIf (state != [ ]) seedState;
            ExecStartPost = lib.mkIf (cfg.healthCheck.url != null) probe;
            TimeoutStartSec = lib.mkIf (cfg.healthCheck.url != null) (cfg.healthCheck.timeout + 30);
            # It runs in the tree it was built from, which is read-only. What it writes goes to the directory systemd
            # gives it, /var/lib/<name>, named in $STATE_DIRECTORY: the folders in `state` are links to it.
            WorkingDirectory = "${cfg.package}/share/${name}";
            StateDirectory = name;
          };
        };
      };
    };
in
{
  inherit packages;
  nixosModules.default = module;

  # What `nix flake check` builds, for the system it runs on: the package, the unit the module writes, and a NixOS
  # virtual machine that boots with the module on, so the unit, its user and the binary are tried the way a host runs
  # them. The virtual machine needs KVM; `module` is the part of it that builds anywhere.
  checks = forEachSystem (pkgs: {
    package = packages.${pkgs.stdenv.hostPlatform.system}.default;
    module =
      (lib.nixosSystem {
        inherit (pkgs.stdenv.hostPlatform) system;
        modules = [
          module
          {
            services.${name}.enable = true;
            boot.isContainer = true;
            system.stateVersion = lib.trivial.release;
          }
        ];
      }).config.systemd.units."${name}.service".unit;
    vm = pkgs.testers.runNixOSTest {
      inherit name;
      nodes.machine = {
        imports = [
          module
          vmNode
        ];
        services.${name}.enable = true;
      };
      testScript = ''
        machine.wait_for_unit("${name}.service")
        machine.succeed("sleep 3 && systemctl is-active ${name}.service")
      ''
      + vmTestScript;
    };
  });
}
