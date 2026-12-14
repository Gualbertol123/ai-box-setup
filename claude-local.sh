#!/usr/bin/env bash
# claude-local.sh — run Claude Code on THIS computer against the model on your
# ai-box server (over Tailscale) instead of Anthropic's models. macOS / Linux.
#
# Setup once:
#   1. Install Tailscale here and sign in to the same tailnet as the server.
#   2. Put the values from `sudo ai-box info` on the server either below, or
#      (better — survives re-downloading this script) in ~/.config/ai-box/claude.env:
#         AI_BOX_URL="http://ai-box.your-tailnet.ts.net:8080"
#         AI_BOX_KEY="sk-local-..."
#         MODEL="qwen4"
#         CONTEXT=65536
#   3. chmod +x claude-local.sh, then from your project folder:  ./claude-local.sh
#      Any arguments go straight to claude, e.g.  ./claude-local.sh -p "explain this repo"
#
# Plain `claude` keeps using Anthropic as normal; only this script uses the server.
# Note: Anthropic doesn't support Claude Code on non-Claude models; most things
# work, but some features may not.

AI_BOX_URL="${AI_BOX_URL:-http://ai-box.YOUR-TAILNET.ts.net:8080}"
AI_BOX_KEY="${AI_BOX_KEY:-sk-local-PASTE-YOUR-KEY-HERE}"
MODEL="${MODEL:-qwen4}"          # the server's big-model alias (ai-box info)
CONTEXT="${CONTEXT:-65536}"      # tokens one session may use (ai-box info)

set -euo pipefail
CFG="${XDG_CONFIG_HOME:-$HOME/.config}/ai-box/claude.env"
# shellcheck disable=SC1090
if [[ -f "$CFG" ]]; then . "$CFG"; fi

command -v claude >/dev/null || { echo "Claude Code isn't installed: https://code.claude.com/docs"; exit 1; }
if [[ "$AI_BOX_KEY" == *PASTE* || "$AI_BOX_URL" == *YOUR-TAILNET* ]]; then
  echo "Set AI_BOX_URL and AI_BOX_KEY first (in this script or $CFG)."; exit 1
fi

if ! curl -sf --max-time 10 "$AI_BOX_URL/health" >/dev/null; then
  echo "Can't reach $AI_BOX_URL"
  echo "- Tailscale connected here?          tailscale status"
  echo "- Server on? Wake it:                 ssh <lan-helper> wake-ai-box.sh <MAC>"
  echo "- Model running / still loading?      ssh <you>@ai-box 'sudo ai-box status'"
  exit 1
fi
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H "Authorization: Bearer $AI_BOX_KEY" "$AI_BOX_URL/v1/models")"
[[ "$code" == 200 ]] || { echo "The server rejected the key (HTTP $code). Copy AI_BOX_KEY again from: sudo ai-box info"; exit 1; }

unset ANTHROPIC_API_KEY
export ANTHROPIC_BASE_URL="$AI_BOX_URL"
export ANTHROPIC_AUTH_TOKEN="$AI_BOX_KEY"
export ANTHROPIC_MODEL="$MODEL"
export ANTHROPIC_DEFAULT_OPUS_MODEL="$MODEL"
export ANTHROPIC_DEFAULT_SONNET_MODEL="$MODEL"
export ANTHROPIC_DEFAULT_HAIKU_MODEL="$MODEL"      # also used for background tasks
export CLAUDE_CODE_SUBAGENT_MODEL="$MODEL"
# Claude Code can't detect a local model's window and would assume a huge one:
# tell it, so it compacts the conversation before the server runs out.
export CLAUDE_CODE_MAX_CONTEXT_TOKENS="$CONTEXT"
export CLAUDE_CODE_MAX_OUTPUT_TOKENS="${CLAUDE_CODE_MAX_OUTPUT_TOKENS:-8192}"
export CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS=1    # no Anthropic-only beta fields
export API_TIMEOUT_MS=900000                       # first prompt on a GTX 1080 is slow
export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1  # no telemetry/update checks to Anthropic

exec claude --model "$MODEL" "$@"
