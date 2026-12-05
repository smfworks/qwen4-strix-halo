<p align="center">
  <img src="assets/hero.png" alt="QWEN4 35B-A3B on AMD Strix Halo: a glowing APU die above a rain-slick cyberpunk city" width="100%">
</p>

# Qwen4-35B-A3B on AMD Strix Halo

**A complete, tested recipe for running Qwen4-35B-A3B at Q8 (Unsloth `UD-Q8_K_XL`) on an AMD Ryzen AI Max+ 395 with llama.cpp on ROCm: 262K context, vision, multi-token prediction, a thermal guard, boot-time systemd service, and a drop-in config that makes it the primary model for [Hermes Agent](https://github.com/NousResearch/hermes-agent).**

Everything here was run on a real machine (an ASUS ROG Flow Z13 with a Ryzen AI Max+ 395, Radeon 8060S `gfx1151`, 128 GB of RAM, Arch-based Omarchy). The scripts are the ones that run the live server. The numbers are measured, and the caveats are written down, not hidden. Humans can follow the Quick start. Coding agents can follow [`AGENTS.md`](AGENTS.md), which is written as a step-by-step runbook with a check after every step.

> **Point your agent at this repo.** Tell it: *"Follow `AGENTS.md` in `https://github.com/smfworks/qwen4-strix-halo` to stand up Qwen4-35B-A3B on this machine, and report back what each step's check printed."*

## At a glance

| | |
|---|---|
| Model | [`unsloth/Qwen4-35B-A3B-GGUF`](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF) `UD-Q8_K_XL` (2 shards, 58 GiB) + `mmproj-BF16.gguf` (vision) |
| Runtime | Unsloth's pre-built llama.cpp ROCm bundle, release `b12966-mix-e49c75f`, asset `linux-x64-rocm-gfx1151` (llama.cpp build 12966) |
| Context | 262,144 tokens (the model's native limit is 1,048,576), `--parallel 2 --kv-unified` |
| Speed | decode **30-42 tok/s**, prefill **about 850 tok/s** on long prompts (27K tokens) |
| Accelerators | flash attention, MTP speculative decoding (draft depth 2, roughly 60-70% of drafted tokens accepted) |
| Features | OpenAI-compatible API, tool calling, vision, thinking on by default |
| Safety | thermal guard stops the server at 85 C GPU edge temperature or below 12.4 GB available RAM |
| Peak temperature | 82 C under 8 minutes of sustained heavy load |
| RAM headroom | at least 59.8 GiB available during the load test (GTT in use about 48 GiB at idle with the model loaded) |
| Service | systemd user units, enabled at boot (with linger), port 8080 |
| Hermes | custom OpenAI-compatible provider `qwen4-llama`, reasoning override `high`, one delegate helper at a time, hosted model as fallback |

## Why this route

- **Why Q8.** The goal was the highest-quality answers the box can hold. In Unsloth's published quant table for this model, `UD-Q8_K_XL` has the lowest mean KL divergence (0.0171, against 0.0247 for `UD-Q6_K_XL` and 0.0259 for `UD-Q6_K`) and the highest top-1 agreement with the BF16 model (95.49%). The MTP head stays in BF16. On a 128 GB machine the 58 GiB file fits with room to spare. Their benchmark accuracy column is a near-tie between the big quants, so treat "Q8 is better" as "Q8 is closest to the original", not as a guaranteed score gain.
- **Why llama.cpp, not Unsloth Desktop.** Unsloth supplies the quantised files (and a Desktop app that drives llama.cpp underneath). The runtime is llama.cpp. Using Unsloth's own pre-built llama.cpp bundle gives Qwen4 support, the MTP speculative decoder and a gfx1151 ROCm build with the HIP libraries included, in one download.
- **Why not AMD's loom runtime.** [AMD's launch blog](https://www.amd.com/en/blogs/2026/run-qwen4-35b-a3b-on-amd-ryzen-ai-max-agentic-and-pcs-radeon-gpus.html) benchmarks `hrx-loom` with a Q4_K_M build at 92 tok/s on Ryzen AI Max+ PRO 395. It is faster, but loom packages for Qwen4 were 4-bit only when this was set up, and 4-bit is the trade this recipe is avoiding. If you want speed over quality, see [`docs/LOOM-ALTERNATIVE.md`](docs/LOOM-ALTERNATIVE.md).
- **Why ROCm, not Vulkan.** Tested head to head on the same box: the Vulkan build (llama.cpp b13002) decoded at 26-36 tok/s against 35-42 on ROCm, prefilled a 27K prompt at 517 tok/s against 867, and ran hotter (81 C). Details in [`docs/BENCHMARKS.md`](docs/BENCHMARKS.md).

## Quick start

Needs a Strix Halo machine (Ryzen AI Max+ 395, `gfx1151`) with about 120 GB of RAM, 70 GB of free disk, systemd, and a Linux kernel with the `amdgpu` driver. Arch/Omarchy was used; other distributions should work the same way but were not tested.

```bash
# 0. Get the repo
git clone https://github.com/smfworks/qwen4-strix-halo.git && cd qwen4-strix-halo

# 1. Read-only preflight. Fix anything it marks FAIL before continuing.
scripts/check-host.sh

# 2. One-time kernel setting (GPU-visible memory), then reboot. Skip if check-host shows GTT >= 90 GiB.
#    Add to the kernel command line:  amdgpu.gttsize=98304 ttm.pages_limit=25165824

# 3. Install the runtime, fetch the model (58 GiB), install scripts and units, start the service
scripts/install-llama.sh
scripts/download-model.sh
scripts/install-services.sh --enable --start

# 4. Wait for it, then prove it works (about a minute)
until curl -fsS http://127.0.0.1:8080/health; do sleep 2; done
python3 scripts/smoke-test.py
```

The server is then an OpenAI-compatible endpoint at `http://127.0.0.1:8080/v1` (model name `Qwen4-35B-A3B`):

```bash
curl -s http://127.0.0.1:8080/v1/chat/completions -H 'Content-Type: application/json' -d '{
  "model": "Qwen4-35B-A3B",
  "messages": [{"role": "user", "content": "Say hello in five words."}],
  "max_tokens": 400
}'
```

Everything installs under `~/qwen4-llama` (override with `INSTALL_DIR`). Settings live in `~/qwen4-llama/serve.env`; see [`config/serve.env.example`](config/serve.env.example).

## How it fits together

```
 clients (Hermes, curl, IDE agents)
        |
        v   127.0.0.1:8080 (+ optional <TAILNET_IP>:8080)
     socat  ----------------------------------------------+
        |                                                 |
        v   127.0.0.1:8081                                |  systemd user unit: qwen4-llama.service
  llama-server (Unsloth b12966, ROCm gfx1151)             |  (enabled at boot, linger on)
   - UD-Q8_K_XL GGUF, mmap'd, engram table on CPU         |
   - mmproj-BF16 (vision)                                 |
   - 262,144-token unified KV, 2 slots, flash attention   |
   - MTP draft depth 2                                    |
        ^                                                 |
        | stops the unit at 85 C or <12.4 GB free RAM     |
  thermal-guard.sh  (qwen4-thermal-guard.service, PartOf the server unit)
```

llama-server binds loopback only. `socat` is the single front door, and the only place a tailnet or LAN address is added, so there is one thing to audit. At boot the tailnet address often appears after the service starts, so the tailnet listener waits (up to `TAILNET_WAIT_SECS`) for that address instead of failing quietly.

### The llama-server command, flag by flag

`scripts/run-server.sh --print-cmd` prints the exact command for your settings. The defaults are:

| Flag | Why |
|---|---|
| `--model .../UD-Q8_K_XL/...-00001-of-00002.gguf` | Shard 1 of 2. llama.cpp finds shard 2 itself. |
| `--mmproj mmproj-BF16.gguf` | Vision projector. |
| `--alias Qwen4-35B-A3B` | The model name clients send. |
| `--host 127.0.0.1 --port 8081` | Backend, loopback only; `socat` fronts it on 8080. |
| `--load-mode mmap --lazy-mode on -ot per_layer_token_embd=CPU` | Qwen4 carries a huge per-layer n-gram ("engram") embedding table. Keep it on the CPU side and read rows from disk on demand instead of holding it in GPU-visible memory. |
| `--n-gpu-layers all --flash-attn on` | Everything else on the GPU, with flash attention. |
| `--ctx-size 262144 --parallel 2 --kv-unified` | One KV pool of 262,144 tokens shared by two slots. Each slot reports the full 262,144; they compete for the same pool. |
| `--spec-type draft-mtp --spec-draft-n-max 2` | Multi-token prediction using the model's own MTP head. |
| `--temp 1.0 --top-p 0.95 --top-k 20 --min-p 0.0` | Qwen's recommended thinking-mode sampling. |
| `--cache-ram 4096 --metrics` | 4 GiB prompt cache in host RAM; Prometheus `/metrics`. |
| env `HSA_ENABLE_SDMA=0` | Kept from the original working setup (SDMA copy engines off). Not A/B tested. |

Thinking is on by default (the chat template decides). Turn it off per request with `"reasoning_effort": "off"` plus `"chat_template_kwargs": {"enable_thinking": false}`. Thinking tokens count toward `max_tokens`, so give reasoning requests plenty of room.

## Hermes Agent: make it the primary model

[`hermes/config.snippet.yaml`](hermes/config.snippet.yaml) is the exact configuration used. In short: a custom OpenAI-compatible provider `qwen4-llama` pointing at `http://127.0.0.1:8080/v1`, `context_length: 262144`, `agent.reasoning_overrides` set to `high` for this model (Qwen4's template rejects Hermes' default `medium`), `delegation.max_concurrent_children: 1`, and a hosted model as `fallback_providers`. Apply it to the default config and to every profile you want on the local model, then check:

```bash
hermes chat -Q --oneshot -q "Reply with exactly the single word: pong"   # prints: pong
journalctl --user -u qwen4-llama -n 20 --no-pager | grep 'prompt eval'      # shows the request landed on the local server
```

Verified with Hermes v0.23.6: a plain turn, and a turn that ran a terminal tool (both answered by Qwen4), with prefill of about 870 tok/s on Hermes' roughly 11K-token startup prompt. Hermes logs a harmless warning that the custom provider has "no resolvable api_key"; llama-server does not require one. Full steps, including a rollback habit, are in [`AGENTS.md`](AGENTS.md).

## Verification

| Check | How | Pass looks like |
|---|---|---|
| Host ready | `scripts/check-host.sh` | `RESULT: ready` |
| Runtime installed | `LD_LIBRARY_PATH=~/qwen4-llama/bin/us-rocm ~/qwen4-llama/bin/us-rocm/llama-server --version` | `version: ... (build 12966, commit 8c5da94e7)` |
| Model intact | `scripts/download-model.sh` (re-run any time) | `sha256 OK` for all three files |
| Server up | `curl http://127.0.0.1:8080/health` | `{"status":"ok"}` |
| Behaviour | `python3 scripts/smoke-test.py` | `ALL PASSED: chat, reasoning, needle, vision, tools` |
| Guard can read sensors | `scripts/thermal-guard.sh --once` | prints hwmon path, temperature, free RAM |
| Boot-time | `systemctl --user is-enabled qwen4-llama; loginctl show-user $USER -p Linger` | `enabled`, `Linger=yes` |
| Repo's own tests (no GPU needed) | `tests/run-all.sh` | `ALL CHECKS PASSED` |

## What was tested, and how

- Static: `bash -n` and `shellcheck` on every script, `py_compile` on the Python.
- GPU-free tests (`tests/`): `run-server.sh` against a fake llama-server (argument list, socat front end, tailnet listener, SIGTERM cleanup, error paths); the thermal guard against a fake hwmon and a throw-away systemd service (no trip at 84 C, trip at 85 C, memory-floor trip, bad input); the installer against temporary directories with fake `systemctl`.
- On the live machine, without disturbing the running service: `check-host.sh`, `thermal-guard.sh --once`, `install-llama.sh` into a scratch directory (checksum verified, and the extracted `llama-server` is byte-identical to the one in service), `download-model.sh` in the hf path, the curl path, curl resume and corruption detection, a full SHA-256 verification of the live model files, `smoke-test.py` against the running server, and a Hermes one-shot turn.
- Not run: a source build of llama.cpp, other GPUs, other distributions, an actual thermal trip of the live service, a Hermes failover to the hosted model, or a cold-boot test (the units are enabled with linger on, but the test machine has not been rebooted since).

## Honest caveats

- **Thermals run close to the limit.** Sustained load peaked at 82 C against an 85 C guard, on a thin convertible chassis. A longer or hotter session can trip the guard, which stops the model and leaves it stopped until you start it again. Another Strix Halo machine hit 85 C within about two minutes with a different runtime. Raise `LIMIT_C` only if you know your cooling.
- **Two slots share one KV cache.** `--parallel 2 --kv-unified` gives two concurrent requests, but they share one 262,144-token pool. Two very long requests at once will not both fit.
- **Failover is configured, not proven.** The Hermes fallback to a hosted model was verified in the settings, but I did not force the local server down mid-session to watch it switch.
- **4-bit loom is faster.** AMD's runtime with a Q4_K_M build runs roughly 70-90 tok/s decode on this class of chip. This recipe trades that speed for Q8 quality. Decode here is 30-42 tok/s.
- **No API authentication.** llama-server has no key set. Keep it on loopback or a private network such as a tailnet. Do not forward the port to the internet.
- **It runs a pre-built binary.** The installer pins the tarball's SHA-256. If you change `LLAMA_TAG`, the checksum comes from the GitHub release metadata, which is only as trustworthy as that release.
- **One test machine.** Everything is measured on one 128 GB ROG Flow Z13. A 64 GB machine cannot hold Q8; use a smaller `QUANT` (see `AGENTS.md`). That path was not tested.
- **`HSA_ENABLE_SDMA=0` is inherited, not proven necessary.**
- **Context is capped at 262,144** (the model supports 1,048,576). Longer was not tried.

## Repository layout

```
README.md                    this file
AGENTS.md                    step-by-step runbook for coding agents
assets/hero.png              hero graphic
config/serve.env.example     all settings, with defaults
scripts/check-host.sh        read-only preflight
scripts/install-llama.sh     download + verify + install Unsloth's llama.cpp ROCm bundle
scripts/download-model.sh    download + SHA-256 verify the GGUF files (hf or curl, resumable)
scripts/run-server.sh        llama-server + socat front end (what the service runs)
scripts/thermal-guard.sh     85 C / 12.4 GB guard (what the guard service runs)
scripts/install-services.sh  install scripts + systemd user units; optional enable/start
scripts/smoke-test.py        chat, reasoning, 27K needle, vision, tool call
systemd/*.service.in         unit templates
hermes/config.snippet.yaml   Hermes primary-model config
docs/BENCHMARKS.md           measurements and method
docs/LOOM-ALTERNATIVE.md     the faster 4-bit route
docs/TROUBLESHOOTING.md      symptoms and fixes
tests/                       GPU-free test suite (tests/run-all.sh)
```

## Credits

[Qwen](https://qwenlm.github.io/) for the model (Apache-2.0), [Unsloth](https://unsloth.ai) for the GGUF quantisations and the llama.cpp ROCm build, the [llama.cpp](https://github.com/ggml-org/llama.cpp) project, AMD for ROCm and the launch-day Qwen4 work, and [Hermes Agent](https://github.com/NousResearch/hermes-agent). This recipe is by [SMF Works](https://github.com/smfworks) and is MIT licensed; the model and the binaries it downloads keep their own licenses.
