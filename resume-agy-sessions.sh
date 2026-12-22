#!/usr/bin/env bash
# Antigravity (agy) entry point. Scans ANTIGRAVITY_CLI_HOME (default
# ~/.gemini/antigravity-cli) and resumes with `agy --resume <id>`. Shares
# resume-sessions.sh with the Claude and Codex launchers.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export RESUME_PROVIDER="${RESUME_PROVIDER:-agy}"
exec bash "$SCRIPT_DIR/resume-sessions.sh" "$@"
