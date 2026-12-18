#!/usr/bin/env bash
# Build the engine image (IMAGE) from pinned inputs, each checked by hash before use:
#   the base image by digest + layer list, the fork's tarball, vLLM's precompiled wheel, and image/gb10-sm12x.patch.
#   ./build-image.sh      build (a few minutes, ~1 GB download the first time, nothing compiled)
# Needs ~30 GB of disk for the base image. Run it with no model serving: it shares the GB10's memory.
source "$(dirname "$0")/common.sh"
[[ $# -eq 0 ]] || die "usage: ./build-image.sh"
for tool in docker curl sha256sum tar patch; do command -v "$tool" >/dev/null || die "$tool is not installed"; done

layers_of() {
  docker image inspect --format '{{range .RootFS.Layers}}{{println .}}{{end}}' "$1" | grep .
}

# 1. The base, pulled by digest only, and proven by its layer list.
docker image inspect "$BASE_IMAGE" >/dev/null 2>&1 || docker pull "$BASE_IMAGE"
base_layers=$(layers_of "$BASE_IMAGE")
[[ $(sha256sum <<< "$base_layers" | cut -d' ' -f1) == "$BASE_LAYERS_SHA256" ]] \
  || die "$BASE_IMAGE is not the pinned build (its layer list does not hash to BASE_LAYERS_SHA256)"

# 2. The build context: a fresh folder, so nothing left from an earlier build gets in.
ctx=$(mktemp -d)
trap 'rm -rf "$ctx"' EXIT
fetch() {   # fetch URL FILE SHA256
  curl -q -fL --proto '=https' --retry 5 --retry-delay 10 -sS -o "$ctx/$2" "$1" || die "$2 did not download"
  [[ $(sha256sum "$ctx/$2" | cut -d' ' -f1) == "$3" ]] || die "$2 does not match its pinned sha256"
}
fetch "https://codeload.github.com/$FORK_REPO/tar.gz/$FORK_COMMIT" fork.tar.gz "$FORK_SHA256"
wheel=${WHEEL_URL##*/}
wheel=${wheel//%2B/+}
fetch "$WHEEL_URL" "$wheel" "$WHEEL_SHA256"
mkdir "$ctx/src"
tar -xzf "$ctx/fork.tar.gz" -C "$ctx/src" --strip-components 1
rm "$ctx/fork.tar.gz"
# --forward: refuse rather than reverse a patch that looks already applied.
patch -d "$ctx/src" -p1 --forward --quiet < image/gb10-sm12x.patch || die "image/gb10-sm12x.patch does not apply"
cp image/Dockerfile image/constraints.txt "$ctx/"

# 3. Build, stamped with the inputs' hash (start.sh checks it).
say "building $IMAGE from fork ${FORK_COMMIT:0:8} on ${BASE_IMAGE##*@}"
docker build --pull=false -t "$IMAGE" --label "io.github.leo-dcfa.inputs=$INPUTS" \
  --build-arg BASE="$BASE_IMAGE" --build-arg WHEEL="$wheel" "$ctx"

# 4. The result must start with the base's exact layers.
[[ $(layers_of "$IMAGE" | awk -v n="$(wc -l <<< "$base_layers")" 'NR <= n') == "$base_layers" ]] \
  || die "$IMAGE does not start with the base image's layers"
say "built $IMAGE (inputs ${INPUTS:0:12}). Next: ./start.sh"
