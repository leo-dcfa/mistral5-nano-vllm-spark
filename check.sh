#!/usr/bin/env bash
# Smoke-test the running server (tools/check.py): key, listed, reasoning efforts, tool calls (also streamed), image,
# speed.
source "$(dirname "$0")/common.sh"
[[ $# -eq 0 ]] || die "usage: ./check.sh"
API_KEY=$(api_key) VISION=$VISION exec python3 -I tools/check.py "$URL" "$SERVED_NAME"
