# The outputs of a Go project's flake, which calls lib.mkFlake: mk-flake.nix says what it builds and what it takes.
{
  inputs = {
    nixpkgs.url = "https://flakehub.com/f/NixOS/nixpkgs/0";
    # Every Go release, as go.dev ships it, so the build uses the exact Go that .prototools names.
    go-overlay = {
      url = "github:purpleclay/go-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # node_modules from bun.lock, for a frontend: ../bun2nix, as FlakeHub publishes it.
    bun2nix = {
      url = "https://flakehub.com/f/Eriyc/bun2nix/*";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      nixpkgs,
      go-overlay,
      bun2nix,
      ...
    }:
    {
      lib.mkFlake = import ./mk-flake.nix { inherit nixpkgs go-overlay bun2nix; };
    };
}
