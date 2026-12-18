#!/usr/bin/env bash
# Stop and remove this recipe's container, freeing the GPU and its memory.
# Touches only a container start.sh made (by its label).
source "$(dirname "$0")/common.sh"

if ! docker container inspect "$NAME" >/dev/null 2>&1; then
  ours=$(docker ps -a --filter "label=$LABEL" --format '{{.Names}}' | paste -sd ' ' -)
  say "no container named $NAME${ours:+ (containers from this recipe: $ours; set NAME to stop one)}"
  exit 0
fi
[[ $(docker container inspect -f '{{index .Config.Labels "io.github.leo-dcfa.recipe"}}' "$NAME") == "${LABEL#*=}" ]] \
  || die "$NAME was not started by this recipe; not touching it"
# One command a line: under set -e, a failure on the left of && would not stop the script.
docker stop -t 30 "$NAME" >/dev/null
docker rm "$NAME" >/dev/null
say "stopped $NAME"
