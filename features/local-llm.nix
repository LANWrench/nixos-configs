{ config, pkgs, ... }:

let
  modelsDir = "/var/lib/llama-cpp/models";

  # The only remote client: every harness reaches these models through the
  # fleet LiteLLM gateway on app01 (llm.handmc.net), never this port directly.
  litellmHost = "172.30.20.105"; # app01

  # The models the router serves, under stable role names. Clients (LiteLLM on
  # app01) ask for the role, never a filename — so swapping the model behind a
  # role is a one-line change here and nothing else moves.
  # Each section is also where per-model overrides go (spec-type, ctx-size…).
  #
  # local-test is a fixed slot pointing at a symlink, for trying models out
  # without a rebuild:
  #   sudo ln -sfn <some-model>.gguf /var/lib/llama-cpp/models/local-test.gguf
  # then request model "local-test" (the router loads the file at that moment;
  # unload it first in the web UI if it's already loaded). A model that proves
  # itself graduates to smart/fast here. Runbook: docs/local-llm.md.
  #
  # Sampling values are each model card's recommended set for thinking mode
  # (Qwen's default). They're only defaults: a client that sends its own
  # temperature etc. overrides them. Thinking off wants different values
  # (temp 0.7, top-p 0.8, presence-penalty 1.5) — the client has to send those,
  # since the server can't tell which mode a request uses.
  modelsPreset = pkgs.writeText "llama-cpp-models-preset.ini" ''
    # Official Qwen ships an MTP draft head (separate mtp-*.gguf in the
    # unsloth repo) → speculative decoding for a big decode speedup.
    # Fine-tunes/merges usually lack one, so MTP stays per-model.
    [local-smart]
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
    [local-fast]
    model = ${modelsDir}/Qwen3.6-35B-A3B-UD-IQ4_XS.gguf
    temp = 1.0
    top-p = 0.95
    top-k = 20
    min-p = 0.0
    presence-penalty = 1.5

    [local-test]
    model = ${modelsDir}/local-test.gguf
  '';
in
{
  # Local LLM server (llama.cpp llama-server, router mode).
  # OpenAI-compatible API at http://localhost:8080/v1 (+ built-in web UI on
  # the same port). Router mode serves the models declared in `modelsPreset`
  # behind one endpoint, loading/unloading on demand — requests pick one via
  # the "model" field.
  #
  # The systemd unit runs with ProtectHome, so models CANNOT live in /home:
  # drop .gguf files into /var/lib/llama-cpp/models (sudo cp). A file there
  # isn't served until a preset section points at it (or local-test does).
  #
  # GPU build + capacity tuning (n-gpu-layers, ctx-size) are hardware-specific
  # → hosts/<name>/hardware.nix.
  services.llama-cpp = {
    enable = true;
    openFirewall = false; # opened to LiteLLM only, below
    settings = {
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
