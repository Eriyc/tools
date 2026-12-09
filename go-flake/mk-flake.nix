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
  # false: a Go service, built from the Go files alone.
  # true: a full application, such as a web framework's. It is built from every tracked file, its frontend is built
  # by bun first when there is a package.json, the binary is installed as bin/<name> whatever the Go module is
  # called, and the built tree is installed in share/<name>, where the service runs.
  app ? false,
  # null while go.mod requires nothing. With a dependency: set lib.fakeHash, build, and paste the hash the error
  # reports.
  vendorHash ? null,
  # A service is built from its Go files only. A file that Go embeds or a test reads goes here, as a path.
  extraFiles ? [ ],
  # The virtual machine check: a NixOS module for its node, with what the service needs to start, such as
  # services.<name>.database.createLocally = true, and Python that proves it works, such as
  # machine.wait_until_succeeds("curl -f http://localhost:8080/").
  vmNode ? { },
  vmTestScript ? "",
}:
let
  inherit (nixpkgs) lib;
  frontend = app && builtins.pathExists (src + "/package.json");
  bun2nix = pkgs: import ../bun2nix { inherit pkgs; };

  # The hosts are x86_64 NixOS; arm64 is built so the same service runs on an arm64 Linux. Nothing is built or
  # checked for any other system.
  forEachSystem =
    outputs:
    lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (system: outputs nixpkgs.legacyPackages.${system});

  # The Go toolchain's version is written once, in .prototools, and the build uses that release. "1.27" takes the
  # newest 1.27 release in flake.lock, and a pin that names no release, such as "latest", the newest stable one.
  goPin = (fromTOML (builtins.readFile (src + "/.prototools"))).go;
  goFor =
    pkgs:
    let
      goBin = go-overlay.lib.mkGoBin pkgs;
      newestOf = minor: lib.findFirst (v: v.minor == minor && v.status != "prerelease") null goBin.versionInfo;
    in
    if goBin.hasVersion goPin then
      goBin.versions.${goPin}
    else if builtins.match "[0-9]+\\.[0-9]+" goPin != null && newestOf goPin != null then
      goBin.versions.${(newestOf goPin).version}
    else if builtins.match "[0-9].*" goPin == null then
      goBin.latestStable
    else
      throw "go-overlay in flake.lock has no Go ${goPin}, the go in .prototools: run `nix flake update go-overlay`";

  # Building it runs `go test ./...`: a failing test fails the build. A test that needs a development service has
  # to skip when that service's variable is unset, as it is here.
  packageFor =
    pkgs:
    let
      # What `bun install` writes, fetched on its own from bun.lock, so the build needs no network. Install scripts
      # do not run.
      nodeModules = (bun2nix pkgs).nodeModules {
        name = "${name}-node-modules";
        src = lib.fileset.toSource {
          root = src;
          fileset = lib.fileset.unions [
            (src + "/package.json")
            (src + "/bun.lock")
          ];
        };
      };
    in
    (pkgs.buildGoModule.override { go = goFor pkgs; }) (
      {
        inherit name vendorHash;
        src = lib.fileset.toSource {
          root = src;
          fileset =
            if app then
              # Everything but what only Nix, CI and development read.
              lib.fileset.difference src (
                lib.fileset.unions (
                  map (file: lib.fileset.maybeMissing (src + "/${file}")) [
                    "flake.nix"
                    "flake.lock"
                    ".github"
                    "compose.yml"
                    "dev.env"
                  ]
                )
              )
            else
              # Only what the compiler reads, so a change to anything else rebuilds nothing.
              lib.fileset.unions (
                [
                  (src + "/go.mod")
                  (lib.fileset.maybeMissing (src + "/go.sum"))
                  (lib.fileset.fileFilter (file: file.hasExt "go") src)
                ]
                ++ extraFiles
              );
        };
        # A static, stripped binary: no libc or other library comes with it.
        env.CGO_ENABLED = 0;
        ldflags = [
          "-s"
          "-w"
        ];
        # The module starts bin/<name>. In a service, Go names the binary after its main package's folder, or after
        # the last element of the module path when that package is the module's root.
        meta.mainProgram = name;
      }
      // lib.optionalAttrs app {
        # The main package is the module's root.
        subPackages = [ "." ];
        nativeBuildInputs = lib.optional frontend pkgs.bun;
        # The frontend is built before Go compiles, so Go can embed it. The script is package.json's `build`, and
        # --bun runs what asks for `node` with bun. This is preConfigure because the derivation that vendors Go's
        # dependencies inherits preBuild.
        preConfigure = lib.optionalString frontend ''
          cp -R ${nodeModules} node_modules
          chmod -R u+w node_modules
          HOME=$TMPDIR bun run --bun build
        '';
        postInstall = ''
          [ -e $out/bin/${name} ] || mv $out/bin/* $out/bin/${name}
          rm -rf node_modules vendor
          mkdir -p $out/share
          cp -R . $out/share/${name}
        '';
      }
    );

  packages = forEachSystem (pkgs: {
    default = packageFor pkgs;
  });

  module =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.services.${name};
    in
    {
      options.services.${name} = {
        enable = lib.mkEnableOption name;
        package = lib.mkOption {
          type = lib.types.package;
          default = packages.${pkgs.stdenv.hostPlatform.system}.default;
          defaultText = lib.literalExpression "the flake's package for the host's system";
          description = "The package to run.";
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
        services.${name}.environment = lib.mkIf cfg.database.createLocally {
          DATABASE_URL = lib.mkDefault "postgres:///${name}?host=/run/postgresql";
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
          }
          // lib.optionalAttrs app {
            # It runs in the tree it was built from, which is read-only. What it writes goes to the directory systemd
            # gives it, /var/lib/<name>, named in $STATE_DIRECTORY.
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
