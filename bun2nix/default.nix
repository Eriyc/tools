# node_modules for a bun project, built in the Nix sandbox from its bun.lock alone. A fork of bun2nix
# (https://github.com/nix-community/bun2nix), whose cache entry creator it keeps: bun.lock is read when the flake is
# evaluated, so there is no bun.nix to generate, and every lockfile version whose `packages` keep bun 1.2's layout
# is read.
{ pkgs }:
let
  inherit (pkgs) lib;

  # Names a package's folder in bun's install cache the way bun does, which takes bun's own wyhash for pre-release
  # and build versions.
  cacheEntryCreator = pkgs.stdenvNoCC.mkDerivation {
    pname = "bun2nix-cache-entry-creator";
    version = "2.1.2";
    src = ./cache-entry-creator;
    nativeBuildInputs = [ pkgs.zig_0_15.hook ];
    postConfigure = ''
      ln -s ${pkgs.callPackage ./cache-entry-creator/deps.nix { }} $ZIG_GLOBAL_CACHE_DIR/p
    '';
    zigBuildFlags = [ "--release=fast" ];
    doCheck = true;
    meta.mainProgram = "cache_entry_creator";
  };

  # bun.lock is JSON with trailing commas, which fromJSON refuses.
  readLock =
    file:
    builtins.fromJSON (
      lib.concatMapStrings (part: if builtins.isList part then builtins.head part else part) (
        builtins.split ",([[:space:]]*[]}])" (builtins.readFile file)
      )
    );

  # A registry package is [ "name@version" "tarball URL, empty for npm's registry" { ... } "integrity" ]. Anything
  # else, from git, a URL, a path or a workspace, is refused: it is not in the registry and bun.lock holds no hash
  # for it.
  toPackage =
    entry:
    let
      id = builtins.head entry;
      parts = builtins.match "(@?[^@]+)@([^:/]+)" id;
      name = builtins.elemAt parts 0;
      version = builtins.elemAt parts 1;
      tarball = builtins.elemAt entry 1;
      url =
        if tarball != "" then
          tarball
        else
          "https://registry.npmjs.org/${name}/-/${baseNameOf name}-${version}.tgz";
      host = builtins.head (builtins.match "https?://([^/]+)/.*" url);
    in
    if parts == null || builtins.length entry != 4 then
      throw "bun.lock: ${id} is not a registry package, and tools/bun2nix only fetches those"
    else
      {
        inherit id;
        src = pkgs.fetchurl {
          inherit url;
          hash = builtins.elemAt entry 3;
        };
        registry = if host == "registry.npmjs.org" then "" else host;
      };

  # bun's install cache, holding every package bun.lock names. One package can appear under several keys.
  bunCache =
    bunLock:
    let
      lock = readLock bunLock;
      packages = lib.attrValues (
        lib.listToAttrs (
          map (entry: lib.nameValuePair (builtins.head entry) (toPackage entry)) (lib.attrValues lock.packages)
        )
      );
      list = pkgs.writeText "bun-packages" (
        lib.concatMapStrings (p: "${p.id}\t${p.src}\t${p.registry}\n") packages
      );
      # Scripts that ask for `node` get bun.
      node = pkgs.runCommand "bun-as-node" { } "mkdir -p $out/bin && ln -s ${lib.getExe pkgs.bun} $out/bin/node";
    in
    assert lib.assertMsg (lock.lockfileVersion <= 3)
      "bun.lock has lockfileVersion ${toString lock.lockfileVersion}, which tools/bun2nix has not been checked against";
    pkgs.stdenvNoCC.mkDerivation {
      name = "bun-cache";
      nativeBuildInputs = [
        pkgs.libarchive
        cacheEntryCreator
        node
      ];
      dontUnpack = true;
      buildPhase = ''
        runHook preBuild
        while IFS=$'\t' read -r id src registry; do
          dir="$out/share/bun-packages/$id"
          mkdir -p "$dir"
          bsdtar --extract --file "$src" --directory "$dir" --strip-components=1 --no-same-owner --no-same-permissions
          chmod -R u+rwX "$dir"
          cache_entry_creator --out "$out/share/bun-cache" --name "$id" --package "$dir" \
            ''${registry:+--registry "$registry"}
        done < ${list}
        patchShebangs "$out/share/bun-packages"
        runHook postBuild
      '';
      dontInstall = true;
      dontFixup = true;
    };
in
{
  inherit cacheEntryCreator;

  # node_modules as `bun install` writes it from src, which holds package.json and bun.lock. Install scripts do not
  # run. bunLock is read when the flake is evaluated: give the project's own bun.lock when src is a filtered copy,
  # which `nix flake check --no-build` does not write to the store, so it cannot be read.
  nodeModules =
    {
      src,
      bunLock ? src + "/bun.lock",
      name ? "node-modules",
    }:
    pkgs.stdenvNoCC.mkDerivation {
      inherit name src;
      nativeBuildInputs = [ pkgs.bun ];
      dontConfigure = true;
      buildPhase = ''
        runHook preBuild
        export HOME=$TMPDIR BUN_INSTALL_CACHE_DIR=$TMPDIR/bun-cache
        cp -r ${bunCache bunLock}/share/bun-cache "$BUN_INSTALL_CACHE_DIR"
        chmod -R u+w "$BUN_INSTALL_CACHE_DIR"
        bun install --frozen-lockfile --ignore-scripts --no-progress
        runHook postBuild
      '';
      installPhase = "cp -R node_modules $out";
      dontFixup = true;
    };
}
