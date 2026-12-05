# The faster, 4-bit alternative: AMD hrx-loom

This recipe chooses quality (Q8 through llama.cpp). If you would rather have speed, AMD's `hrx-loom` runtime serves a Q4_K_M build of Qwen4-35B-A3B much faster on Strix Halo. It was not what this repository's tested server uses, and **I did not run loom on the test machine for this write-up**. The commands below come from the package card and from the service unit of another Strix Halo machine that runs it, and they are given as a starting point.

| | This recipe (llama.cpp Q8) | loom (Q4_K_M) |
|---|---|---|
| Decode | 30-42 tok/s | about 70-90 tok/s (published) |
| Prefill | about 850 tok/s | about 2,100-2,370 tok/s (published) |
| Quality | closest to BF16 (mean KLD 0.0171 for the Q8 quant) | 4-bit |
| Footprint | 58 GiB weights | 35 GB weights; the card's serving budget is about 83 GB |
| Vision, MTP | yes, yes | yes, yes (MTP depth 3 in the package) |
| Context | 262,144 here | see the package card (its native limit is 1,048,576) |

## Install and serve

From the [package card](https://huggingface.co/loom-fun/Qwen-Qwen4-35B-A3B-loom) for the Ryzen AI Max+ 395:

```bash
pipx install "hrx-loom[hf]==0.3.0"
loom-fetch huggingface:loom-fun/Qwen-Qwen4-35B-A3B-loom:chat --output=Qwen4-35B-A3B
loom-serve --model=Qwen4-35B-A3B '--device=amdgpu://?completion_spin_ns=4294967295' --memory_bytes=83000000000
```

Another Strix Halo machine runs it as a systemd user service with fixed pooling and explicit listeners (the Loom migration notes recommend `--pool_backing=fixed` for Strix Halo on 0.2.0 and later):

```ini
[Service]
WorkingDirectory=%h/qwen4-loom
ExecStart=%h/.local/bin/loom-serve --model=%h/qwen4-loom/Qwen4-35B-A3B --device=amdgpu://?completion_spin_ns=4294967295 --pool_backing=fixed --listen=127.0.0.1:8080 --listen=<TAILNET_IP>:8080
Restart=on-failure
RestartSec=10
TimeoutStartSec=600
```

Notes:

- `completion_spin_ns=4294967295` makes the CPU actively wait for the GPU. It is what the published numbers use, and it costs CPU time while a request runs.
- That machine hit 85 C within about two minutes of sustained load, so the thermal guard in this repo is just as relevant. You can reuse `scripts/thermal-guard.sh` by setting `GUARD_SERVICE=qwen4-loom.service`.
- Do not run loom and the llama.cpp service together; both want most of the GPU-visible memory. Add `Conflicts=` between the two units.

## Pointing Hermes at it

Use the same [`hermes/config.snippet.yaml`](../hermes/config.snippet.yaml): the endpoint is OpenAI-compatible on port 8080, and the model name must match what loom reports (`curl http://127.0.0.1:8080/v1/models`). Adjust `default`, `default_model`, `models` and `reasoning_overrides` to that name if it differs.

## Quant alternatives inside this recipe

If you only want a smaller, faster quant but still llama.cpp, set `QUANT` (for example `UD-Q6_K_XL` or `UD-Q4_K_XL`) for `scripts/download-model.sh` and in `serve.env`. Those were not benchmarked here.
