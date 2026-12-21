{
  config,
  lib,
  pkgs,
  ...
}:

# ===== EVISTR → Desktop Voice-Note Pipeline =====
# Plug the EVISTR USB recorder in → a notification says how many recordings are
# new, with an Open button that launches the `voice-capture` TUI (also in the
# launcher). In the app you preview recordings and choose which to transcribe;
# nothing is copied or transcribed on plug-in.
#
# Queuing copies a recording into the worker's inbox and starts the
# voice-capture-worker user unit: whisper (GPU, CPU fallback) → glossary/alias
# correction → LiteLLM triage → a markdown note in the Obsidian vault inbox.
# Recordings over 20 min are held unless you confirm them in the app.
#
# The recorder names files with the capture time (YYYYMMDDHHMMSS.WAV), which is
# reformatted to the YYYY-MM-DD-HHmmss basename process.py expects — so
# `created` is exact (as long as the recorder's clock is). Filed or discarded
# recordings are deleted off the device, except the newest, which stays as a
# keep-warm anchor. Runbook: docs/voice-capture.md.

let
  user = "michael";
  stateDir = "/var/lib/voice-capture";
  vaultInbox = "/home/michael/Documents/notes/Alpha/01_inbox";
  modelName = "large-v3-turbo"; # GPU makes the big model practical (top quality)
  modelFile = "${stateDir}/models/ggml-${modelName}.bin";

  # LiteLLM key: reuse the existing bare-key secret opencode already uses.
  litellmKeyFile = "/home/${user}/.config/agenix/opencode-env";

  # GPU-accelerated whisper.cpp (desktop already builds CUDA for llama.cpp).
  whisperCuda = pkgs.whisper-cpp.override { cudaSupport = true; };

  # The recorders the app can pick from (and the worker tidies after a run).
  # The recording folder is mount/dir; uuid must match fileSystems below.
  recorders = [
    {
      name = "EVISTR";
      uuid = "0000-006F";
      mount = "/mnt/evistr";
      dir = "RECORD";
    }
  ];

  # Engine + app side by side, so app.py imports process.py from its own dir.
  src = pkgs.runCommand "voice-capture-src" { } ''
    mkdir -p $out
    cp ${./voice-capture/process.py} $out/process.py
    cp ${./voice-capture/app.py} $out/app.py
  '';

  # Shared by the worker and the app, so both see the same paths and limits.
  commonEnv = {
    CAPTURE_DIR = stateDir;
    VAULT_INBOX = vaultInbox;
    # Compressed audio kept + embedded in the vault (no separate raw archive).
    # 99_ prefix sorts the folder to the bottom of the vault file list.
    ATTACHMENTS_DIR = "${builtins.dirOf vaultInbox}/99_attachments";
    AUDIO_LINK_PREFIX = "99_attachments";
    MAX_DURATION_SEC = "1200"; # 20 min; longer goes to held/ unless confirmed in the app
    CAPTURE_TZ = "America/Chicago";
    RECORDERS = builtins.toJSON recorders;
  };

  workerEnv = commonEnv // {
    WHISPER_MODEL_FILE = modelFile;
    WHISPER_LANGUAGE = "en";
    GLOSSARY_FILE = "${stateDir}/glossary.txt";
    ALIASES_FILE = "${stateDir}/aliases.txt";
    PROJECTS_FILE = "${stateDir}/projects.txt";
    LITELLM_BASE_URL = "https://llm.handmc.net/v1";
    LITELLM_API_KEY_FILE = litellmKeyFile;
    TRIAGE_MODEL = "general"; # LiteLLM role (everyday cloud model); keeps triage off the local GPU
  };

  appEnv = commonEnv // {
    LLAMA_URL = "http://127.0.0.1:${toString config.services.llama-cpp.settings.port}"; # GPU line + "free GPU"
  };

  # Seed the editable glossary/alias/project files and fetch the whisper model
  # if missing. Runs before every worker start (guarded, so cheap).
  prepare = pkgs.writeShellApplication {
    name = "voice-capture-prepare";
    runtimeInputs = [
      pkgs.curl
      pkgs.coreutils
    ];
    text = ''
      mkdir -p "${stateDir}/models" "${stateDir}/state" "${stateDir}/inbox" "${stateDir}/held"
      # Seed editable copies only if absent (runtime edits survive redeploys).
      [ -f "${stateDir}/glossary.txt" ] || cp ${./voice-capture/glossary.txt} "${stateDir}/glossary.txt"
      [ -f "${stateDir}/aliases.txt" ]  || cp ${./voice-capture/aliases.txt}  "${stateDir}/aliases.txt"
      [ -f "${stateDir}/projects.txt" ] || cp ${./voice-capture/projects.txt} "${stateDir}/projects.txt"
      chmod u+w "${stateDir}/glossary.txt" "${stateDir}/aliases.txt" "${stateDir}/projects.txt" || true
      if [ ! -s "${modelFile}" ]; then
        echo "Fetching whisper model ${modelName} (~1.6 GB, one time)..."
        curl -L --fail -o "${modelFile}.tmp" \
          "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-${modelName}.bin"
        mv "${modelFile}.tmp" "${modelFile}"
      fi
    '';
  };

  # The TUI. mpv plays previews; xdg-open hands obsidian:// links to Obsidian.
  app = pkgs.writeShellApplication {
    name = "voice-capture";
    runtimeInputs = [
      pkgs.mpv
      pkgs.ffmpeg
      pkgs.xdg-utils
    ];
    text = ''
      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg v}") appEnv
      )}
      exec ${pkgs.python3.withPackages (ps: [ ps.textual ])}/bin/python3 ${src}/app.py "$@"
    '';
  };

  appDesktopItem = pkgs.makeDesktopItem {
    name = "voice-capture";
    desktopName = "Voice Capture";
    comment = "Preview EVISTR recordings and choose which to transcribe";
    exec = "kitty --class voice-capture -e voice-capture";
    icon = "audio-input-microphone";
    categories = [
      "AudioVideo"
      "Utility"
    ];
  };

  # Plug-in notification: count recordings not yet filed or discarded, offer
  # to open the app. Copies and transcribes nothing.
  notify = pkgs.writeShellApplication {
    name = "voice-capture-notify";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.libnotify
      pkgs.systemd
      pkgs.kitty # user units get a minimal PATH; systemd-run resolves kitty from ours
    ];
    text = ''
      # Touching the automount path mounts it; retry to absorb the
      # udev→device-ready race.
      REC="/mnt/evistr/RECORD"
      for _ in $(seq 1 20); do
        [ -d "$REC" ] && break
        sleep 1
      done
      [ -d "$REC" ] || exit 0

      handled="$(cat "${stateDir}/state/processed" "${stateDir}/state/discarded" 2>/dev/null || true)"
      new=0
      for f in "$REC"/*; do
        name="''${f##*/}"; stem="''${name%.*}"; ext="''${name##*.}"
        [[ "''${ext,,}" == wav && "$stem" =~ ^[0-9]{14}$ ]] || continue
        base="''${stem:0:4}-''${stem:4:2}-''${stem:6:2}-''${stem:8:6}"
        grep -qxF "$base" <<<"$handled" || new=$((new + 1))
      done

      action="$(notify-send --app-name=voice-capture --icon=audio-input-microphone \
        --action=open=Open --wait \
        "EVISTR connected" "$new new recording(s)")" || true
      if [ "$action" = open ]; then
        # Own transient unit, so the app outlives this oneshot.
        systemd-run --user --collect --unit="voice-capture-app-$(date +%s)" \
          kitty --class voice-capture -e ${app}/bin/voice-capture
      fi
    '';
  };
