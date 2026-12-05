# Benchmarks

All numbers are from one machine: ASUS ROG Flow Z13 (GZ302EA), Ryzen AI Max+ 395, Radeon 8060S (`gfx1151`), 128 GB RAM (121 GiB visible to Linux), `amdgpu.gttsize=98304`, Linux 7.2.15, ROCm 7.2.4 on the host (the server itself uses the HIP libraries bundled with the runtime), Mesa 26.2.5, Arch-based Omarchy. Model: Unsloth `UD-Q8_K_XL`, `mmproj-BF16`, 262,144-token context, `--parallel 2 --kv-unified`, MTP draft depth 2, flash attention. Speeds are the server's own `timings` fields (`prompt_per_second`, `predicted_per_second`), one request at a time, prompt cache off.

## Headline

| Metric | Result |
|---|---|
| Decode (generation) | 30-42 tok/s |
| Prefill, long prompts | about 850 tok/s (27K-token prompt: 868 tok/s) |
| Prefill, Hermes' roughly 11K-token startup prompt | about 870 tok/s |
| Peak GPU edge temperature, about 8 min of sustained heavy load | 82 C |
| Lowest available RAM during that load | 59.8 GiB |
| Idle with the model loaded | GTT in use about 48 GiB; about 57-58 GiB RAM available |

## Smoke-test run (`scripts/smoke-test.py`, against the live server)

| Test | Prompt tokens | Output tokens | Prefill tok/s | Decode tok/s | MTP drafted / accepted | Result |
|---|---:|---:|---:|---:|---|---|
| chat (thinking off) | 37 | 88 | 110 | 37.2 | 80 / 47 | pass |
| reasoning (thinking on, two puzzles) | 111 | 812 | 270 | 41.2 | 664 / 479 | pass (ball $0.05, train 5:45 pm) |
| needle (passphrase in 27.7K tokens) | 27,741 | 13 | 868 | 35.2 | 10 / 7 | pass |
| vision (solid-red PNG) | 46 | 2 | 103 | 14.9 | 2 / 0 | pass (said "red") |
| tools (function call) | 181 | 26 | 332 | 37.2 | 22 / 14 | pass (`get_weather(city=Paris)`) |

Short prompts show low prefill numbers because a few dozen tokens cannot amortise the launch cost; use the long-prompt row for prefill. About 59-72% of the tokens the MTP head drafted were accepted in these runs.

## Backend comparison on the same machine

| Backend | Decode tok/s | Prefill, 27K prompt | Temperature |
|---|---:|---:|---|
| llama.cpp ROCm (Unsloth b12966, this recipe) | 35-42 | 867 tok/s | peak 82 C |
| llama.cpp Vulkan (mainline b13002) | 26-36 | 517 tok/s | 81 C, ran hotter |

ROCm won on both speed and heat, so it is the recipe. The Vulkan build was mainline, not Unsloth's, so the comparison also differs by build.

## Quant choice

Not measured here; from [Unsloth's published table](https://unsloth.ai/docs/models/qwen4) (mean KL divergence over 11 evaluation sets, lower is closer to BF16):

| Quant | Download | Mean KLD | Top-1 agreement |
|---|---:|---:|---:|
| `UD-Q4_K_XL` | 36.2 GB | 0.0375 | 93.20% |
| `UD-Q6_K` | 50.9 GB | 0.0259 | 94.35% |
| `UD-Q6_K_XL` | 52.2 GB | 0.0247 | 94.52% |
| **`UD-Q8_K_XL` (used)** | 62.3 GB | **0.0171** | **95.49%** |

Their task-accuracy column differs by less than a point across Q4 to Q8 (noise level), so the case for Q8 is fidelity, not a measured accuracy gain.

## For comparison: AMD's 4-bit loom numbers (not measured here)

| Source | Setup | Decode |
|---|---|---:|
| [AMD launch blog](https://www.amd.com/en/blogs/2026/run-qwen4-35b-a3b-on-amd-ryzen-ai-max-agentic-and-pcs-radeon-gpus.html) | hrx-loom 0.3.0, Q4_K_M, MTP 3, Ryzen AI Max+ PRO 395 | 92 tok/s |
| [loom-fun package card](https://huggingface.co/loom-fun/Qwen-Qwen4-35B-A3B-loom) | Strix Halo, short prompt / 2K / 32K context | 71.5 / 80.7 / 66.8 tok/s |
| same card | prefill, 1K to 32K documents | about 2,100-2,370 tok/s |

Those are vendor and community-package numbers on different hardware configurations and quantisation; they are shown only to size the speed-versus-quality trade.

## Reproduce

```bash
python3 scripts/smoke-test.py --only needle      # prefill on a 27K-token prompt
python3 scripts/smoke-test.py --only reasoning   # decode with thinking on
tail -f ~/qwen4-llama/logs/monitor.log           # temperature and memory while you load it
```
