# node_modules from bun.lock alone, for a flake's bun frontend: a fork of bun2nix (default.nix says what changed).
{
  inputs.nixpkgs.url = "https://flakehub.com/f/NixOS/nixpkgs/0";

  outputs =
    { nixpkgs, ... }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
    in
    {
      # bun2nix.lib.nodeModules pkgs { src = <a folder with package.json and bun.lock>; }
      lib.nodeModules = pkgs: (import ./. { inherit pkgs; }).nodeModules;

      # The cache entry creator's build runs its tests.
      checks = nixpkgs.lib.genAttrs systems (system: {
        cache-entry-creator = (import ./. { pkgs = nixpkgs.legacyPackages.${system}; }).cacheEntryCreator;
      });
    };
}