in
{
  environment.systemPackages = [
    app
    appDesktopItem
  ];

  # Owned by michael: the worker and the app both run as him.
  systemd.tmpfiles.rules = [ "d ${stateDir} 0755 ${user} users -" ];

  # The job runner: drains ${stateDir}/inbox, oldest first. Started (and
  # stopped, to cancel) by the app; systemd never runs two at once.
  systemd.user.services.voice-capture-worker = {
    description = "Transcribe queued voice recordings into Obsidian notes";
    unitConfig.ConditionUser = user;
    path = [
      whisperCuda
      pkgs.ffmpeg
      pkgs.coreutils
    ];
    environment = workerEnv;
    serviceConfig = {
      Type = "oneshot";
      ExecStartPre = "${prepare}/bin/voice-capture-prepare";
      ExecStart = "${pkgs.python3}/bin/python3 ${src}/process.py";
    };
  };

  systemd.user.services.voice-capture-notify = {
    description = "Notify that the EVISTR recorder is connected";
    unitConfig.ConditionUser = user;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${notify}/bin/voice-capture-notify";
    };
  };

  # On-demand mount of the EVISTR (vfat), so nothing depends on a desktop
  # auto-mount agent (there is none in the niri session). systemd mounts it
  # when /mnt/evistr is accessed and unmounts after 5 min idle. vfat has no
  # unix perms, so uid/gid set ownership to michael → the app and worker can
  # read and delete recordings. UUID avoids label-space escaping.
  fileSystems."/mnt/evistr" = {
    device = "/dev/disk/by-uuid/0000-006F";
    fsType = "vfat";
    options = [
      "noauto"
      "nofail"
      "x-systemd.automount"
      "x-systemd.idle-timeout=300" # stay mounted 5 min after activity so it stays visible in Nautilus
      "x-systemd.device-timeout=5s"
      "uid=1000"
      "gid=100"
      "x-gvfs-show" # show it in Nautilus again (fstab mounts are hidden by default)
      "x-gvfs-name=EVISTR"
    ];
  };

  # When the EVISTR (USB 20d6:1101) partition appears, the logged-in user's
  # systemd starts the notification (SYSTEMD_USER_WANTS → user manager).
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="block", ENV{DEVTYPE}=="partition", ENV{ID_VENDOR_ID}=="20d6", ENV{ID_MODEL_ID}=="1101", TAG+="systemd", ENV{SYSTEMD_USER_WANTS}+="voice-capture-notify.service"
  '';
}
