# bun2nix

Builds a bun project's `node_modules` in the Nix sandbox from its `bun.lock`,
for the flakes that the `prototools` template generates. It is a fork of
[bun2nix](https://github.com/nix-community/bun2nix), whose releases refuse the
`bun.lock` that bun 1.4 writes, cut down to what that flake needs:

- `bun.lock` is read while the flake evaluates, so there is no `bun.nix` to
  generate or keep in step.
- Only registry packages are fetched; a dependency from git, a URL, a path or a
  workspace stops the evaluation with its name.
- `cache-entry-creator/` is bun2nix's, unchanged: it names each package's folder
  in bun's install cache.

```nix
inputs.bun2nix.url = "https://flakehub.com/f/Eriyc/bun2nix/*";
# ...
nodeModules = bun2nix.lib.nodeModules pkgs { src = ./frontend; };
```

It is published on FlakeHub as [Eriyc/bun2nix](https://flakehub.com/flake/Eriyc/bun2nix) when the FlakeHub
workflow is run by hand; `github:Eriyc/tools?dir=bun2nix` works too. `nix flake check` here builds the cache entry
creator and runs its tests.
