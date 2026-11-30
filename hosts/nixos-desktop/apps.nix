{
  pkgs,
  pkgs-stable,
  ...
}:

# This machine's user apps and their settings (home-manager).
{
  # Function form: `config` here is home-manager's (secret paths, home dir).
  home-manager.users.michael = { config, ... }: {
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
      pkgs-stable.discord # Use stable to avoid Electron build issues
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

      # AI
      # unstable, not stable: 26.05 froze lmstudio at 0.4.15; unstable tracks
      # upstream releases. Swapped 2026-10-11.
      lmstudio

      # Utilities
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
      # touches this file. Role guide: ~/nix-fleet/LLM-ROLES.md.
      agent = {
        build = {
          model = "litellm/code";
          permission = {
            edit = "allow";
            bash = "allow";
          };
        };
        plan = {
          model = "litellm/reason";
          permission = {
            edit = "deny";
            bash = "ask";
          };
        };
        chat = {
          model = "litellm/chat";
          permission = {
            edit = "deny";
            bash = "deny";
          };
        };
      };
      # Default stays a local model (no cloud cost); switch with /models in the TUI.
      # Must be one of the role names LiteLLM exposes.
      model = "litellm/local-smart";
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
