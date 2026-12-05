# Troubleshooting

Start with `scripts/check-host.sh`, `systemctl --user status qwen4-llama qwen4-thermal-guard`, and `journalctl --user -u qwen4-llama -n 100 --no-pager`.

## The server will not start or load

| Symptom | Cause | Fix |
|---|---|---|
| `unknown pre-tokenizer type: 'qwen4'` | llama.cpp is too old for Qwen4. | Use build 12966 or newer: `scripts/install-llama.sh` (Unsloth `b12966-mix-e49c75f` or later). |
| `ROCm error: invalid kernel file` | The bundle was built for a different GPU architecture. | Strix Halo needs the `gfx1151` asset (the default). Check `LLAMA_ARCH`. If the machine has a second GPU, ROCm may pick it: add `Environment=HIP_VISIBLE_DEVICES=0` to the unit (not needed on a single-GPU Strix Halo box). |
| Out of memory / allocation failed while loading | GPU-visible memory (GTT) is too small, or other processes hold the RAM. | `scripts/check-host.sh`: GTT should be 96 GiB. Add `amdgpu.gttsize=98304 ttm.pages_limit=25165824` to the kernel command line and reboot. Stop other large services. |
| `no llama-server in BIN_DIR` / `no GGUF found` | The installer or downloader has not run, or `BIN_DIR`/`MODEL_DIR` point elsewhere. | `scripts/install-llama.sh`, `scripts/download-model.sh`; check `serve.env`. |
| `socat is required` | `PROXY=1` needs socat. | Install socat, or set `PROXY=0` to serve llama-server directly on `PORT`. |
| `Address already in use` | Something owns port 8080 or 8081. | Run `ss -ltnp` and look for `:8080` and `:8081`; stop that process or change `PORT` / `BACKEND_PORT`. |
| Unit fails right away with a status of `203/EXEC` | The unit's `ExecStart` path is wrong or the script is not executable. | Re-run `scripts/install-services.sh`; check the path in `~/.config/systemd/user/qwen4-llama.service`. |
| Service dies after a few minutes of load and `guard-trips.log` has a line | The thermal or memory guard did its job. | `cat ~/qwen4-llama/logs/guard-trips.log`. Improve cooling or reduce load; start again with `systemctl --user start qwen4-llama`. |

## It runs but behaves badly

| Symptom | Cause | Fix |
|---|---|---|
| `curl /health` returns 503 or connection refused for a while | The model is still loading. | Wait. A cold disk cache can take minutes. Watch `journalctl --user -u qwen4-llama -f`. |
| First request after boot is slow | The weights are memory-mapped, so the first requests can be slower while pages load from disk (likely cause; not separately measured). | Expected once; later requests are fast. |
| Decode far below 30 tok/s | Part of the model is not on the GPU, the machine is thermally throttled, or another process is using the GPU. | `tail ~/qwen4-llama/logs/monitor.log` (temperature near 80 C?); `ps` for other GPU users; confirm `--n-gpu-layers all` in `scripts/run-server.sh --print-cmd`. |
| Empty `content` and a long `reasoning_content` | Thinking consumed the whole `max_tokens`. | Raise `max_tokens`, or turn thinking off for that request (`"reasoning_effort": "off"` and `"chat_template_kwargs": {"enable_thinking": false}`). |
| Two long requests at once fail or crawl | Both slots share one 262,144-token KV pool. | Run long requests one at a time, or lower `CTX`/`PARALLEL` in `serve.env`. |
| Not reachable over the tailnet after a reboot | The tailnet address appeared after the unit started and the wait timed out, or `TAILNET_IP` is empty. | Set `TAILNET_IP=auto` (or the address) in `serve.env` and raise `TAILNET_WAIT_SECS`; look for `tailnet listener on` in the journal. |
| Smoke test `vision` fails | Server started with `MMPROJ=none`, or the projector file is missing. | `scripts/download-model.sh`; check `MMPROJ` in `serve.env`. |
| Smoke test `tools` fails | The chat template or a client-side `tool_choice` mismatch. | Run it alone: `python3 scripts/smoke-test.py --only tools` and read the JSON line. |

## Hermes Agent

| Symptom | Cause | Fix |
|---|---|---|
| Reasoning effort `medium` rejected, requests error out | The Qwen4 template accepts `low`, `high`, `xhigh` (and `off`), not `medium`. | Keep `agent.reasoning_overrides: {Qwen4-35B-A3B: high}`; check the model name matches the server alias exactly. |
| Warning: custom provider has "no resolvable api_key" | Hermes warns when a named provider has no key. llama-server needs none. | Harmless. Ignore it. |
| Requests hang when Hermes spawns several helpers | Only two slots, one shared KV pool. | Keep `delegation.max_concurrent_children: 1`. |
| Hermes still uses the old model | The profile's own config was not edited, or a long-running gateway has not reloaded. | Edit each profile's config; start a new session; restart the gateway with the owner's approval. |
| Local model is down and Hermes returns errors | The fallback is missing or has no credentials. | Add `fallback_providers` using a hosted provider that is already set up. This path is configured but was not live-tested. |

## Safe resets

```bash
systemctl --user stop qwen4-llama                    # unload the model, free the memory
systemctl --user restart qwen4-llama                 # reload with the current serve.env
scripts/install-llama.sh --force                     # reinstall the runtime (old copy kept as bin/us-rocm.prev)
rm <file> && scripts/download-model.sh               # re-fetch one corrupt model file
```
