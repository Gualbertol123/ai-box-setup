# claude-local.ps1 — run Claude Code on THIS PC against the model on your
# ai-box server (over Tailscale) instead of Anthropic's models. Windows PowerShell.
#
# Setup once:
#   1. Install Tailscale here and sign in to the same tailnet as the server.
#   2. Put the values from `sudo ai-box info` on the server either below, or
#      (better) in  %USERPROFILE%\.config\ai-box\claude.env  as lines like:
#         AI_BOX_URL=http://ai-box.your-tailnet.ts.net:8080
#         AI_BOX_KEY=sk-local-...
#         MODEL=qwen4
#         CONTEXT=65536
#   3. From your project folder:
#        powershell -ExecutionPolicy Bypass -File C:\path\to\claude-local.ps1
#      Any arguments go straight to claude.
#
# Plain `claude` keeps using Anthropic as normal; these settings only apply to
# this window. Anthropic doesn't support Claude Code on non-Claude models; most
# things work, but some features may not.

$AiBoxUrl = "http://ai-box.YOUR-TAILNET.ts.net:8080"
$AiBoxKey = "sk-local-PASTE-YOUR-KEY-HERE"
$Model    = "qwen4"     # the server's big-model alias (ai-box info)
$Context  = "65536"     # tokens one session may use (ai-box info)

$cfg = Join-Path $env:USERPROFILE ".config\ai-box\claude.env"
if (Test-Path $cfg) {
    foreach ($line in Get-Content $cfg) {
        if ($line -match '^\s*([A-Z_]+)\s*=\s*"?([^"]*)"?\s*$') {
            switch ($Matches[1]) {
                "AI_BOX_URL" { $AiBoxUrl = $Matches[2] }
                "AI_BOX_KEY" { $AiBoxKey = $Matches[2] }
                "MODEL"      { $Model    = $Matches[2] }
                "CONTEXT"    { $Context  = $Matches[2] }
            }
        }
    }
}

if (-not (Get-Command claude -ErrorAction SilentlyContinue)) {
    Write-Host "Claude Code isn't installed: https://code.claude.com/docs"; exit 1
}
if ($AiBoxKey -like "*PASTE*" -or $AiBoxUrl -like "*YOUR-TAILNET*") {
    Write-Host "Set AI_BOX_URL and AI_BOX_KEY first (in this script or $cfg)."; exit 1
}

try {
    Invoke-WebRequest -Uri "$AiBoxUrl/health" -UseBasicParsing -TimeoutSec 10 | Out-Null
} catch {
    Write-Host "Can't reach $AiBoxUrl"
    Write-Host "- Tailscale connected on this PC?    tailscale status"
    Write-Host "- Server on and model loaded?        ssh you@ai-box 'sudo ai-box status'"
    exit 1
}
try {
    Invoke-WebRequest -Uri "$AiBoxUrl/v1/models" -UseBasicParsing -TimeoutSec 10 `
        -Headers @{ Authorization = "Bearer $AiBoxKey" } | Out-Null
} catch {
    Write-Host "The server rejected the key. Copy AI_BOX_KEY again from: sudo ai-box info"; exit 1
}

Remove-Item Env:ANTHROPIC_API_KEY -ErrorAction SilentlyContinue
$env:ANTHROPIC_BASE_URL             = $AiBoxUrl
$env:ANTHROPIC_AUTH_TOKEN           = $AiBoxKey
$env:ANTHROPIC_MODEL                = $Model
$env:ANTHROPIC_DEFAULT_OPUS_MODEL   = $Model
$env:ANTHROPIC_DEFAULT_SONNET_MODEL = $Model
$env:ANTHROPIC_DEFAULT_HAIKU_MODEL  = $Model     # also used for background tasks
$env:CLAUDE_CODE_SUBAGENT_MODEL     = $Model
# Tell Claude Code the real window so it compacts before the server runs out.
$env:CLAUDE_CODE_MAX_CONTEXT_TOKENS = $Context
if (-not $env:CLAUDE_CODE_MAX_OUTPUT_TOKENS) { $env:CLAUDE_CODE_MAX_OUTPUT_TOKENS = "8192" }
$env:CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS   = "1"
$env:API_TIMEOUT_MS                           = "900000"   # first prompt on a GTX 1080 is slow
$env:CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = "1"

claude --model $Model @args
