#!/usr/bin/env zsh
# ~/.claude/scripts/claude-smart-switch.sh
#
# Auto-switches between Claude Max (OAuth) and API key based on session limits.
#
# How it works:
#   - Default: runs Claude with Max subscription (no API key)
#   - On limit hit (auto-detected or manual): switches to API key mode
#   - After MAX_SESSION_SECONDS (default 5h), auto-resets back to Max
#
# Setup:
#   1. Set CLAUDE_API_KEY in your shell profile
#   2. Add alias to ~/.zshrc:
#        alias claude='/Users/wallon/.claude/scripts/claude-smart-switch.sh'
#
# Manual commands:
#   claude --sw-use-api     Force switch to API mode now
#   claude --sw-use-max     Force switch back to Max mode
#   claude --sw-status      Show current mode and time until reset

# ── Config ────────────────────────────────────────────────────────────────────
CLAUDE_BIN="/opt/homebrew/bin/claude"
CLAUDE_DEFAULT_FLAGS=(--dangerously-skip-permissions)
STATE_FILE="${HOME}/.claude/session-switch-state.json"
MAX_SESSION_SECONDS=$(( 5 * 3600 ))   # Claude Max resets every 5 hours

# Your API key — stored as CLAUDE_FALLBACK_API_KEY so it doesn't auto-activate API billing
API_KEY="${CLAUDE_FALLBACK_API_KEY:-${CLAUDE_API_KEY:-}}"

# Error patterns that indicate a session/usage limit was hit
LIMIT_PATTERNS="(usage limit|session limit|rate limit|overloaded|429|too many requests|Claude usage limit reached)"

# ── Colors ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()    { print -P "%F{yellow}[switch]%f $*" >&2; }
ok()      { print -P "%F{green}[switch]%f $*" >&2; }
err()     { print -P "%F{red}[switch]%f $*" >&2; }

# ── State helpers ─────────────────────────────────────────────────────────────
_now() { date +%s; }

_read_state() {
  if [[ -f "$STATE_FILE" ]]; then
    cat "$STATE_FILE"
  else
    printf '{"mode":"max","limit_hit_at":0}'
  fi
}

_write_state() {
  local mode=$1 ts=$2
  printf '{"mode":"%s","limit_hit_at":%d}\n' "$mode" "$ts" > "$STATE_FILE"
}

_get_field() {
  local json=$1 field=$2
  python3 -c "import json,sys; print(json.loads('$json')['$field'])"
}

# ── Mode resolution ───────────────────────────────────────────────────────────
_current_mode() {
  local state mode limit_hit_at elapsed remaining

  state=$(_read_state)
  mode=$(_get_field "$state" mode)
  limit_hit_at=$(_get_field "$state" limit_hit_at)

  if [[ "$mode" == "api" ]]; then
    elapsed=$(( $(_now) - limit_hit_at ))
    if (( elapsed >= MAX_SESSION_SECONDS )); then
      ok "Claude Max session has reset (was locked for ~$(( elapsed / 60 ))m). Switching back to Max."
      _write_state "max" 0
      echo "max"
    else
      remaining=$(( MAX_SESSION_SECONDS - elapsed ))
      info "API mode active. Max resets in ~$(( remaining / 60 ))m $(( remaining % 60 ))s."
      echo "api"
    fi
  else
    echo "max"
  fi
}

# ── Switch functions ──────────────────────────────────────────────────────────
_switch_to_api() {
  if [[ -z "$API_KEY" ]]; then
    err "CLAUDE_API_KEY is not set. Add it to ~/.zshrc:"
    err "  export CLAUDE_API_KEY='sk-ant-...'"
    return 1
  fi
  info "Switching to API key mode (Max session limit hit)."
  _write_state "api" "$(_now)"
}

_switch_to_max() {
  ok "Switched back to Claude Max mode."
  _write_state "max" 0
}

# ── Run claude ────────────────────────────────────────────────────────────────
_run_max() {
  # Remove any API key override so OAuth (Max) is used
  env -u ANTHROPIC_API_KEY "$CLAUDE_BIN" "${CLAUDE_DEFAULT_FLAGS[@]}" "$@"
}

_run_api() {
  ANTHROPIC_API_KEY="$API_KEY" "$CLAUDE_BIN" "${CLAUDE_DEFAULT_FLAGS[@]}" "$@"
}

# Non-interactive mode: capture output to detect limit errors, then retry
_run_with_fallback() {
  local tmpout
  tmpout=$(mktemp)
  local exit_code=0

  env -u ANTHROPIC_API_KEY "$CLAUDE_BIN" "${CLAUDE_DEFAULT_FLAGS[@]}" "$@" 2>&1 | tee "$tmpout"
  exit_code=${pipestatus[1]}

  if grep -qiE "$LIMIT_PATTERNS" "$tmpout" 2>/dev/null; then
    rm -f "$tmpout"
    _switch_to_api || return 1
    info "Retrying with API key..."
    _run_api "$@"
  else
    rm -f "$tmpout"
    return $exit_code
  fi
}

# ── Status ────────────────────────────────────────────────────────────────────
_show_status() {
  local state mode limit_hit_at elapsed remaining
  state=$(_read_state)
  mode=$(_get_field "$state" mode)
  limit_hit_at=$(_get_field "$state" limit_hit_at)

  echo ""
  if [[ "$mode" == "api" ]]; then
    elapsed=$(( $(_now) - limit_hit_at ))
    remaining=$(( MAX_SESSION_SECONDS - elapsed ))
    printf "${CYAN}Mode:${NC}    API key (ANTHROPIC_API_KEY)\n"
    printf "${CYAN}Reason:${NC}  Claude Max session limit\n"
    printf "${CYAN}Resets:${NC}  ~%dm %ds (at %s)\n" \
      $(( remaining / 60 )) $(( remaining % 60 )) \
      "$(date -r $(( limit_hit_at + MAX_SESSION_SECONDS )) '+%H:%M:%S')"
  else
    printf "${GREEN}Mode:${NC}    Claude Max (OAuth)\n"
    printf "${GREEN}API key:${NC} %s\n" "${API_KEY:+set (ready as fallback)}"
    [[ -z "$API_KEY" ]] && printf "${YELLOW}Warning:${NC} CLAUDE_API_KEY not set — no fallback available\n"
  fi
  echo ""
}

# ── Main ──────────────────────────────────────────────────────────────────────
case "${1:-}" in
  --sw-use-api)
    _switch_to_api
    ;;
  --sw-use-max)
    _switch_to_max
    ;;
  --sw-status)
    _show_status
    ;;
  *)
    mode=$(_current_mode)

    if [[ "$mode" == "api" ]]; then
      _run_api "$@"
    else
      # Check if non-interactive (has -p / --print flag) for auto-detection
      if [[ " $* " =~ " -p " ]] || [[ " $* " =~ " --print " ]]; then
        _run_with_fallback "$@"
      else
        # Interactive: run Max directly; user can --sw-use-api manually if limit hit
        _run_max "$@"
      fi
    fi
    ;;
esac
