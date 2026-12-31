{
  pkgs,
  pkgs-stable,
  inputs,
  ...
}:

# This machine's user apps and their settings (home-manager).
{
  # Function form: `config` here is home-manager's (secret paths, home dir).
  home-manager.users.michael = { config, ... }: let
    # Global agent instructions: a pointer to AI Home, which holds the content.
    # Kept on this host, not in common/, so personal context stays off wsl-work.
    aiHomeContext = ''
      My persistent AI environment (AI_HOME) is ${config.home.homeDirectory}/ai-home.

      Before substantive work, read AI_HOME/AGENTS.md and follow it. Read only
      the context relevant to the current task. If AI_HOME or a file in it is
      unavailable, say so rather than guessing.
    '';
    aiHomeLink = path:
      config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/ai-home/${path}";
  in {
    programs.claude-code.context = aiHomeContext; # ~/.claude/CLAUDE.md
    programs.opencode.context = aiHomeContext; # ~/.config/opencode/AGENTS.md

    # AI Home's OpenCode agents and commands, and its skills for Claude Code.
    # Out-of-store links, so edits in AI Home apply without a rebuild. Claude
    # Code gets one link per skill because ~/.claude/skills also holds the
    # app-managed synced/ folder. Add new AI Home skills to this list.
    xdg.configFile = {
      "opencode/agents".source = aiHomeLink "harness/opencode/agents";
      "opencode/commands".source = aiHomeLink "harness/opencode/commands";
    };
    home.file = builtins.listToAttrs (map (skill: {
      name = ".claude/skills/${skill}";
      value.source = aiHomeLink "skills/${skill}";
    }) [ "project-goals" "independent-review" "wrap-up" ]);

    # Decrypt to a fixed absolute path. The home-manager agenix module otherwise
    # decrypts under ${XDG_RUNTIME_DIR}, and that literal string ends up in
    # opencode's JSON config — opencode does NOT expand env vars in {file:...}
    # paths (verified against opencode 1.18.3), so it must be a plain path.
    age.secrets."opencode-env" = {
      file = ../../secrets/opencode-env.age;
      path = "${config.home.homeDirectory}/.config/agenix/opencode-env";
    };

    # Host-specific packages
    home.packages = with pkgs; [
      # Browsers and communication
      brave
      # unstable, not stable: 1.0.171 dropped the legacy module updater and
      # crashes ("Cannot find module 'discord_desktop_core'") without the
      # localModulesRoot fix (nixpkgs #596428). Unstable has it; the 26.11
      # backport (#602224) merged 2026-12-16 but isn't in the channel yet.
      pkgs.discord
      pkgs-stable.mailspring # Use stable to avoid Electron build issues

      # File managers and utilities
      peazip
      pkgs-stable.kdePackages.k3b
      cryptomator

      # Productivity
      # logseq dropped 2026-07-20: stuck on EOL electron-39.8.10 (marked insecure)
      pkgs-stable.obsidian # Use stable to avoid Electron build issues

      # Media
      vlc

      # 3D printing — slicer for the Flashforge Adventurer 5M Pro (built-in
      # profile; sends jobs over LAN). Camera isn't shown in stock Orca: use
      # http://<printer-ip>:8080/?action=stream in a browser.
      #
      # Wrapped: with the session-wide Nvidia GL tweaks (hardware.nix) its menus
      # flicker and sometimes don't open. Dropping them for Orca only, plus
      # WebKit's DMA-BUF renderer, fixed it (tested 2026-12-17; GDK_BACKEND=x11
      # alone did not). All four changed together: the culprit wasn't narrowed
      # down, __GL_THREADED_OPTIMIZATION being the likeliest.
      (symlinkJoin {
        name = "orca-slicer-nvidia-fix-${orca-slicer.version}";
        paths = [ orca-slicer ];
        nativeBuildInputs = [ makeWrapper ];
        # Replace the symlinked bin/orca-slicer (itself a nixpkgs wrapper) rather
        # than wrapProgram, which would clobber its .orca-slicer-wrapped target.
        postBuild = ''
          rm $out/bin/orca-slicer
          makeWrapper ${orca-slicer}/bin/orca-slicer $out/bin/orca-slicer \
            --unset __GL_THREADED_OPTIMIZATION \
            --unset __GL_GSYNC_ALLOWED \
            --unset __GL_VRR_ALLOWED \
            --set WEBKIT_DISABLE_DMABUF_RENDERER 1
        '';
      })

      # AI
      # unstable, not stable: 26.05 froze lmstudio at 0.4.15; unstable tracks
      # upstream releases. Swapped 2026-10-11.
      lmstudio
      # Goose agent, desktop app. Runs locally; models through LiteLLM
      # (https://llm.handmc.net/v1, its own virtual key, set in the app).
      goose-desktop
      # opencode desktop app. It bundles the unwrapped CLI and starts its own
      # background server from it, so it needs the same LiteLLM env vars as
      # programs.opencode.package below (see the notes there).
      (symlinkJoin {
        name = "opencode-desktop-litellm-${opencode-desktop.version}";
        paths = [ opencode-desktop ];
        nativeBuildInputs = [ makeWrapper ];
        postBuild = ''
          rm $out/bin/opencode-desktop
          makeWrapper ${opencode-desktop}/bin/opencode-desktop $out/bin/opencode-desktop \
            --set LITELLM_BASE_URL https://llm.handmc.net/v1 \
            --run 'LITELLM_API_KEY="$(tr -d "\n" < ${config.age.secrets."opencode-env".path})"; export LITELLM_API_KEY'
        '';
      })
      # T3 Code: GUI for coding agents, used mainly for its iPhone app (pairs
      # with this machine), with OpenCode as the provider. Gives `t3code-desktop`
      # and the `t3` server. It starts its own `opencode serve`; it should find the
      # wrapped opencode (LiteLLM env) on PATH, but that's unverified: if models
      # are missing, set the binary path in Settings → Providers. Added 2026-12-28.
      t3code
      # Claude Desktop (official Linux beta), from the llm-agents flake input.
      # Linux beta: no Computer Use; quick-entry hotkey needs GlobalShortcuts.
      inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.claude-desktop
      inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.hermes-desktop

      # Utilities
      # Hex (anoma.ly/hex): local voice dictation. Hold the shortcut, speak, and
      # it pastes at the cursor. Its wrapper brings wtype/wl-copy for pasting on
      # niri; the shortcut comes from the GlobalShortcuts portal
      # (xdg-desktop-portal-gnome). Speech models download to ~/.local/share/hex
      # on first run (`hex model install`). Started by hex.service below.
      anomaly-hex
      localsend
      gnome-calculator
      teamviewer
      qbittorrent

      # Container tools
      distrobox

      # Infrastructure tools
      azure-storage-azcopy
      terraform
      opentofu
      colmena
      kubectl
      dotnet-sdk

      # BTRFS Tools
      btrfs-assistant

      # Themes and icons
      # nordic + orchis-theme dropped 2026-08-01: both removed upstream (depended on
      # gtk-engine-murrine / GTK2). Unused here — niri themes via Stylix
      # catppuccin-mocha, not these GTK themes.
      hackneyed
      kora-icon-theme
      reversal-icon-theme
    ];

    # Services
    services.podman.enable = true;

    # Hex's background process, started with the niri session. Mirrors upstream's
    # packaging/hex.service (nixpkgs ships no unit). The name matters: `hex` and
    # `hex start` start hex.service when it's loaded, and session.env is the
    # display environment they write for it.
    systemd.user.services.hex = {
      Unit = {
        Description = "Hex background dictation";
        PartOf = [ "graphical-session.target" ];
        After = [ "graphical-session.target" ];
        StartLimitIntervalSec = 60;
        StartLimitBurst = 5;
      };
      Service = {
        Type = "notify";
        NotifyAccess = "main";
        ExecStart = "${pkgs.anomaly-hex}/bin/hex service";
        EnvironmentFile = "-%h/.local/share/hex/session.env";
        Restart = "on-failure";
        RestartSec = 3;
        TimeoutStopSec = 30;
        UMask = "0077";
      };
      Install.WantedBy = [ "graphical-session.target" ];
    };

    # Programs
    programs.onlyoffice.enable = true;

    programs.obs-studio = {
      enable = true;
      package = (
        pkgs.obs-studio.override {
          cudaSupport = true;
        }
      );
      plugins = with pkgs.obs-studio-plugins; [
        wlrobs
        obs-pipewire-audio-capture
        obs-backgroundremoval
      ];
    };

    # opencode pointed at the fleet LiteLLM gateway (llm.handmc.net → app01:4000).
    # The opencode-plugin-litellm plugin queries the proxy's /v1/models at startup
    # and registers every model automatically — so the model list lives ONLY in
    # LiteLLM (its database, edited in the UI). Add a role there and it shows up
    # here on next launch; nothing to maintain in
    # this file. The plugin is auto-installed by opencode into
    # ~/.config/opencode/node_modules (not managed here). It caches the list in
    # ~/.cache/opencode-litellm/ and can keep a stale one across restarts: after
    # adding or removing a role, `opencode service stop` and delete that cache.
    #
    # On opencode 2.x the plugin (1.11.0) can't see the provider block below: it
    # sets up before opencode registers configured providers, so it falls back to
    # probing localhost:4000/8000/8080 — and on this box it finds llama-server on
    # 8080 and lists only the raw local models. Its env vars still work, so the
    # wrapper sets them. They must reach opencode's background server
    # (`opencode serve --service`), which inherits them from the opencode that
    # starts it — after changing this, run `opencode service stop` once.
    # The key is read from the agenix file at launch, never put in the Nix store
    # (which is world-readable).
    #
    # The provider block stays: it's what the plugin reads on opencode 1.x and
    # what it should read once it supports opencode 2.
    programs.opencode.package = pkgs.symlinkJoin {
      name = "opencode-litellm-${pkgs.opencode.version}";
      paths = [ pkgs.opencode ];
      nativeBuildInputs = [ pkgs.makeWrapper ];
      # Replace (not wrapProgram) the symlinked bin/opencode: it's itself a wrapper
      # around bin/.opencode-wrapped, which wrapProgram would clobber.
      postBuild = ''
        rm $out/bin/opencode
        makeWrapper ${pkgs.opencode}/bin/opencode $out/bin/opencode \
          --set LITELLM_BASE_URL https://llm.handmc.net/v1 \
          --run 'LITELLM_API_KEY="$(tr -d "\n" < ${config.age.secrets."opencode-env".path})"; export LITELLM_API_KEY'
      '';
    };
    programs.opencode.settings = {
      "$schema" = "https://opencode.ai/config.json";
      plugin = [ "opencode-plugin-litellm@latest" ];
      provider.litellm = {
        npm = "@ai-sdk/openai-compatible";
        name = "Fleet LiteLLM";
        options = {
          baseURL = "https://llm.handmc.net/v1";
          # opencode's {file:...} inlines the file's raw contents (trailing newline
          # trimmed) as the key, so opencode-env.age must hold ONLY the bare key.
          apiKey = "{file:${config.age.secrets."opencode-env".path}}";
        };
      };
      # Role names, not models: what each role points at is managed in LiteLLM's
      # UI (https://llm.handmc.net/ui -> Models), so swapping a model never
      # touches this file. Role guide: ~/projects/nix-fleet/LLM-ROLES.md.
      # V2 fields (`agents`, `permissions` rule lists); the last matching rule wins.
      # Global rules apply to every agent, subagents included (a subagent uses its
      # own rules, not its parent's); agent rules are appended after these.
      # Shell asks by default with a short read-only allowlist: the docs call
      # command matching best effort and advise an allowlist over a blocklist.
      # "Allow always" adds per-project approvals on top. Added 2026-12-31.
      permissions = [
        { action = "shell"; resource = "*"; effect = "ask"; }
      ] ++ map (cmd: { action = "shell"; resource = "${cmd} *"; effect = "allow"; }) [
        "ls" "cat" "head" "tail" "wc" "rg" "grep" "which" "pwd"
        "git status" "git diff" "git log" "git show"
        "nix eval" "nix build --no-link"
      ] ++ [
        # Exceptions inside allowed commands: --output writes files, rg --pre
        # runs a program.
        { action = "shell"; resource = "git *--output*"; effect = "ask"; }
        { action = "shell"; resource = "rg *--pre*"; effect = "ask"; }
        # Known gap (tested 2026-12-31, opencode 2.6.7): the scanner drops
        # redirects, so an allowed command can write anywhere with `>`, e.g.
        # `cat a > ~/b` ran with no prompt. A `*>*` ask rule didn't match, and
        # external_directory doesn't see the target. Accepted: backups and git.
        { action = "shell"; resource = "sudo *"; effect = "deny"; }
        # Outside the project: ask, except these. Other projects are readable;
        # editing them asks.
        { action = "external_directory"; resource = "*"; effect = "ask"; }
        { action = "external_directory"; resource = "~/ai-home/*"; effect = "allow"; }
        { action = "external_directory"; resource = "~/projects/*"; effect = "allow"; }
        { action = "external_directory"; resource = "/tmp/opencode/*"; effect = "allow"; }
        { action = "external_directory"; resource = "/nix/store/*"; effect = "allow"; }
        { action = "edit"; resource = "~/projects/*"; effect = "ask"; }
        # Credentials and state files (the default already asks for .env files).
        { action = "read"; resource = "~/.ssh/*"; effect = "ask"; }
        { action = "read"; resource = "~/.kube/*"; effect = "ask"; }
        { action = "read"; resource = "~/.config/agenix/*"; effect = "ask"; }
        { action = "read"; resource = "*.tfstate*"; effect = "ask"; }
        { action = "read"; resource = "*.tfvars"; effect = "ask"; }
      ];
      agents = {
        # Agent rules come after the global ones, so a broad rule here would
        # cancel them: an `edit * allow` would skip the cross-project ask, and a
        # `shell *` rule would replace the allowlist and the sudo deny. build
        # relies on the default (edits allowed) plus the global rules.
        build = {
          model = "litellm/general";
        };
        plan = {
          model = "litellm/strong";
          permissions = [
            { action = "edit"; resource = "*"; effect = "deny"; }
          ];
        };
        chat = {
          model = "litellm/general";
          permissions = [
            { action = "edit"; resource = "*"; effect = "deny"; }
            { action = "shell"; resource = "*"; effect = "deny"; }
          ];
        };
      };
      # AI Home skills, read live (no rebuild needed after editing them). Skills
      # also linked into ~/.claude/skills are found twice; same files, harmless.
      skills = [ "${config.home.homeDirectory}/ai-home/skills" ];
      # Default stays a local model (no cloud cost); switch with /models in the TUI.
      # Must be one of the role names LiteLLM exposes.
      model = "litellm/local";
    };

    programs.vscode = {
      enable = true;
      profiles.default = {
        enableUpdateCheck = false;
        enableExtensionUpdateCheck = false;
        # Only extensions actually in use — don't add ones to try out here.
        extensions = with pkgs.vscode-extensions; [
          hashicorp.terraform
        ];
      };
    };
  };
}
