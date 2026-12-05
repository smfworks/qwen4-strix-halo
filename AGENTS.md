# AGENTS.md: stand up Qwen4-35B-A3B (Q8) on an AMD Strix Halo machine

You are a coding agent. This file is a runbook: do the steps in order, run the check after each one, and stop at the first check that fails (see `docs/TROUBLESHOOTING.md`). Report what each check printed. Do not skip checks and do not claim success without the final report in step 10.

Target outcome: an OpenAI-compatible server for `Qwen4-35B-A3B` at `http://127.0.0.1:8080/v1`, running as a systemd *user* service that starts at boot, guarded by a thermal/memory watchdog, verified by a smoke test, and (optionally) set as Hermes Agent's primary model.

## Ground rules

- **Ask the human before:** rebooting; editing the kernel command line or bootloader; running anything with `sudo`; stopping or replacing another service that uses the GPU; starting the model when less than 70 GB of RAM is available; changing `LIMIT_C` above 85; exposing the port beyond loopback and a private network.
- **Never:** disable or remove the thermal guard; bind the server to `0.0.0.0` or forward its port to the internet (it has no authentication); write tokens, keys or private addresses into files you commit; run the model on a machine that is not Strix Halo `gfx1151` without telling the human (see step 0).
- Prefer `scripts/` over hand-typed commands. Every script is idempotent: if a step is interrupted, re-run it.
- Time and disk: the model download is 58 GiB, plus 0.9 GB for the vision projector and about 0.2 GB for the runtime. Allow 70 GiB free.
- Placeholders in this repo look like `<TAILNET_IP>`. Substitute your own values; never leave a placeholder in a real config.

## Step 0: preflight (read-only)

```bash
git clone https://github.com/smfworks/qwen4-strix-halo.git && cd qwen4-strix-halo
scripts/check-host.sh
```

Expected: every line `PASS`, last line `RESULT: ready`.

| Output | Meaning and action |
|---|---|
| `FAIL GPU gfx_target_version is N` | Not Strix Halo (`110501`). This recipe's runtime bundle is gfx1151 only. Stop and ask the human. Other GPUs need a different `LLAMA_ARCH` (see `scripts/install-llama.sh --help`), and the numbers here will not apply. |
| `WARN RAM: 64-119 GiB` | Q8 (58 GiB) is too tight. Choose a smaller quant (table below) and tell the human. |
| `WARN GTT is only N GiB` | Do step 1. |
| `FAIL missing tool: X` | Install it (`sudo pacman -S socat` on Arch/Omarchy; `sudo apt install socat` on Debian/Ubuntu), after asking the human. |
| `FAIL /dev/kfd is not accessible` | Add the user to the `video` and `render` groups (ask), then log out and in. |

