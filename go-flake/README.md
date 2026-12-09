# go-flake

The flake of a Go service or application that ships to NixOS: its package for
`x86_64-linux` and `aarch64-linux`, a NixOS module, `services.<name>`, that
runs it, and checks that build both and boot them in a virtual machine.
[`mk-flake.nix`](mk-flake.nix) documents each argument.

- Go is the exact release that `.prototools` names, from
  [go-overlay](https://github.com/purpleclay/go-overlay).
- The module's unit waits for `healthCheck`, a URL, before it counts as
  started, so a deploy of a service that never answers fails, and deploy-rs
  rolls the host back.
- It is built from every tracked file. With a `package.json`, bun runs its
  `build` script first, if it has one, with `node_modules` from
  [`../bun2nix`](../bun2nix). The tree is installed beside the binary, and
  the service runs in it.
- With `version`, the flake has two packages: `release`, which Go sees as
  `main.version` = `1.3.0`, and `default`, `1.3.0.dev-<commit>`. A host
  deploys `release`, at the tag the project's CI gave the commit:
  `services.<name>.package = <input>.packages.${system}.release;`.
- The tree is read-only. A folder of it that the service writes to, such as
  `storage`, is named in `state`: it is kept in `/var/lib/<name>`, and the
  service finds it where it was.

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    go-overlay = {
      url = "github:purpleclay/go-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    go-flake = {
      url = "github:Eriyc/tools?dir=go-flake";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.go-overlay.follows = "go-overlay";
    };
  };

  outputs =
    { go-flake, ... }:
    go-flake.lib.mkFlake {
      src = ./.;
      name = "my-service";
    };
}
```

go-overlay is the project's own input so that its updates, which bring new Go
releases, reach the project's `flake.lock` without waiting for this repository.
