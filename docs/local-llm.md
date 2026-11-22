# Local LLM: managing models

The desktop runs llama.cpp's `llama-server` in router mode on
`http://localhost:8080` (OpenAI-compatible API under `/v1`, web UI at `/`).
Clients never ask for a model file. They ask for one of three **role names**
declared in `features/local-llm.nix`:

| Role | Purpose | Changes how |
|---|---|---|
| `local-smart` | Best quality; opencode's default | Edit `local-llm.nix` + rebuild |
| `local-fast` | Quick answers (small-active MoE) | Edit `local-llm.nix` + rebuild |
| `local-test` | Scratch slot for trying models | Repoint a symlink, no rebuild |

Only one model is in VRAM at a time (`models-max = 1`). Asking for a different
role unloads the current one and loads the new one, which takes about 10–20s.

Who uses what: **everything goes through LiteLLM** (app01, `llm.handmc.net`).
`~/nix-fleet/hosts/app01/configuration.nix` maps `local-smart-<model>`,
`local-fast-<model>` and `local-test` onto the roles, and opencode, Open WebUI
and Hermes (hosted on app01, Telegram) all use those names. opencode's default
is set in `hosts/nixos-desktop/apps.nix` → `litellm/local-smart-<model>`.

The server has no API key, so the firewall only lets app01 reach port 8080.
`localhost` always works, so the web UI and the `curl` commands below still
work on the desktop itself.

## Where model files live

`/var/lib/llama-cpp/models/`, owned by root. The service runs with
`ProtectHome`, so it can't read anything in `/home`. A file there is ignored
until a role points at it.

**VRAM budget (RTX 4090, 24 GB):** keep the weights file at about 19 GB or less
to keep the 128k context. For reference, Qwen3.8-27B Q4_K_M (16.6 GB) plus its
MTP head uses about 21.4 GB in total.

## Try a new model (no rebuild)

1. Download into a fresh folder in your home directory. Pick the official
   upload (`ggml-org`, `unsloth`, `bartowski`), Q4_K_M or IQ4_XS for 24–35B
   models. Uncensored, "abliterated" and merged variants are usually worse at
   tool calling.
   ```sh
   mkdir -p ~/Downloads/llm-models && cd ~/Downloads/llm-models
   curl -fL -C - -O https://huggingface.co/<org>/<repo>/resolve/main/<file>.gguf
   ```
   To check the file: the expected sha256 is the `lfs.oid` from
   `curl -s https://huggingface.co/api/models/<org>/<repo>/tree/main | jq`.
   Compare it with `sha256sum <file>.gguf`.
2. Move it in and point `local-test` at it:
   ```sh
   sudo mv ~/Downloads/llm-models/<file>.gguf /var/lib/llama-cpp/models/
   sudo ln -sfn <file>.gguf /var/lib/llama-cpp/models/local-test.gguf
   ```
3. If `local-test` is currently loaded, unload it so the next request picks up
   the new file:
   ```sh
   curl -X POST localhost:8080/models/unload -H 'Content-Type: application/json' -d '{"model":"local-test"}'
   ```
4. Use it: pick `local-test` in opencode (`/models` → `litellm/local-test`),
   Open WebUI, or the llama.cpp web UI at `http://localhost:8080`.

`local-test` has no per-model settings. It runs with the defaults from
`hosts/nixos-desktop/hardware.nix` and without MTP.

## Promote a model to smart or fast

1. In `features/local-llm.nix`, change the `model =` path in the role's
   section, and `nixos-rebuild switch`.
2. In `~/nix-fleet/hosts/app01/configuration.nix`, rename the LiteLLM
   `model_name` suffix (e.g. `local-smart-qwen3.8-27b` → `local-smart-<new>`).
   Leave `model: openai/local-smart` alone. Then `colmena apply --on app01`.
3. If you renamed the `local-smart` alias, update `model =` in
   `hosts/nixos-desktop/apps.nix` (opencode's default) as well.

## MTP (speculative decoding)

Official Qwen releases ship a small MTP "draft head" as a separate
`mtp-*.gguf` file in the same repo. With it, generation runs about 2–3×
faster: `local-smart` went from 47 to 111 tok/s. To enable it for a role, put
the mtp file next to the model and add to that role's section:

```ini
spec-type = draft-mtp
spec-draft-model = ${modelsDir}/mtp-<model>-Q4_0.gguf
```

Fine-tunes and merges usually have no MTP head, so leave MTP off for those.

## Per-model settings

Any `llama-server` long flag (minus the `--`) can go in a role's section and
overrides the global settings in `hardware.nix`. Example: `ctx-size = 32768`
for a model too big to fit the full context.

**Sampling:** when you add a model, copy the sampling values from its model
card (the "thinking mode" set for Qwen) into its section: `temp`, `top-p`,
`top-k`, `min-p`, `presence-penalty`. They're defaults only; a client that sends
its own values wins. llama.cpp's built-in defaults (top-k 40, min-p 0.05) are
not what Qwen recommends.

**Output cap:** `n-predict = 32768` in `local-llm.nix` limits any request that
doesn't set `max_tokens`. Without it (llama.cpp's default is unlimited), a model
stuck in a loop holds the single slot until the context fills, and every other
request queues behind it.

## Check it's working

```sh
curl -s localhost:8080/v1/models | jq -r '.data[] | "\(.id)\t\(.status.value)"'
nvidia-smi --query-gpu=memory.used,memory.total --format=csv
journalctl -u llama-cpp -b | grep -E 'draft acceptance|out of memory|failed'
```

Each response's `timings` field reports `predicted_per_second` (generation
speed) and, with MTP on, `draft_n` / `draft_n_accepted`.

## Remove a model

Point every role and the `local-test` symlink somewhere else first, then
`sudo rm /var/lib/llama-cpp/models/<file>.gguf`. The router logs an error when
a role's file is missing, but keeps running.