Quant choice by memory (sizes from Unsloth's table; only `UD-Q8_K_XL` was tested for this recipe):

| RAM | `QUANT` | Download |
|---|---|---|
| about 120 GiB or more | `UD-Q8_K_XL` (default, tested) | 62.3 GB |
| 64 GiB | `UD-Q6_K_XL` or `UD-Q4_K_XL` (untested here) | 52.2 / 36.2 GB |
| 32 GiB | `UD-IQ4_XS` (untested here) | 32.0 GB |

Set it with `export QUANT=...` for steps 4 and 5 and in `serve.env`. Reduce `CTX` too if memory is tight.

## Step 1: GPU-visible memory (one-time, needs a reboot)

Strix Halo shares system RAM with the GPU through GTT. The default limit is too small for a 58 GiB model. The tested setting adds these to the kernel command line:

```
amdgpu.gttsize=98304 ttm.pages_limit=25165824
```

(98304 MiB = 96 GiB; 25165824 pages of 4 KiB = 96 GiB.) Skip this step if `check-host.sh` already printed `PASS GTT ... 96 GiB`. Otherwise ask the human, edit the bootloader entry for their distribution (for example the `options` line of the systemd-boot entry on Omarchy, or `GRUB_CMDLINE_LINUX_DEFAULT` for GRUB), regenerate if needed, and reboot with their approval.

Check: after reboot, `scripts/check-host.sh` shows `PASS GTT (GPU-visible system memory): 96 GiB`.

## Step 2: tools

Needed: `curl`, `tar`, `sha256sum`, `python3` (3.9+), `socat`, systemd with a user manager. Optional: `hf` (faster downloads; `pipx install huggingface_hub` or `pip install -U "huggingface_hub[cli]"`) and `shellcheck` (only for development). You do not need to install ROCm: the runtime bundle ships its own HIP libraries.

Check: `scripts/check-host.sh` has no `FAIL` lines.

## Step 3: install the runtime

```bash
scripts/install-llama.sh
```

It downloads `app-b12966-mix-e49c75f-linux-x64-rocm-gfx1151.tar.gz` from the `unslothai/llama.cpp` release, verifies SHA-256 `99994d0cd0ee0e79bc5e08a554400201d3970dafa4cbe82e940bbbf88207fee5`, extracts to `~/qwen4-llama/bin/us-rocm`, and runs `llama-server --version`.

Check: output ends with `version: 1.1.0-dev (build 12966, commit 8c5da94e7)`. Re-running prints `already installed`.

If you must build llama.cpp from source instead, that path is untested here: use the `unslothai/llama.cpp` tag `b12966-mix-e49c75f` with `-DGGML_HIP=ON -DAMDGPU_TARGETS=gfx1151`, install the result into `BIN_DIR`, and tell the human it is untested.

## Step 4: download and verify the model

```bash
scripts/download-model.sh
```

Pinned to Hugging Face revision `85a51187d937d87d799be9a10fa30732ee31432c`. It lists the files via the Hugging Face API, downloads what is missing (resumable), and verifies every file's SHA-256 against the hash Hugging Face publishes.

Check: three lines `sha256 OK:` (shard 1 of 2, shard 2 of 2, `mmproj-BF16.gguf`) and `done:`. A mismatch message means delete that file and re-run.

## Step 5: install scripts and services

First look at what the server will run, without starting anything:

```bash
scripts/run-server.sh --print-cmd
```

Check: it prints one `llama-server` command containing `--spec-type draft-mtp`, `--kv-unified`, `--ctx-size 262144`, and your model path.

Decide the network exposure with the human. Default is loopback only. To also listen on a Tailscale address, set `TAILNET_IP=auto` (or the address, for example `<TAILNET_IP>`) in `~/qwen4-llama/serve.env` after the next command creates it. Do not use a public or LAN address without approval.

Before starting, confirm memory and that no other GPU-heavy service is running (`free -g`; `systemctl --user list-units --state=running`). If one is, ask the human whether to stop it, and consider adding `Conflicts=` to `systemd/qwen4-llama.service.in`.

```bash
scripts/install-services.sh --enable --start
```

This installs the scripts and a `serve.env` into `~/qwen4-llama`, renders the two units into `~/.config/systemd/user/`, reloads systemd, enables the server at boot, enables linger (so it starts before anyone logs in), and starts it.

Check:

```bash
systemctl --user is-active qwen4-llama qwen4-thermal-guard     # active, active
systemctl --user is-enabled qwen4-llama                        # enabled
loginctl show-user "$USER" -p Linger                           # Linger=yes
```

If linger could not be enabled, the script says so; ask the human to run `sudo loginctl enable-linger $USER`.

## Step 6: wait for readiness

```bash
until curl -fsS http://127.0.0.1:8080/health; do sleep 2; done
```

Check: `{"status":"ok"}`. Loading uses mmap and is fast with a warm disk cache; allow several minutes for a cold start. If it never answers, `journalctl --user -u qwen4-llama -n 80 --no-pager` and `docs/TROUBLESHOOTING.md`.

## Step 7: smoke test

```bash
python3 ~/qwen4-llama/smoke-test.py
```

Check: five JSON lines each with `"ok": true`, then `ALL PASSED: chat, reasoning, needle, vision, tools`. Reference numbers on the tested machine: decode 30-42 tok/s, prefill about 850 tok/s on the 27K-token needle prompt. Much lower values mean the model is not fully on the GPU: check `rocm`/`gtt` in `docs/TROUBLESHOOTING.md`.

## Step 8: verify the thermal guard

```bash
~/qwen4-llama/thermal-guard.sh --once
tail -n 3 ~/qwen4-llama/logs/monitor.log
```

Check: the first prints the amdgpu hwmon path, a temperature and available memory; the second shows `edge_c=... memavail_gib=... gtt_used_mib=...` lines advancing every 5 seconds. Do not trigger a real trip on a production machine; `tests/test-thermal-guard.sh` exercises the trip logic against a fake sensor.

## Step 9: Hermes Agent as a client (optional)

Skip if Hermes is not installed (`hermes --version`). Otherwise, for the default config and for each profile the human wants on the local model:

1. Back up: `cp ~/.hermes/config.yaml ~/.hermes/config.yaml.bak-$(date +%Y%m%d)` (and the same for `~/.hermes/profiles/<name>/config.yaml`).
2. Merge the keys from `hermes/config.snippet.yaml` into that file. Merge into existing sections (`model`, `providers`, `agent`, `delegation`); do not create a second copy of a top-level key. Keep `Qwen4-35B-A3B` in all four places it appears. Keep everything else.
3. For `fallback_providers`, use a hosted provider the human has already configured, or omit the block. Do not invent credentials.
4. Hermes picks the config up on the next session. Restart a long-running gateway only with the human's approval.

Check:

```bash
hermes chat -Q --oneshot -q "Reply with exactly the single word: pong"      # prints: pong
journalctl --user -u qwen4-llama -n 30 --no-pager | grep 'prompt eval'      # a fresh request line
```

A harmless warning about "no resolvable api_key" is expected. If Hermes reports that the reasoning effort `medium` is rejected, the `agent.reasoning_overrides` entry is missing or the model name differs from the server alias.

## Step 10: final report

Tell the human, in this order:

1. Result: running or not, and the endpoint.
2. Versions: kernel, `llama-server --version`, quant, model revision.
3. The output of each check from steps 0, 3, 4, 6, 7 and 8 (trim long lines).
4. The measured decode and prefill speeds from step 7.
5. What you changed outside this repo's directories (kernel command line, groups, packages, Hermes configs and where the backups are) and how to undo each.
6. Anything that differed from this runbook, and the caveats from the README that apply (thermals near 85 C, two slots share one KV cache, failover not live-tested).

## Operating the service

```bash
systemctl --user status qwen4-llama qwen4-thermal-guard
systemctl --user restart qwen4-llama           # also restarts the guard (PartOf)
systemctl --user stop qwen4-llama              # frees about 58 GiB of memory
journalctl --user -u qwen4-llama -f            # server log
tail -f ~/qwen4-llama/logs/monitor.log         # temperature / RAM / GTT every 5 s
cat ~/qwen4-llama/logs/guard-trips.log         # why the guard stopped the model, if it did
```

After a guard trip the model stays stopped. Let the machine cool, then `systemctl --user start qwen4-llama`.

To change a setting, edit `~/qwen4-llama/serve.env`, then `systemctl --user restart qwen4-llama`. To remove everything: stop and disable both units, delete the two unit files in `~/.config/systemd/user/`, `systemctl --user daemon-reload`, and delete `~/qwen4-llama`.

## Verifying changes to this repo

```bash
tests/run-all.sh
```

Runs `bash -n`, `shellcheck` (if installed), a Python compile check and the GPU-free test suite. It is safe on a machine that is serving the model.
