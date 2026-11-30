# Local LLM: managing models

The desktop runs llama.cpp's `llama-server` in router mode on
`http://localhost:8080` (OpenAI-compatible API under `/v1`, web UI at `/`).
It serves **every `.gguf` file** in `/var/lib/llama-cpp/models` under its file
name without `.gguf`, e.g. `Qwen3.8-27B-UD-Q4_K_M`.

Clients never ask for a file. Everything goes through LiteLLM (app01,
`llm.handmc.net`), which maps three **roles** onto those files:

| Role | Purpose |
|---|---|
| `local-smart` | Best local quality; opencode's default |
| `local-fast` | Quick answers (small-active MoE) |
| `local-test` | Scratch slot for trying models |

Which file each role uses is set in **LiteLLM's UI**, not in this repo:
`https://llm.handmc.net/ui` → Models → the role → model `openai/<file name>`.
It applies immediately. The full role list (cloud roles too) and how to edit
them: `~/nix-fleet/LLM-ROLES.md`.

Only one model is in VRAM at a time (`models-max = 1`). Asking for a model
other than the loaded one unloads it and loads the new one, which takes about
10–20s.

The server has no API key, so the firewall only lets app01 reach port 8080.
`localhost` always works, so the web UI and the `curl` commands below still
work on the desktop itself.

## Where model files live

`/var/lib/llama-cpp/models/`, owned by root. The service runs with
`ProtectHome`, so it can't read anything in `/home`. Every `.gguf` there is
listed as a model automatically; MTP draft heads (`mtp-*.gguf`) are not.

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
2. Move it in. llama-server only scans the folder at startup, so restart it:
   ```sh
   sudo mv ~/Downloads/llm-models/<file>.gguf /var/lib/llama-cpp/models/
   sudo systemctl restart llama-cpp
   curl -s localhost:8080/v1/models | jq -r '.data[].id'   # should list <file>
   ```
3. Point `local-test` at it in the LiteLLM UI: model `openai/<file>`.
4. Use it: pick `local-test` in opencode (`/models` → `litellm/local-test`),
   Open WebUI or Hermes. Or test the file directly in the llama.cpp web UI at
   `http://localhost:8080`.

A model with no section in `features/local-llm.nix` runs on the global
settings from `hosts/nixos-desktop/hardware.nix`, without MTP and with
llama.cpp's default sampling. That's fine for a first look.

## Promote a model to smart or fast

1. If it needs settings (MTP, the model card's sampling values, a smaller
   context), add a section to `features/local-llm.nix` named exactly like the
   file (see below) and `nixos-rebuild switch`.
2. In the LiteLLM UI, point `local-smart` or `local-fast` at
   `openai/<file name>`.

Nothing else changes: opencode, Open WebUI and Hermes all ask for the role.

## Per-model settings

Sections in the `modelsPreset` of `features/local-llm.nix` add settings to one
model. A section named exactly like a model's file name (without `.gguf`)
merges into that model, so it's still listed once. Any `llama-server` long
flag (minus the `--`) works there and overrides the global settings in
`hardware.nix`. Example: `ctx-size = 32768` for a model too big to fit the
full context.

**MTP (speculative decoding):** official Qwen releases ship a small MTP "draft
head" as a separate `mtp-*.gguf` file in the same repo. With it, generation
runs about 2–3× faster: Qwen3.8-27B went from 47 to 111 tok/s. Put the mtp file
next to the model and add to the model's section:

```ini
spec-type = draft-mtp
spec-draft-model = ${modelsDir}/mtp-<model>-Q4_0.gguf
```

Fine-tunes and merges usually have no MTP head, so leave MTP off for those.

**Sampling:** copy the sampling values from the model card (the "thinking
mode" set for Qwen) into its section: `temp`, `top-p`, `top-k`, `min-p`,
`presence-penalty`. They follow the model, so whichever role points at it gets
them. They're defaults only; a client that sends its own values wins.
llama.cpp's built-in defaults (top-k 40, min-p 0.05) are not what Qwen
recommends.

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

Point any role that uses it somewhere else in the LiteLLM UI first, remove its
section from `local-llm.nix` if it has one, then
`sudo rm /var/lib/llama-cpp/models/<file>.gguf` and
`sudo systemctl restart llama-cpp`.
