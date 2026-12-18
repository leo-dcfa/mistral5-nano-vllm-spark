#!/usr/bin/env bash
# Start Mistral 5 Nano under Mistral's vLLM fork in a container, after checking the image and the weights.
#   ./start.sh            start (replaces this recipe's container if it is running)
#   DRY_RUN=1 ./start.sh  print the docker command and change nothing
source "$(dirname "$0")/common.sh"
[[ $# -eq 0 ]] || die "usage: ./start.sh"

command -v docker >/dev/null || die "docker is not installed"
[[ -f $MODEL_DIR/params.json ]] || die "no weights in $MODEL_DIR: run ./fetch.sh first"

# 1. Who may connect: anything beyond this machine needs an API key. Checked first, as it needs no disk reads.
key_args=()
if [[ -n $API_KEY_FILE ]]; then
  [[ -s $API_KEY_FILE ]] || die "API_KEY_FILE $API_KEY_FILE is missing or empty"
  [[ $(stat -c '%a' "$API_KEY_FILE") =~ ^[46]00$ ]] || die "API_KEY_FILE must be mode 600 or 400"
  export VLLM_API_KEY; VLLM_API_KEY=$(api_key)
  # vLLM drops an empty key and then serves with none, so a blank first line must not get this far.
  (( ${#VLLM_API_KEY} >= 16 )) || die "the key in API_KEY_FILE (its first line) is shorter than 16 characters"
  key_args=(-e VLLM_API_KEY)   # passed by name, so the key is not on the command line
elif [[ $BIND != 127.0.0.1 ]]; then
  die "BIND=$BIND reaches other machines: set API_KEY_FILE, or BIND=127.0.0.1"
fi

# Where it sits on the network. EGRESS=off: a Docker network with no route out, at a fixed address, no published
# port. EGRESS=on: Docker's default bridge (which can reach the internet) and a port published on BIND.
listen=(--host 0.0.0.0 --port 8000)
if [[ $EGRESS == off ]]; then
  [[ $BIND == 127.0.0.1 ]] || die "BIND=$BIND needs EGRESS=on (Docker cannot publish a port from a network with no route out)"
  net_args=(--network "$NET_NAME" --ip "$NET_IP")
elif [[ $EGRESS == host ]]; then
  net_args=(--network host)
  listen=(--host "$BIND" --port "$PORT")
else
  net_args=(-p "$BIND:$PORT:8000")
fi
run_as=${RUN_UID:-$(id -u):$(id -g)}

if [[ -z ${DRY_RUN:-} ]]; then   # checks skipped by a dry run
  # 2. The image: built here by build-image.sh from the pinned inputs. Its stamp must match them, and it must start
  #    with the pinned base image's layers.
  docker image inspect "$IMAGE" >/dev/null 2>&1 || die "no image $IMAGE: run ./build-image.sh first"
  [[ $(docker image inspect -f '{{index .Config.Labels "io.github.leo-dcfa.inputs"}}' "$IMAGE") == "$INPUTS" ]] \
    || die "$IMAGE was built from other inputs than this checkout's: run ./build-image.sh"
  # awk, not head: head would stop reading early, and under pipefail the writer's SIGPIPE fails the script.
  n=$(docker image inspect --format '{{len .RootFS.Layers}}' "$BASE_IMAGE" 2>/dev/null || echo 0)
  base=$(docker image inspect --format '{{range .RootFS.Layers}}{{println .}}{{end}}' "$IMAGE" \
    | awk -v n="$n" 'NF && ++i <= n')
  [[ $(sha256sum <<< "$base" | cut -d' ' -f1) == "$BASE_LAYERS_SHA256" ]] \
    || die "$IMAGE does not start with the pinned base image's layers: run ./build-image.sh"

  # 3. The weights: a full checksum on the first start, and again whenever the folder, the list or any file changes
  #    (path, size, inode, modify and change time; the change time can't be set back by hand).
  stamp_file=$CACHE_DIR/weights-verified
  mapfile -t files < <(cut -d' ' -f3 SHA256SUMS)
  stamp=$( { echo "$MODEL_DIR"; cat SHA256SUMS; cd "$MODEL_DIR" && stat -c '%n %s %i %Y %Z' "${files[@]}"; } \
    | sha256sum | cut -d' ' -f1) || stamp=missing   # a missing file: fetch.sh check names it
  if [[ $(cat "$stamp_file" 2>/dev/null) != "$stamp" ]]; then
    ./fetch.sh check
    mkdir -p "$CACHE_DIR"
    echo "$stamp" > "$stamp_file"
  fi
fi

# Flags that depend on a setting. The fixed ones are explained in the README, "Server flags".
draft_args=()
(( DRAFT_K == 0 )) || draft_args=(--speculative-config "{\"method\":\"mtp\",\"num_speculative_tokens\":$DRAFT_K}")
vision_args=(--mm-encoder-attn-backend TORCH_SDPA)
[[ $VISION == on ]] || vision_args=(--language-model-only)

jit=$CACHE_DIR/${INPUTS:0:12}

# shellcheck disable=SC2054  # the commas belong to --tmpfs options, not array separators
cmd=(docker run -d --pull never --name "$NAME" --label "$LABEL" --restart "$RESTART"
  --log-driver local
  --gpus device=0
  --user "$run_as" --cap-drop ALL --security-opt no-new-privileges
  --read-only --tmpfs /tmp:exec,size=4g --pids-limit 4096
  --shm-size "$SHM_SIZE"
  "${net_args[@]}"
  -v "$MODEL_DIR:/model:ro"
  -v "$jit:/cache"
  -e HOME=/cache/home -e USER=vllm
  -e TRITON_CACHE_DIR=/cache/triton -e FLASHINFER_WORKSPACE_BASE=/cache/flashinfer
  -e VLLM_CACHE_ROOT=/cache/vllm -e TORCHINDUCTOR_CACHE_DIR=/cache/inductor -e CUDA_CACHE_PATH=/cache/nv
  -e HF_HUB_OFFLINE=1 -e TRANSFORMERS_OFFLINE=1
  -e VLLM_NO_USAGE_STATS=1 -e DO_NOT_TRACK=1
  "${key_args[@]}"
  "$IMAGE"
  /model --served-model-name "$SERVED_NAME" "${listen[@]}"
  --tokenizer-mode mistral --config-format mistral --load-format mistral
  --max-model-len "$CONTEXT" --max-num-seqs "$MAX_SEQS" --max-num-batched-tokens 8192
  --gpu-memory-utilization "$GPU_UTIL"
  --reasoning-parser mistral --enable-auto-tool-choice --tool-call-parser mistral
  "${vision_args[@]}"
  "${draft_args[@]}")

if [[ -n ${DRY_RUN:-} ]]; then printf '%q ' "${cmd[@]}"; echo; exit 0; fi

# The network with no route out: made once, and checked every start. A network of that name that is not
# internal, or has another subnet, is refused and left alone.
if [[ $EGRESS == off ]]; then
  docker network inspect "$NET_NAME" >/dev/null 2>&1 \
    || docker network create --internal --subnet "$NET_SUBNET" "$NET_NAME" >/dev/null
  [[ $(docker network inspect -f '{{.Internal}} {{(index .IPAM.Config 0).Subnet}}' "$NET_NAME") \
       == "true $NET_SUBNET" ]] \
    || die "docker network $NET_NAME exists and is not internal on $NET_SUBNET: remove it, or set NET_NAME"
fi
mkdir -p "$jit/home"
# The cache must belong to the uid the server runs as. Put right by a throwaway container with no network that sees
# only this folder and holds only the capabilities chown needs.
if [[ $(stat -c '%u:%g' "$jit") != "$run_as" ]]; then
  docker run --rm --pull never --network none --user 0:0 --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE \
    --cap-add FOWNER --entrypoint chown -v "$jit:/c" "$IMAGE" -R "$run_as" /c
fi

# 4. Replace our own container; never one this recipe did not start.
if docker container inspect "$NAME" >/dev/null 2>&1; then
  [[ $(docker container inspect -f '{{index .Config.Labels "io.github.leo-dcfa.recipe"}}' "$NAME") \
       == "${LABEL#*=}" ]] \
    || die "a container named $NAME exists and is not this recipe's: stop it yourself, or set NAME"
  say "replacing the running $NAME"
  docker rm -f "$NAME" >/dev/null
fi

"${cmd[@]}" >/dev/null
say "started $NAME on ${URL#http://}; waiting for it to load (follow: docker logs -f $NAME)"

# 5. Wait until it answers, and stop at the first crash instead of letting it restart in a loop.
for _ in $(seq 1 480); do
  if curl -q -sf --max-time 3 "$URL/health" >/dev/null; then
    say "ready: $URL/v1 (model $SERVED_NAME). Next: ./check.sh"; exit 0
  fi
  state=$(docker container inspect -f '{{.State.Running}} {{.RestartCount}}' "$NAME" 2>/dev/null || echo "gone 0")
  if [[ $state != "true 0" ]]; then
    docker logs --tail 40 "$NAME" 2>&1 | grep -v -E '^\s*$' >&2 || true
    docker rm -f "$NAME" >/dev/null 2>&1 || true
    die "the server stopped while loading (see the log above); container removed"
  fi
  sleep 5
done
die "not ready after 40 minutes; see docker logs $NAME"
