{ config, pkgs, ... }:

let
  modelsDir = "/var/lib/llama-cpp/models";

  # The only remote client: every harness reaches these models through the
  # fleet LiteLLM gateway on app01 (llm.handmc.net), never this port directly.
  litellmHost = "172.30.20.105"; # app01

  # Which model each role uses (local-smart / local-fast / local-test) is NOT
  # set here: the roles live in LiteLLM's database and are repointed in its UI
  # (https://llm.handmc.net/ui -> Models), pointing at the model names below.
  # This file only decides which models exist and how each one runs.
  #
  # Model names: every .gguf in modelsDir is served under its file name minus
  # .gguf (models-dir below), so dropping a file in is enough to try it. MTP
  # draft heads (mtp-*.gguf) are not listed as models.
  #
  # The sections below only add per-model settings. A section named exactly
  # like a file's model name merges into that model (verified on llama.cpp
  # 1.1.0), so there is still one entry per model. A model with no section runs
  # on the global settings in hardware.nix and llama.cpp's sampling defaults.
  #
  # Sampling values are each model card's recommended set for thinking mode
  # (Qwen's default). They follow the model, so a role repointed in LiteLLM
  # picks up the right ones. They're only defaults: a client that sends its own
  # temperature etc. overrides them. Thinking off wants different values
  # (temp 0.7, top-p 0.8, presence-penalty 1.5): the client has to send those,
  # since the server can't tell which mode a request uses.
  # Runbook: docs/local-llm.md.
  modelsPreset = pkgs.writeText "llama-cpp-models-preset.ini" ''
    # Official Qwen ships an MTP draft head (separate mtp-*.gguf in the
    # unsloth repo) → speculative decoding, about 2.3x faster decode here.
    # Fine-tunes/merges usually lack one, so MTP stays per-model.
    [Qwen3.8-27B-UD-Q4_K_M]
    model = ${modelsDir}/Qwen3.8-27B-UD-Q4_K_M.gguf
    spec-type = draft-mtp
    spec-draft-model = ${modelsDir}/mtp-Qwen3.8-27B-Q4_0.gguf
    temp = 1.0
    top-p = 0.95
    top-k = 20
    min-p = 0.0
    presence-penalty = 0.0

    # Qwen3.6's card adds presence-penalty 1.5 for general tasks (0.0 and
    # temp 0.6 for precise coding).
    [Qwen3.6-35B-A3B-UD-IQ4_XS]
    model = ${modelsDir}/Qwen3.6-35B-A3B-UD-IQ4_XS.gguf
    temp = 1.0
    top-p = 0.95
    top-k = 20
    min-p = 0.0
    presence-penalty = 1.5
  '';
in
{
  # Local LLM server (llama.cpp llama-server, router mode).
  # OpenAI-compatible API at http://localhost:8080/v1 (+ built-in web UI on
  # the same port). Router mode serves every model in modelsDir behind one
  # endpoint, loading/unloading on demand — requests pick one via the "model"
  # field.
  #
  # The systemd unit runs with ProtectHome, so models CANNOT live in /home:
  # move .gguf files into /var/lib/llama-cpp/models (sudo mv).
  #
  # GPU build + capacity tuning (n-gpu-layers, ctx-size) are hardware-specific
  # → hosts/<name>/hardware.nix.
  services.llama-cpp = {
    enable = true;
    openFirewall = false; # opened to LiteLLM only, below
    settings = {
      models-dir = modelsDir;
      models-preset = modelsPreset;
      host = "0.0.0.0";
      jinja = true; # use the model's own chat template — required for tool calling (agents)
      # No webui-mcp-proxy: it only gave the built-in web UI MCP tools, and since
      # llama.cpp 1.1 the server refuses to start with it on a non-loopback host
      # without --api-key. Every real client goes through LiteLLM and never used it.
      models-max = 1; # single GPU: only one model fits, so evict the current one before loading the next (avoids OOM on swap)
      # Default output cap for requests that don't send max_tokens (Open WebUI
      # doesn't). llama.cpp's default is unlimited, and with one slot a model
      # stuck in a loop holds the GPU until the context fills (~30 min at 128k).
      # 32768 is what Qwen's own coding evals use; a client asking for more
      # still gets it.
      n-predict = 32768;
    };
  };

  # The server has no API key, so the port is reachable only from LiteLLM
  # (plus localhost, which the firewall never filters). nixos-fw is flushed
  # and rebuilt on every firewall reload, so -A never stacks duplicates.
  networking.firewall.extraCommands = ''
    iptables -A nixos-fw -p tcp -s ${litellmHost} --dport ${toString config.services.llama-cpp.settings.port} -j nixos-fw-accept
  '';
}
