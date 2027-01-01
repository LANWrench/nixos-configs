# nix-config

NixOS and Home Manager config for Michael's own machines. Servers are in `~/projects/nix-fleet`.

Start with `README.md`: "Where is…?" finds existing settings and "Where does a new thing go?" places new ones. Runbooks are in `docs/`.

## Rules
- Get approval before `nixos-rebuild test` or `switch`; both activate the config. Agents can't run them (sudo needs a password and OpenCode denies `sudo`), so ask Michael to run them.
- Don't leave unfinished edits in tracked files. The weekly auto-update builds and activates the working tree, including uncommitted changes.
- Anything in `common/` also reaches `wsl-work`, a work machine. Keep personal context and apps in `hosts/nixos-desktop/`.
- Keep Nix explicit: no `mkDefault` or conditionals in shared files. If a shared setting breaks one host, move it to the module or host that owns it.
- Add only packages and extensions that will be used. An unused VS Code extension once blocked auto-updates for three weeks.
- Put language support in Neovim first; VS Code stays minimal.
- tmux settings go in `common/tmux.nix` unless they exist only because of WSL.

## Check a change
1. `git add` new files; flakes ignore untracked ones.
2. Build without activating: `nix build --no-link .#nixosConfigurations.nixos-desktop.config.system.build.toplevel`
3. For changes to shared files, also evaluate `wsl-work`: `nix eval --raw .#nixosConfigurations.wsl-work.config.system.build.toplevel.drvPath`
4. For a pure refactor, that path must be identical before and after, on each affected host.
