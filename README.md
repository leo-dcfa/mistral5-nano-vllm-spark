# Mistral 5 Nano on one GB10 with Mistral's vLLM fork

Serves [Mistral 5 Nano](https://huggingface.co/mistralai/NemoChonk-Nano-95B-A7B-Preview) (NemoChonk 95B-A7B
Preview: 95.2B parameters, 6.7B active, 1M context, text and images in, reasoning and tool calls) on one NVIDIA GB10
(DGX Spark class, 128 GB unified memory) with an OpenAI-compatible API. Every input is pinned and checked, and the
server runs in a locked-down container.

No vLLM release serves this model yet ([vllm-project/vllm#75326](https://github.com/vllm-project/vllm/pull/75326)
is open). [Mistral's own vLLM fork](https://github.com/mistral/Mistral5-NemoChonk-Preview) does, on Hopper (sm_90)
and datacentre Blackwell (sm_100/103) only. The GB10 is sm_121: it has no tcgen05, which the fork's Blackwell MoE
kernel needs. `image/gb10-sm12x.patch` (11 lines, three capability checks) sends sm_12x down the fork's Hopper route
instead: Humming's MXFP4 kernels for the routed experts, the Triton kernels for the sparse attention.

## What runs

| | |
|---|---|
| Model | `mistralai/NemoChonk-Nano-95B-A7B-Preview` @ `734979ee`, 63.3 GB (MXFP4 routed experts, part of the trunk MXFP8, the rest BF16), Mistral 5 Ecosystem Open-Weight License |
| Engine | Mistral's fork @ `16916ca8` + `image/gb10-sm12x.patch`, on vLLM's precompiled kernels for its base commit `5443de9e` (aarch64, CUDA 13.2) |
| Base image | `vllm/vllm-omni` nightly by digest `83ed4af2…`: Python 3.12, torch 2.14.0+cu132, FlashInfer 0.7.6.post1 with its sm121a JIT cache, humming-kernels 0.1.20 |
| Tested on | DGX Spark, driver 580.178.04 (CUDA 13.0), kernel 7.0.0-1025-nvidia |

Backends the server reports at start: `HummingIndexedExperts [w=float4e2m1]` for the 28 MoE layers (+1 MTP),
`MISTRAL_SPARSE_MQA [kv_cache=fp8_ds_mla]` for the 8 sparse-attention layers (+1 MTP),
`FlashInferCutlassMxfp8LinearKernel` for the MXFP8 trunk. Weights take 59.8 GiB.

## Quick start

```bash
git clone https://github.com/leo-dcfa/mistral5-nano-vllm-spark && cd mistral5-nano-vllm-spark
./fetch.sh          # 63 GB from the pinned commit, then sha256 of every file
./build-image.sh    # the engine image from pinned inputs (~25 GB base download, nothing compiled)
./start.sh          # checks image and weights, starts the container, waits for /health (~4 min)
./check.sh          # key, model, three effort levels, tool calls, streamed tool call, image, speed
./stop.sh
```

Settings live in `recipe.env`, each with its reason. Put your machine's own values in `.env` (git-ignored; read as
`KEY=value` lines, never run). By default the server sits on a Docker network with no route out and only this machine
can reach it (`EGRESS=off`).

## Server flags

| Flag | Why |
|---|---|
| `--tokenizer-mode mistral --config-format mistral --load-format mistral` | The checkpoint ships Mistral's `params.json`, `tekken.json` and consolidated shards, as the model card runs it. No `--trust-remote-code`. |
| `--max-model-len 1048576` | The full context. Only the 8 sparse-MQA layers keep a per-token cache (one KV head, fp8); the 32 linear-attention layers keep a fixed state per request. |
| `--max-num-seqs 16` | Sixteen requests at once share one KV pool of 4.17M tokens: four full 1M requests fit at the same time. |
| `--max-num-batched-tokens 8192` | Prefill chunk size. |
| `--gpu-memory-utilization 0.75` | GB10 shares one memory between CPU and GPU: a quarter stays with the OS. |
| `--speculative-config '{"method":"mtp","num_speculative_tokens":3}'` | The checkpoint's own MTP layer drafts 3 tokens a step; the model's output is kept. `DRAFT_K=0` turns it off. |
| `--reasoning-parser mistral` | Thinking (`[THINK]…[/THINK]`) goes to `message.reasoning`. |
| `--tool-call-parser mistral --enable-auto-tool-choice` | OpenAI-style tool calls. |
| `--mm-encoder-attn-backend TORCH_SDPA` | The precompiled FlashAttention for the vision encoder carries only CUDA 13.2 PTX, which driver 580 (CUDA 13.0) refuses. |

The fork picks the KV format itself (`fp8_ds_mla`) and reads the quantization from the checkpoint: no
`--kv-cache-dtype` or `--quantization` flag is needed.

## Reasoning effort

`reasoning_effort` is `low`, `high` or `max`; the server default is `low`. There is no off switch: `none` is refused
with HTTP 400 (the tokenizer accepts only those three), and `chat_template_kwargs` is rejected. `check.sh` checks all
three answer, that max thinks longer than low, and that `none` is refused.

Mistral's sampling: `temperature 1.0`, `top_p 1.0`, `min_p 0.005`. `min_p` is not a server default: send it with each
request.

## What makes it safe

| Claim | Where |
|---|---|
| The engine is built only from pinned inputs: the base by digest and layer list, the fork's tarball, vLLM's wheel and the patch, each checked by sha256 before use. | `build-image.sh` steps 1–2 |
| `start.sh` refuses an image built from other inputs, or one that does not start with the pinned base's layers. | `start.sh` step 2, `INPUTS` in `common.sh` |
| The weights are checked against `SHA256SUMS` on the first start and whenever a file's path, size, inode or times change. | `start.sh` step 3, `fetch.sh check` |
| No API key means loopback or the no-route network only; a key must be mode 600/400 and at least 16 characters (vLLM serves with no key if given an empty one). | `start.sh` step 1 |
| The server runs as your uid (or `RUN_UID`), with no capabilities, `no-new-privileges`, a read-only image, a private `/dev/shm`, a pids limit and the weights mounted read-only. It writes only to its kernel cache. | `start.sh` docker command |
| `EGRESS=off` (default): no route out of the container. | `start.sh`, `docker network create --internal` |
| Told not to phone out: `HF_HUB_OFFLINE`, `TRANSFORMERS_OFFLINE`, `VLLM_NO_USAGE_STATS`, `DO_NOT_TRACK`. A request, not a wall. | `start.sh` |
| No plugins load: `VLLM_PLUGINS=""`, and the base image's vLLM-Omni and LMCache are uninstalled. | `image/Dockerfile` |

### Host network

`EGRESS=host` runs the server on the host's own network, listening on `BIND:PORT`, as `RUN_UID`. Docker then adds no
wall of its own. Use it only where a host firewall limits what that uid may connect to (for example an nftables rule
that lets the uid reach only loopback). On our machine, uid 2000 behind such a rule could not reach the internet or
the LAN from inside the container (tested).

## Performance

Measured 2026-12-18 on one DGX Spark, the defaults above (MTP 3, fp8 KV, 1M context), right after a forcebench run:

| | |
|---|---|
| Start to `/health` | ~4 min (weights 66 s, the rest compile and CUDA graphs) |
| KV pool | 27.7 GiB = 4.17M tokens: 3.97 requests at the full 1M at once |
| Decode, one request | 18–23 tok/s (4 runs of 1,500 tokens, effort low, two prompts: an essay and code) |
| Decode, 8 at once | ~47 tok/s in total (vLLM's log during a forcebench run) |
| MTP acceptance | mean 2.3 tokens a step (per position 0.65 / 0.39 / 0.25) |

Single-request decode is bounded by the GB10's memory bandwidth (~273 GB/s) over 6.7B active parameters plus the
sparse-attention reads; the fork's MTP rebuilds its draft metadata each step (see Limits).

## Limits

- The fork is a preview reference implementation. Mistral lists tensor parallelism only, and Blackwell datacentre and
  Hopper GPUs; GB10 runs the Hopper kernels through the patch.
- The fork cannot update draft decode metadata in place for the sparse attention, so MTP rebuilds it each step
  (logged at start).
- The precompiled kernels need driver ≥ 580 (CUDA 13.0); the vision encoder's FlashAttention needs CUDA 13.2 and is
  replaced by SDPA.
- `build-image.sh` resolves the fork's other Python dependencies from PyPI within `image/constraints.txt`.

## Updating the pins

- **Fork commit:** set `FORK_COMMIT`, then `curl -fsSL https://codeload.github.com/$FORK_REPO/tar.gz/$FORK_COMMIT |
  sha256sum` into `FORK_SHA256`; check the patch still applies (`build-image.sh` refuses if not).
- **Wheel:** the fork's README names the commit; the URL is in `https://wheels.vllm.ai/<commit>/cu132/vllm/metadata.json`
  (the `aarch64` entry). Its sha256 goes in `WHEEL_SHA256`.
- **Base image:** `docker pull vllm/vllm-omni:<tag>`, then `RepoDigests` into `BASE_IMAGE` and
  `docker image inspect --format '{{range .RootFS.Layers}}{{println .}}{{end}}' IMAGE | grep . | sha256sum` into
  `BASE_LAYERS_SHA256`. Update `image/constraints.txt` from `pip freeze` in it.
- **Weights:** a new `MODEL_REV`, then `SHA256SUMS` from
  `https://huggingface.co/api/models/$MODEL_REPO/tree/$MODEL_REV` (LFS files carry their sha256; hash the small files).

## Files

```
recipe.env         every setting, with its reason
SHA256SUMS         the checkpoint's files and hashes (the download list too)
common.sh          the settings loader every script uses
fetch.sh           download + check the weights
build-image.sh     build the engine image from pinned inputs
image/             Dockerfile, gb10-sm12x.patch, constraints.txt
start.sh, stop.sh  run and stop the container
check.sh           smoke tests (tools/check.py, standard library only)
```

## Credits and license

Mistral AI for the model and the [NemoChonk vLLM fork](https://github.com/mistral/Mistral5-NemoChonk-Preview); the
[vLLM](https://github.com/vllm-project/vllm) project; Humming, FlashInfer and Triton for the kernels.
[tonyd2wild/Mistral5-NemoChonk-Nano-DGX-Spark](https://github.com/tonyd2wild/Mistral5-NemoChonk-Nano-DGX-Spark) first
documented the GB10 route (Humming MoE, Triton sparse attention) and the SDPA workaround for the vision encoder; this
recipe's patch and scripts are written separately.

Scripts and patch: Apache-2.0 (`LICENSE`), as vLLM and the fork. The weights are not in this repository and stay under
the Mistral 5 Ecosystem Open-Weight License.
