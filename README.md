# tools

Nix tools for building and shipping projects, one in each folder:

- [`bun2nix/`](bun2nix): builds a bun project's `node_modules` in the Nix sandbox from its `bun.lock`.
- [`go-flake/`](go-flake): the flake of a Go service or application that ships to NixOS, with its NixOS module and checks.
