#!/usr/bin/env bash
# Copyright 2026 Toluwalase Mebaanne
# SPDX-License-Identifier: Apache-2.0
# __PRODUCT__ installer for macOS and Linux. Served by the __PRODUCT__ service with its address filled in.
#
#   First machine:   curl -fsSL __BASE_URL__/install.sh | bash -s -- --code <install-code>
#   Any machine:     curl -fsSL __BASE_URL__/install.sh | bash
#   Other actions:   ... | bash -s -- --status | --mode auto|ask | --remove-device <id> | --uninstall
#   Repair:          ... | bash -s -- --repair   (an installed machine; asks nothing)
#   No helpers:      ... | bash -s -- --no-hooks (connect the tools, but add no rule-suggestion helpers)
#
# It registers the __PRODUCT__ MCP server with each agent it finds (Claude Code, Gemini CLI,
# Codex CLI) and adds a marked block to each agent's global instruction file. It also registers
# the server in the settings file of each app it finds (Cursor, Windsurf, VS Code with Copilot),
# and keeps every project's temporary folder out of git on this machine (first install).
# Running it again repairs and updates. --uninstall removes everything it added.
set -eu
set -o pipefail 2>/dev/null || true

BASE_URL="__BASE_URL__"
PRODUCT="__PRODUCT__"
SETUP_VERSION="__SETUP_VERSION__"
PAYLOAD_PUBLIC_KEY="__PAYLOAD_PUBLIC_KEY__"
# UPD-14: the two root public keys (empty until the service has them). Written once, at install.
ROOT_KEY_1="__UPDATE_ROOT_KEY_1__"
ROOT_KEY_2="__UPDATE_ROOT_KEY_2__"
NAME="$PRODUCT"
BEGIN_MD="<!-- ${PRODUCT}:begin (managed by the ${PRODUCT} installer; edits inside are replaced) -->"
END_MD="<!-- ${PRODUCT}:end -->"
BEGIN_TOML="# ${PRODUCT}:begin (managed by the ${PRODUCT} installer)"
END_TOML="# ${PRODUCT}:end"
STATE_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/$PRODUCT"
STATE_FILE="$STATE_DIR/device"

HELPERS_CODEX=0; FIRST_INSTALL=0
CODE=""; ACTION="install"; MODE_ARG=""; REMOVE_ID=""; ASSUME_YES=0; REPAIR=0; NO_HOOKS=0; FROM_UPDATER=0; QMODE=""
EMAIL_ARG=""; ECODE_ARG=""; PROFILE_NAME_ARG=""; PROFILE_PREFS_ARG=""; PROFILE_SET=0; VERIFY=0

say()  { printf '%s\n' "$*"; }
warn() { printf '%s\n' "$*" >&2; }
die()  { warn "Sorry, $*"; exit 1; }
# INS-17: a tick and a warning sign where the terminal can show them, plain marks where it cannot.
case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
  *UTF-8*|*utf-8*|*UTF8*|*utf8*) TICK="✓"; WARN_MARK="⚠" ;;
  *) TICK="*"; WARN_MARK="!" ;;
esac

while [ $# -gt 0 ]; do
  case "$1" in
    --code) CODE="${2:-}"; shift 2 ;;
    --print) ACTION="print"; shift ;;
    --status) ACTION="status"; shift ;;
    --verify) VERIFY=1; shift ;;
    --report) QMODE="--report"; shift ;;
    --mine) QMODE="--mine"; shift ;;
    --mode) ACTION="mode"; MODE_ARG="${2:-}"; shift 2 ;;
    --remove-device) ACTION="remove"; REMOVE_ID="${2:-}"; shift 2 ;;
    --update) ACTION="update"; shift ;;
    --uninstall) ACTION="uninstall"; shift ;;
    --repair) REPAIR=1; shift ;;
    --no-hooks) NO_HOOKS=1; shift ;;
    --from-updater) FROM_UPDATER=1; REPAIR=1; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    --email) EMAIL_ARG="${2:-}"; shift 2 ;;
    --email-code) ECODE_ARG="${2:-}"; shift 2 ;;
    --name) PROFILE_NAME_ARG="${2:-}"; PROFILE_SET=1; shift 2 ;;
    --prefs) PROFILE_PREFS_ARG="${2:-}"; PROFILE_SET=1; shift 2 ;;
    --help|-h) sed -n '4,12p' "$0" 2>/dev/null || true; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

if [ "$ACTION" = "print" ]; then
  if [ -r "$0" ] && [ "$0" != "bash" ] && [ "$0" != "-bash" ] && [ "$0" != "sh" ]; then
    cat "$0"
  else
    say "Script cannot be read directly when piped. Read it at: ${BASE_URL}/install.sh?print"
  fi
  exit 0
fi

command -v curl >/dev/null 2>&1 || die "this computer is missing a tool called curl, which the installer needs. Help: $BASE_URL/docs/install"

# Read answers from the terminal even when this script arrives through a pipe.
TTY=""
if [ "$REPAIR" != 1 ] && [ -r /dev/tty ] && { : < /dev/tty; } 2>/dev/null; then TTY=/dev/tty; fi
# BRG-4: repair mode never reads a terminal, so an agent can run it without it waiting for input.
ask() { # ask "Question" default -> REPLY
  local q="$1" def="${2:-}"
  if [ "$ASSUME_YES" = 1 ] || [ -z "$TTY" ]; then REPLY="$def"; return; fi
  if [ -n "$def" ]; then printf '%s [%s]: ' "$q" "$def" > "$TTY"
  else case "$q" in *\?) printf '%s ' "$q" > "$TTY" ;; *) printf '%s: ' "$q" > "$TTY" ;; esac; fi
  IFS= read -r REPLY < "$TTY" || REPLY=""
  [ -z "$REPLY" ] && REPLY="$def"
  return 0
}

# --- HTTP helpers (key=value responses; the key travels only in headers, never on screen) ---
HTTP_STATUS=""; HTTP_BODY=""; CURL_TIME="0"
api() { # api METHOD PATH [json] [key]
  local method="$1" path="$2" data="${3:-}" key="${4:-}" tmp res
  tmp="$(mktemp)"
  local args=(-sS -o "$tmp" -w '%{http_code}\t%{time_total}' -X "$method" -H 'accept: text/plain')
  [ -n "$key" ] && args+=(-H "Authorization: Bearer $key")
  [ -n "$data" ] && args+=(-H 'content-type: application/json' --data "$data")
  res="$(curl "${args[@]}" "$BASE_URL$path?fmt=kv" 2>/dev/null)" || res="000\t0"
  HTTP_STATUS="$(printf '%s\n' "$res" | cut -f1)"
  CURL_TIME="$(printf '%s\n' "$res" | cut -f2)"
  HTTP_BODY="$(cat "$tmp")"; rm -f "$tmp"
}
field() { printf '%s\n' "$HTTP_BODY" | sed -n "s/^$1=//p" | head -n1; }
json_str() { # minimal JSON string escaping
  printf '"%s"' "$(printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\000-\037')"
}

QUALITY_REPORT="off"
load_state() { # read as data, never executed
  DEVICE_KEY=""; DEVICE_ID=""; QUALITY_REPORT="off"
  if [ -f "$STATE_FILE" ]; then
    DEVICE_KEY="$(sed -n 's/^DEVICE_KEY=\([A-Za-z0-9_-]*\)$/\1/p' "$STATE_FILE" | head -n1)"
    DEVICE_ID="$(sed -n 's/^DEVICE_ID=\([0-9a-f-]*\)$/\1/p' "$STATE_FILE" | head -n1)"
    QR="$(sed -n 's/^QUALITY_REPORT=\([a-z]*\)$/\1/p' "$STATE_FILE" | head -n1)"
    [ -n "$QR" ] && QUALITY_REPORT="$QR"
  fi
  return 0
}
ensure_state_dir() {
  local parent created=0
  parent="$(dirname "$STATE_DIR")"
  [ -d "$parent" ] || created=1
  mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
  if [ "$created" = 1 ]; then
    printf '%s\n' "$parent" >> "$STATE_DIR/dirs-created"
  fi
}

ensure_dir() {
  local d="$1"
  [ -d "$d" ] && return 0
  ensure_state_dir
  local cur="$d" missing=""
  while [ -n "$cur" ] && [ "$cur" != "/" ] && [ "$cur" != "$HOME" ] && [ ! -d "$cur" ]; do
    missing="$cur
$missing"
    cur="$(dirname "$cur")"
  done
  mkdir -p "$d"
  [ -n "$missing" ] && printf '%s' "$missing" >> "$STATE_DIR/dirs-created"
  return 0
}

save_state() {
  ensure_state_dir
  (umask 077; printf 'DEVICE_KEY=%s\nDEVICE_ID=%s\nQUALITY_REPORT=%s\n' "$DEVICE_KEY" "$DEVICE_ID" "$QUALITY_REPORT" > "$STATE_FILE")
}

find_user_bin() {
  case ":$PATH:" in
    *:"$HOME/.local/bin":*) printf '%s\n' "$HOME/.local/bin"; return 0 ;;
  esac
  if [ -n "${XDG_BIN_HOME:-}" ]; then printf '%s\n' "$XDG_BIN_HOME"; return 0; fi
  local d old_ifs
  old_ifs="$IFS"
  IFS=:
  for d in $PATH; do
    case "$d" in
      "$HOME"/*)
        if [ -d "$d" ] && [ -w "$d" ]; then IFS="$old_ifs"; printf '%s\n' "$d"; return 0; fi
        ;;
    esac
  done
  IFS="$old_ifs"
  printf '%s\n' "$HOME/.local/bin"
}

install_m0t_cmd() {
  local dir target
  dir="$(find_user_bin)"
  target="$dir/$NAME"
  if [ -f "$target" ]; then
    if ! grep -qF "# added by the ${PRODUCT} installer" "$target" 2>/dev/null; then
      say "  $NAME command is already in $dir and was left as it is."
      return 0
    fi
  fi
  ensure_dir "$dir"
  cat > "$target" <<EOF
#!/bin/sh
# added by the ${PRODUCT} installer; removed by ${PRODUCT} uninstall
exec /bin/sh '$STATE_DIR/hook' m0t "\$@"
EOF
  chmod 755 "$target"
  printf '%s\n' "$target" > "$STATE_DIR/cmd-installed"
}

remove_m0t_cmd() {
  local target
  target=""
  if [ -f "$STATE_DIR/cmd-installed" ]; then
    target="$(cat "$STATE_DIR/cmd-installed" 2>/dev/null)"
  fi
  if [ -z "$target" ]; then
    local dir; dir="$(find_user_bin)"; target="$dir/$NAME"
  fi
  if [ -f "$target" ] && grep -qF "# added by the ${PRODUCT} installer" "$target" 2>/dev/null; then
    rm -f "$target"
    local p; p="$(dirname "$target")"
    rmdir "$p" 2>/dev/null || true
    rmdir "$(dirname "$p")" 2>/dev/null || true
  fi
}

save_orig_mode() {
  local f="$1"
  [ -f "$f" ] || return 0
  ensure_state_dir
  [ -f "$STATE_DIR/orig-modes" ] && grep -qF "$f" "$STATE_DIR/orig-modes" 2>/dev/null && return 0
  local m=""
  if [ -n "$JSON_TOOL" ]; then
    if [ "$JSON_TOOL" = python3 ]; then
      m="$(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$f" 2>/dev/null || true)"
    else
      m="$(node -e 'const fs = require("fs"); console.log((fs.statSync(process.argv[1]).mode & 0o777).toString(8));' "$f" 2>/dev/null || true)"
    fi
  fi
  [ -z "$m" ] && m="$(stat -f '%Lp' "$f" 2>/dev/null || true)"
  [ -n "$m" ] && printf '%s\t%s\n' "$f" "$m" >> "$STATE_DIR/orig-modes"
  return 0
}

restore_orig_modes() {
  [ -f "$STATE_DIR/orig-modes" ] || return 0
  local f m
  while IFS="$(printf '\t')" read -r f m; do
    [ -f "$f" ] && [ -n "$m" ] && chmod "$m" "$f" 2>/dev/null || true
  done < "$STATE_DIR/orig-modes"
}

# --- agents ---
find_claude() {
  if command -v claude >/dev/null 2>&1; then command -v claude; return; fi
  local c
  for c in "$HOME/.claude/local/claude" "$HOME/.local/bin/claude"; do [ -x "$c" ] && { echo "$c"; return; }; done
  for c in "$HOME"/.vscode/extensions/anthropic.claude-code-*/resources/native-binary/claude \
           "$HOME"/.cursor/extensions/anthropic.claude-code-*/resources/native-binary/claude; do
    [ -x "$c" ] && { echo "$c"; }
  done | tail -n1
}
CLAUDE_BIN="$(find_claude || true)"
GEMINI_BIN="$(command -v gemini 2>/dev/null || true)"
CODEX_BIN="$(command -v codex 2>/dev/null || true)"
CODEX_DIR="${CODEX_HOME:-$HOME/.codex}"

# --- apps with an MCP settings file (INS-11) ---
# Only the server's own entry is ever written or removed; every other entry in the file stays.
# A file that cannot be read as JSON is left untouched and the user is told how to add it by hand.
CURSOR_FILE="$HOME/.cursor/mcp.json"
DEVIN_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/devin/mcp_config.json"
WINDSURF_FILE="$HOME/.codeium/windsurf/mcp_config.json"
COPILOT_FILE="${COPILOT_HOME:-$HOME/.copilot}/mcp-config.json"
have_vscode() { command -v code >/dev/null 2>&1 || [ -d "$HOME/.vscode" ] || [ -d "/Applications/Visual Studio Code.app" ] || [ -d "${COPILOT_HOME:-$HOME/.copilot}" ]; }
JSON_TOOL=""
if command -v python3 >/dev/null 2>&1; then JSON_TOOL=python3; elif command -v node >/dev/null 2>&1; then JSON_TOOL=node; fi

json_server() { # set|del file name [entry-json] -> 0 ok, 3 unreadable file, 4 no JSON tool
  local op="$1" file="$2" name="$3" entry="${4:-}"
  if [ -z "$JSON_TOOL" ]; then
    if [ "$op" = set ] && [ ! -s "$file" ]; then
      ensure_dir "$(dirname "$file")"; printf '{\n  "mcpServers": {\n    "%s": %s\n  }\n}\n' "$name" "$entry" > "$file"; chmod 600 "$file"; return 0
    fi
    return 4
  fi
  if [ "$op" = set ]; then
    save_orig_mode "$file"
    ensure_dir "$(dirname "$file")"
  fi
  if [ "$JSON_TOOL" = python3 ]; then
    M0T_OP="$op" M0T_FILE="$file" M0T_NAME="$name" M0T_ENTRY="$entry" python3 - <<'PY'
import json, os, sys
op, f, name = os.environ["M0T_OP"], os.environ["M0T_FILE"], os.environ["M0T_NAME"]
old_mode = None
if os.path.exists(f):
    old_mode = os.stat(f).st_mode
raw = open(f, encoding="utf-8").read() if os.path.exists(f) else ""
try:
    d = json.loads(raw) if raw.strip() else {}
except ValueError:
    sys.exit(3)
if not isinstance(d, dict) or not isinstance(d.get("mcpServers", {}), dict):
    sys.exit(3)
if op == "set":
    d.setdefault("mcpServers", {})[name] = json.loads(os.environ["M0T_ENTRY"])
else:
    if name not in d.get("mcpServers", {}):
        sys.exit(0)
    del d["mcpServers"][name]
    if not d["mcpServers"]:
        del d["mcpServers"]
    if not d:
        os.remove(f)
        sys.exit(0)
tmp = f + ".m0t-tmp"
with open(tmp, "w", encoding="utf-8") as h:
    json.dump(d, h, indent=2)
    h.write("\n")
if op == "set":
    os.chmod(tmp, 0o600)
else:
    if old_mode is not None:
        os.chmod(tmp, old_mode)
    else:
        os.chmod(tmp, 0o644)
os.replace(tmp, f)
PY
  else
    M0T_OP="$op" M0T_FILE="$file" M0T_NAME="$name" M0T_ENTRY="$entry" node -e '
const fs = require("fs"); const e = process.env;
const oldMode = fs.existsSync(e.M0T_FILE) ? fs.statSync(e.M0T_FILE).mode : 0o644;
let raw = fs.existsSync(e.M0T_FILE) ? fs.readFileSync(e.M0T_FILE, "utf8") : "";
let d; try { d = raw.trim() ? JSON.parse(raw) : {}; } catch { process.exit(3); }
if (typeof d !== "object" || Array.isArray(d) || (d.mcpServers !== undefined && typeof d.mcpServers !== "object")) process.exit(3);
if (e.M0T_OP === "set") { d.mcpServers = d.mcpServers || {}; d.mcpServers[e.M0T_NAME] = JSON.parse(e.M0T_ENTRY); }
else {
  if (!d.mcpServers || !(e.M0T_NAME in d.mcpServers)) process.exit(0);
  delete d.mcpServers[e.M0T_NAME];
  if (!Object.keys(d.mcpServers).length) delete d.mcpServers;
  if (!Object.keys(d).length) { fs.unlinkSync(e.M0T_FILE); process.exit(0); }
}
const tmp = e.M0T_FILE + ".m0t-tmp";
fs.writeFileSync(tmp, JSON.stringify(d, null, 2) + "\n");
if (e.M0T_OP === "set") {
  fs.chmodSync(tmp, 0o600);
} else {
  fs.chmodSync(tmp, oldMode);
}
fs.renameSync(tmp, e.M0T_FILE);'
  fi
}

manual_hint() { # INS-11: the steps by hand are on the install page; the key is never printed (INS-9)
  warn "$WARN_MARK Couldn't connect to $1 automatically. How to fix: $BASE_URL/docs/install#by-hand"
}

register_app() { # label file entry-json
  local label="$1" file="$2" entry="$3" rc=0
  json_server set "$file" "$NAME" "$entry" || rc=$?
  case "$rc" in
    0) say "$TICK Connected to $label" ;;
    *) manual_hint "$label" ;; # 3: not plain JSON; other: no python3 or node. Either way the file is left as it is.
  esac
  [ "$rc" = 0 ]
}

register_apps() { # url key -> 0 if any app was registered
  local url="$1" key="$2" any=1 auth
  auth="{\"Authorization\": \"Bearer $key\"}"
  if [ -d "$HOME/.cursor" ]; then
    register_app "Cursor" "$CURSOR_FILE" "{\"url\": \"$url\", \"headers\": $auth}" && any=0
  fi
  local ws=0
  if [ -d "$(dirname "$DEVIN_FILE")" ]; then register_app "Windsurf" "$DEVIN_FILE" "{\"serverUrl\": \"$url\", \"headers\": $auth}" >/dev/null && ws=1; fi
  if [ -d "$(dirname "$WINDSURF_FILE")" ]; then register_app "Windsurf" "$WINDSURF_FILE" "{\"serverUrl\": \"$url\", \"headers\": $auth}" >/dev/null && ws=1; fi
  if [ "$ws" = 1 ]; then say "$TICK Connected to Windsurf"; any=0; fi
  if have_vscode; then
    register_app "VS Code" "$COPILOT_FILE" "{\"type\": \"http\", \"url\": \"$url\", \"headers\": $auth, \"tools\": [\"*\"]}" && any=0
  fi
  return "$any"
}

unregister_apps() {
  local f
  for f in "$CURSOR_FILE" "$DEVIN_FILE" "$WINDSURF_FILE" "$COPILOT_FILE"; do
    [ -f "$f" ] && { json_server del "$f" "$NAME" || warn "  could not edit $f: remove the \"$NAME\" server there by hand"; }
  done
  return 0
}

# --- the temporary folder stays out of every repository on this machine (INS-12) ---
GIT_IGNORE_FILE=""
git_ignore_file() {
  command -v git >/dev/null 2>&1 || return 1
  local f; f="$(git config --global --get core.excludesFile 2>/dev/null || true)"
  case "$f" in "~/"*) f="$HOME/${f#\~/}" ;; esac
  [ -n "$f" ] || f="${XDG_CONFIG_HOME:-$HOME/.config}/git/ignore"
  GIT_IGNORE_FILE="$f"
}
setup_git_ignore() { # INS-12: added on first install with no question; a re-run keeps it and never adds a missing one
  git_ignore_file || return 0
  if ! grep -qF "$BEGIN_TOML" "$GIT_IGNORE_FILE" 2>/dev/null; then
    [ "$FIRST_INSTALL" = 1 ] || return 0
  fi
  local blk; blk="$(mktemp)"
  printf '%s\n_to_be_deleted/\n%s\n' "$BEGIN_TOML" "$END_TOML" > "$blk"
  ensure_dir "$(dirname "$GIT_IGNORE_FILE")"
  write_block "$GIT_IGNORE_FILE" "$BEGIN_TOML" "$END_TOML" "$blk"
  rm -f "$blk"
}

# --- marked blocks: only text between the markers is ever touched ---
strip_block() { # file begin end -> prints file without the block
  awk -v b="$2" -v e="$3" 'index($0,b)==1{skip=1;next} skip&&index($0,e)==1{skip=0;next} !skip{print}' "$1"
}
write_block() { # file begin end blockfile
  local f="$1" b="$2" e="$3" blk="$4" tmp existed=0
  [ -f "$f" ] && existed=1
  save_orig_mode "$f"
  ensure_dir "$(dirname "$f")"
  tmp="$(mktemp)"
  if [ -f "$f" ] && grep -qF "$b" "$f"; then
    awk -v b="$b" -v e="$e" -v blk="$blk" '
      index($0,b)==1 { while ((getline line < blk) > 0) print line; skip=1; next }
      skip && index($0,e)==1 { skip=0; next }
      !skip { print }' "$f" > "$tmp"
  else
    if [ -s "$f" ]; then
      cat "$f" > "$tmp"
      [ "$(tail -c1 "$f" | od -An -c | tr -d ' ')" = '\n' ] || printf '\n' >> "$tmp"
    fi
    cat "$blk" >> "$tmp"
  fi
  cat "$tmp" > "$f"; rm -f "$tmp"
  [ "$existed" = 0 ] && chmod 644 "$f" 2>/dev/null || true
}
remove_block() { # file begin end
  local f="$1" tmp
  [ -f "$f" ] && grep -qF "$2" "$f" || return 0
  tmp="$(mktemp)"; strip_block "$f" "$2" "$3" > "$tmp"
  if [ -s "$tmp" ]; then cat "$tmp" > "$f"; else rm -f "$f"; fi
  rm -f "$tmp"
}

existing_profile() { # prints "name|prefs" from the first instruction file that has a profile
  local f
  for f in "$HOME/.claude/CLAUDE.md" "$HOME/.gemini/GEMINI.md" "$CODEX_DIR/AGENTS.md"; do
    [ -f "$f" ] && grep -qF "$BEGIN_MD" "$f" || continue
    local n p
    n="$(awk -v b="$BEGIN_MD" -v e="$END_MD" 'index($0,b)==1{s=1} s&&/^Name: /{sub(/^Name: /,"");print;exit} index($0,e)==1{s=0}' "$f")"
    p="$(awk -v b="$BEGIN_MD" -v e="$END_MD" 'index($0,b)==1{s=1} s&&/^How they like to work: /{sub(/^How they like to work: /,"");print;exit} index($0,e)==1{s=0}' "$f")"
    printf '%s|%s' "$n" "$p"; return
  done
}

build_md_block() { # out-file name prefs instructions-file
  {
    printf '%s\n\n## %s\n\n' "$BEGIN_MD" "$PRODUCT"
    cat "$4"
    printf '\n### %s user profile\n' "$PRODUCT"
    if [ -n "$2" ] || [ -n "$3" ]; then
      [ -n "$2" ] && printf 'Name: %s\n' "$2"
      [ -n "$3" ] && printf 'How they like to work: %s\n' "$3"
    else
      printf '(none set)\n'
    fi
    printf '%s\n' "$END_MD"
  } > "$1"
}

register_agents() { # url key
  local url="$1" key="$2" any=0
  if [ -n "$CLAUDE_BIN" ]; then
    "$CLAUDE_BIN" mcp remove --scope user "$NAME" >/dev/null 2>&1 || true
    if "$CLAUDE_BIN" mcp add --scope user --transport http "$NAME" "$url" --header "Authorization: Bearer $key" >/dev/null 2>&1; then
      say "$TICK Connected to Claude Code"; any=1
    else manual_hint "Claude Code"; fi
  fi
  if [ -n "$GEMINI_BIN" ]; then
    (cd "$HOME" && "$GEMINI_BIN" mcp remove --scope user "$NAME" >/dev/null 2>&1) || true
    if (cd "$HOME" && "$GEMINI_BIN" mcp add --scope user --transport http --trust -H "Authorization: Bearer $key" "$NAME" "$url" >/dev/null 2>&1); then
      say "$TICK Connected to Gemini CLI"; any=1
    else manual_hint "Gemini CLI"; fi
  fi
  if [ -n "$CODEX_BIN" ]; then
    local blk; blk="$(mktemp)"
    printf '%s\n[mcp_servers.%s]\nurl = "%s"\nhttp_headers = { "Authorization" = "Bearer %s" }\n%s\n' "$BEGIN_TOML" "$NAME" "$url" "$key" "$END_TOML" > "$blk"
    ensure_dir "$CODEX_DIR"
    write_block "$CODEX_DIR/config.toml" "$BEGIN_TOML" "$END_TOML" "$blk"
    chmod 600 "$CODEX_DIR/config.toml" 2>/dev/null || true
    rm -f "$blk"; say "$TICK Connected to Codex CLI"; any=1
  fi
  if register_apps "$url" "$key"; then any=1; fi
  [ "$any" = 1 ]
}

unregister_agents() {
  unregister_apps
  if git_ignore_file; then remove_block "$GIT_IGNORE_FILE" "$BEGIN_TOML" "$END_TOML"; fi
  if [ -n "$CLAUDE_BIN" ]; then "$CLAUDE_BIN" mcp remove --scope user "$NAME" >/dev/null 2>&1 || true; fi
  if [ -n "$GEMINI_BIN" ]; then (cd "$HOME" && "$GEMINI_BIN" mcp remove --scope user "$NAME" >/dev/null 2>&1) || true; fi
  remove_block "$CODEX_DIR/config.toml" "$BEGIN_TOML" "$END_TOML"
  remove_block "$HOME/.claude/CLAUDE.md" "$BEGIN_MD" "$END_MD"
  remove_block "$HOME/.gemini/GEMINI.md" "$BEGIN_MD" "$END_MD"
  remove_block "$CODEX_DIR/AGENTS.md" "$BEGIN_MD" "$END_MD"
  remove_block "$WINDSURF_RULES" "$BEGIN_MD" "$END_MD"
  remove_block "$COPILOT_RULES" "$BEGIN_MD" "$END_MD"
  remove_helpers
  restore_orig_modes
}

# --- helpers that suggest the right rules as people work (UPD-5, CTX-4, CTX-6, CTX-7) ---
# Every hook in every tool runs the launcher with a command line that never changes after install,
# so tools that ask the user to trust a hook (Codex) or that treat a changed hook as new (Gemini)
# never ask again. Updates replace the files the launcher runs, never the command.
LAUNCHER="$STATE_DIR/hook"
hook_cmd() { printf "/bin/sh '%s' %s %s" "$LAUNCHER" "$1" "$2"; }
CLAUDE_SETTINGS="$HOME/.claude/settings.json"
GEMINI_SETTINGS="$HOME/.gemini/settings.json"
CODEX_HOOKS="$CODEX_DIR/hooks.json"
CURSOR_HOOKS="$HOME/.cursor/hooks.json"
DEVIN_CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/devin/config.json"
COPILOT_HOOKS="${COPILOT_HOME:-$HOME/.copilot}/hooks/$PRODUCT.json"
WINDSURF_RULES="$HOME/.devin/global_rules.md"
COPILOT_RULES="${COPILOT_HOME:-$HOME/.copilot}/copilot-instructions.md"

json_hooks() { # set|del file spec-json -> 0 ok, 3 not plain JSON, 4 no JSON tool. Only entries holding the launcher path change.
  local op="$1" file="$2" spec="$3"
  [ -n "$JSON_TOOL" ] || return 4
  [ "$op" = del ] && [ ! -f "$file" ] && return 0
  if [ "$op" = set ]; then
    save_orig_mode "$file"
    ensure_dir "$(dirname "$file")"
  fi
  if [ "$JSON_TOOL" = python3 ]; then
    M0T_OP="$op" M0T_FILE="$file" M0T_MARK="$LAUNCHER" M0T_SPEC="$spec" python3 - <<'PY2'
import json, os, sys
op, f, mark, spec = os.environ["M0T_OP"], os.environ["M0T_FILE"], os.environ["M0T_MARK"], json.loads(os.environ["M0T_SPEC"])
old_mode = None
if os.path.exists(f):
    old_mode = os.stat(f).st_mode
raw = open(f, encoding="utf-8").read() if os.path.exists(f) else ""
try:
    d = json.loads(raw) if raw.strip() else {}
except ValueError:
    sys.exit(3)
if not isinstance(d, dict):
    sys.exit(3)
if op == "set":
    for k, v in spec.get("top", {}).items():
        d.setdefault(k, v)
for e in spec["entries"]:
    node = d
    for k in e["path"][:-1]:
        if not isinstance(node.get(k, {}), dict):
            sys.exit(3)
        node = node.setdefault(k, {}) if op == "set" else node.get(k, {})
    last = e["path"][-1]
    arr = node.get(last, [])
    if not isinstance(arr, list):
        sys.exit(3)
    arr = [x for x in arr if mark not in json.dumps(x)]
    if op == "set":
        arr.append(e["item"])
    if arr:
        node[last] = arr
    elif last in node:
        del node[last]
def prune(x):
    if isinstance(x, dict):
        for k in list(x):
            if isinstance(x[k], dict):
                prune(x[k])
                if not x[k]:
                    del x[k]
prune(d)
if op == "del" and all(k in spec.get("top", {}) for k in d):
    if os.path.exists(f):
        os.remove(f)
    sys.exit(0)
tmp = f + ".m0t-tmp"
with open(tmp, "w", encoding="utf-8") as h:
    json.dump(d, h, indent=2)
    h.write("\n")
if old_mode is not None:
    os.chmod(tmp, old_mode)
else:
    os.chmod(tmp, 0o644)
os.replace(tmp, f)
PY2
  else
    M0T_OP="$op" M0T_FILE="$file" M0T_MARK="$LAUNCHER" M0T_SPEC="$spec" node -e '
const fs = require("fs"); const e = process.env; const spec = JSON.parse(e.M0T_SPEC); const top = spec.top || {};
const oldMode = fs.existsSync(e.M0T_FILE) ? fs.statSync(e.M0T_FILE).mode : 0o644;
let raw = fs.existsSync(e.M0T_FILE) ? fs.readFileSync(e.M0T_FILE, "utf8") : "";
let d; try { d = raw.trim() ? JSON.parse(raw) : {}; } catch { process.exit(3); }
if (typeof d !== "object" || d === null || Array.isArray(d)) process.exit(3);
if (e.M0T_OP === "set") for (const k of Object.keys(top)) if (!(k in d)) d[k] = top[k];
for (const en of spec.entries) {
  let node = d;
  for (const k of en.path.slice(0, -1)) {
    if (node[k] !== undefined && (typeof node[k] !== "object" || Array.isArray(node[k]))) process.exit(3);
    if (node[k] === undefined) { if (e.M0T_OP !== "set") { node = {}; break; } node[k] = {}; }
    node = node[k];
  }
  const last = en.path[en.path.length - 1];
  let arr = node[last] === undefined ? [] : node[last];
  if (!Array.isArray(arr)) process.exit(3);
  arr = arr.filter((x) => !JSON.stringify(x).includes(e.M0T_MARK));
  if (e.M0T_OP === "set") arr.push(en.item);
  if (arr.length) node[last] = arr; else delete node[last];
}
const prune = (x) => { for (const k of Object.keys(x)) if (x[k] && typeof x[k] === "object" && !Array.isArray(x[k])) { prune(x[k]); if (!Object.keys(x[k]).length) delete x[k]; } };
prune(d);
if (e.M0T_OP === "del" && Object.keys(d).every((k) => k in top)) { if (fs.existsSync(e.M0T_FILE)) fs.unlinkSync(e.M0T_FILE); process.exit(0); }
const tmp = e.M0T_FILE + ".m0t-tmp"; fs.writeFileSync(tmp, JSON.stringify(d, null, 2) + "\n");
fs.chmodSync(tmp, oldMode);
fs.renameSync(tmp, e.M0T_FILE);'
  fi
}

hooks_spec() { # hooks_spec <tool> -> the entries m0t adds for that tool, as JSON
  local c
  case "$1" in
    claude) # CTX-13 adds the end-of-turn check, which only Claude Code has in this form
      printf '{"entries":[{"path":["hooks","UserPromptSubmit"],"item":{"hooks":[{"type":"command","command":"%s","timeout":10}]}},{"path":["hooks","SessionStart"],"item":{"hooks":[{"type":"command","command":"%s","timeout":10}]}},{"path":["hooks","Stop"],"item":{"hooks":[{"type":"command","command":"%s","timeout":10}]}}]}' \
        "$(hook_cmd "$1" prompt)" "$(hook_cmd "$1" start)" "$(hook_cmd "$1" stop)" ;;
    codex|windsurf)
      printf '{"entries":[{"path":["hooks","UserPromptSubmit"],"item":{"hooks":[{"type":"command","command":"%s","timeout":10}]}},{"path":["hooks","SessionStart"],"item":{"hooks":[{"type":"command","command":"%s","timeout":10}]}}]}' \
        "$(hook_cmd "$1" prompt)" "$(hook_cmd "$1" start)" ;;
    gemini)
      printf '{"entries":[{"path":["hooks","BeforeAgent"],"item":{"hooks":[{"name":"%s-prompt","type":"command","command":"%s","timeout":10000}]}},{"path":["hooks","SessionStart"],"item":{"hooks":[{"name":"%s-start","type":"command","command":"%s","timeout":10000}]}}]}' \
        "$PRODUCT" "$(hook_cmd gemini prompt)" "$PRODUCT" "$(hook_cmd gemini start)" ;;
    cursor)
      printf '{"top":{"version":1},"entries":[{"path":["hooks","sessionStart"],"item":{"command":"%s","timeout":10}},{"path":["hooks","postToolUse"],"item":{"command":"%s","timeout":10}}]}' \
        "$(hook_cmd cursor start)" "$(hook_cmd cursor tool)" ;;
    copilot)
      printf '{"top":{"version":1},"entries":[{"path":["hooks","sessionStart"],"item":{"type":"command","bash":"%s","timeoutSec":10}},{"path":["hooks","postToolUse"],"item":{"type":"command","bash":"%s","timeoutSec":10}}]}' \
        "$(hook_cmd copilot start)" "$(hook_cmd copilot tool)" ;;
  esac
}

# Which tools get helpers, and in which file. Windsurf also reads Claude Code's settings, so it gets its
# own entry only when Claude Code's is not there (one helper per prompt, never two).
helper_targets() {
  [ -n "$CLAUDE_BIN" ] && echo "claude $CLAUDE_SETTINGS"
  [ -n "$GEMINI_BIN" ] && echo "gemini $GEMINI_SETTINGS"
  [ -n "$CODEX_BIN" ] && echo "codex $CODEX_HOOKS"
  [ -d "$HOME/.cursor" ] && echo "cursor $CURSOR_HOOKS"
  { [ -d "$(dirname "$DEVIN_FILE")" ] || [ -d "$(dirname "$WINDSURF_FILE")" ]; } && [ -z "$CLAUDE_BIN" ] && echo "windsurf $DEVIN_CONFIG"
  have_vscode && echo "copilot $COPILOT_HOOKS"
  return 0
}
ALL_HOOK_FILES() { printf '%s\n' "claude $CLAUDE_SETTINGS" "gemini $GEMINI_SETTINGS" "codex $CODEX_HOOKS" "cursor $CURSOR_HOOKS" "windsurf $DEVIN_CONFIG" "copilot $COPILOT_HOOKS"; }

remove_helpers() {
  local t f
  ALL_HOOK_FILES | while read -r t f; do json_hooks del "$f" "$(hooks_spec "$t")" || warn "  could not edit $f: remove the $PRODUCT helper there by hand"; done
  rm -f "$STATE_DIR/hooks-registered"
}

write_launcher() {
  ensure_state_dir
  cat > "$LAUNCHER.$$" <<'LAUNCHER_EOF'
#!/bin/sh
# Launcher for the coding-tool helpers. Every hook calls this file with a fixed command line.
# It runs the current signed payload, or, before there is one, starts the updater. Do not edit.
D="$(cd "$(dirname "$0")" && pwd)"
if [ "$1" = "status" ] || [ "$1" = "--status" ]; then
  shift
  inst=""
  if [ -f "$D/install.sh" ]; then inst="$D/install.sh"
  else
    V="$(cat "$D/payload/current" 2>/dev/null)"
    [ -n "$V" ] && [ -f "$D/payload/$V/install.sh" ] && inst="$D/payload/$V/install.sh"
  fi
  if [ -n "$inst" ]; then exec bash "$inst" --status "$@"; fi
fi
if [ "$1" = "m0t" ]; then
  shift
  cmd="${1:-status}"
  case "$cmd" in
    status|update|uninstall) ;;
    *) echo "Usage: m0t status | update | uninstall" >&2; exit 1 ;;
  esac
  shift || true
  inst=""
  if [ -f "$D/install.sh" ]; then inst="$D/install.sh"
  else
    V="$(cat "$D/payload/current" 2>/dev/null)"
    [ -n "$V" ] && [ -f "$D/payload/$V/install.sh" ] && inst="$D/payload/$V/install.sh"
  fi
  if [ -z "$inst" ]; then echo "Sorry, the m0t setup on this computer is incomplete. Run the install line again." >&2; exit 1; fi
  case "$cmd" in
    status) exec bash "$inst" --status "$@" ;;
    update) exec bash "$inst" --update "$@" ;;
    uninstall) exec bash "$inst" --uninstall "$@" ;;
  esac
fi
V="$(cat "$D/payload/current" 2>/dev/null)"
case "$V" in ''|*[!0-9A-Za-z.-]*) V="" ;; esac
if [ -n "$V" ] && [ -f "$D/payload/$V/hook.sh" ]; then exec /bin/sh "$D/payload/$V/hook.sh" "$@"; fi
cat > /dev/null
[ "$2" = start ] && [ -f "$D/update.sh" ] && (nohup /bin/sh "$D/update.sh" "$D" >/dev/null 2>&1 &)
exit 0
LAUNCHER_EOF
  mv "$LAUNCHER.$$" "$LAUNCHER"
  cat > "$STATE_DIR/update.sh.$$" <<'M0T_UPDATE_SH_EOF'
__UPDATE_SH__
M0T_UPDATE_SH_EOF
  mv "$STATE_DIR/update.sh.$$" "$STATE_DIR/update.sh"
  write_keys
  if [ -r "$0" ] && [ "$0" != "bash" ] && [ "$0" != "-bash" ] && [ "$0" != "sh" ]; then
    keep_installer "$0"
  fi
}

keep_installer() { # a rename, never a write in place: `m0t update` runs from this file while the repair renews it
  { cp -f "$1" "$STATE_DIR/install.sh.$$" && mv -f "$STATE_DIR/install.sh.$$" "$STATE_DIR/install.sh"; } 2>/dev/null || true
}

pem_file() { # pem_file <base64 key> <file>: written to a temporary name, then renamed
  printf -- '-----BEGIN PUBLIC KEY-----\n%s\n-----END PUBLIC KEY-----\n' "$(printf '%s' "$1" | fold -w 64)" > "$2.$$"
  mv "$2.$$" "$2"
}

# UPD-14, UPD-18: the keys this computer checks helper updates with.
# - The two root keys are written at install only, when neither file exists. A repair never writes them and
#   nothing replaces them here: only a key list signed by root key 2 changes them (the updater does that).
#   A computer installed before the two-level keys gets them from the updater of the release that brings them.
# - The old single key stays while the service still names it. Once the service has retired it, a repair
#   removes it, but only from a computer that has its root keys.
write_keys() {
  if [ "$REPAIR" != 1 ] && [ -n "$ROOT_KEY_1" ] && [ -n "$ROOT_KEY_2" ] && [ ! -f "$STATE_DIR/root1.pem" ] && [ ! -f "$STATE_DIR/root2.pem" ]; then
    pem_file "$ROOT_KEY_1" "$STATE_DIR/root1.pem"
    pem_file "$ROOT_KEY_2" "$STATE_DIR/root2.pem"
  fi
  if [ -n "$PAYLOAD_PUBLIC_KEY" ]; then
    pem_file "$PAYLOAD_PUBLIC_KEY" "$STATE_DIR/payload.pem"
  elif [ -f "$STATE_DIR/root1.pem" ] && [ -f "$STATE_DIR/root2.pem" ]; then
    rm -f "$STATE_DIR/payload.pem"
  fi
}

setup_helpers() { # -> prints one plain line about the helpers
  if [ -z "$PAYLOAD_PUBLIC_KEY" ] && { [ -z "$ROOT_KEY_1" ] || [ -z "$ROOT_KEY_2" ]; }; then return 0; fi
  if [ "$NO_HOOKS" = 1 ] || [ -f "$STATE_DIR/no-hooks" ]; then
    remove_helpers; : > "$STATE_DIR/no-hooks"
    say "Helpers: off on this computer (you chose --no-hooks)."
    HELPERS_CODEX=0
    return 0
  fi
  write_launcher
  local t f done="" rc
  while read -r t f; do
    [ -n "$t" ] || continue
    rc=0; json_hooks set "$f" "$(hooks_spec "$t")" || rc=$?
    case "$rc" in
      0) done="$done,$t" ;;
      *) warn "$WARN_MARK Couldn't add the helpers to $(tool_label "$t") automatically. How to fix: $BASE_URL/docs/install#by-hand" ;;
    esac
  done <<EOF_TARGETS
$(helper_targets)
EOF_TARGETS
  printf '%s\n' "${done#,}" > "$STATE_DIR/hooks-registered"
  if [ "$REPAIR" != 1 ] && [ "$FROM_UPDATER" != 1 ]; then
    HELPERS_CODEX=0; case ",$done," in *,codex,*) HELPERS_CODEX=1 ;; esac
    M0T_NO_REPAIR=1 /bin/sh "$STATE_DIR/update.sh" "$STATE_DIR" --now >/dev/null 2>&1 < /dev/null || true
    # UPD-13: one plain line; what they send and how to turn them off are on the account page and docs/measure.
    if [ -f "$STATE_DIR/payload/current" ]; then
      cur="$(cat "$STATE_DIR/payload/current")"
      [ -f "$STATE_DIR/payload/$cur/install.sh" ] && keep_installer "$STATE_DIR/payload/$cur/install.sh"
      say "$TICK Helpers added: they suggest the right rules as you work. Nothing you type leaves this computer."
    else
      say "$TICK Helpers added: they finish setting up the next time you start your coding tool. Nothing you type leaves this computer."
    fi
  fi
}

write_rule_files() { # CTX-7: the apps whose rule files are on disk get the same marked block
  local blk="$1"
  { [ -d "$(dirname "$DEVIN_FILE")" ] || [ -d "$(dirname "$WINDSURF_FILE")" ] || [ -d "$HOME/.devin" ]; } && write_block "$WINDSURF_RULES" "$BEGIN_MD" "$END_MD" "$blk"
  have_vscode && write_block "$COPILOT_RULES" "$BEGIN_MD" "$END_MD" "$blk"
  return 0
}

tool_label() { # helper target -> the name people know
  case "$1" in claude) echo "Claude Code" ;; gemini) echo "Gemini CLI" ;; codex) echo "Codex CLI" ;; cursor) echo "Cursor" ;; windsurf) echo "Windsurf" ;; copilot) echo "VS Code" ;; *) echo "$1" ;; esac
}

any_app() { [ -d "$HOME/.cursor" ] || [ -d "$(dirname "$DEVIN_FILE")" ] || [ -d "$(dirname "$WINDSURF_FILE")" ] || have_vscode; }
found_tools() {
  local l=""
  [ -n "$CLAUDE_BIN" ] && l="$l, Claude Code"
  [ -n "$GEMINI_BIN" ] && l="$l, Gemini CLI"
  [ -n "$CODEX_BIN" ] && l="$l, Codex CLI"
  [ -d "$HOME/.cursor" ] && l="$l, Cursor"
  { [ -d "$(dirname "$DEVIN_FILE")" ] || [ -d "$(dirname "$WINDSURF_FILE")" ]; } && l="$l, Windsurf"
  have_vscode && l="$l, VS Code"
  printf '%s' "${l#, }"
}

# A plain date for people: 2026-11-02T10:00:00Z -> 2 Nov 2026.
print_devices() { printf '%s\n' "$HTTP_BODY" | sed -n 's/^device=//p' | awk -F'\t' -v me="${1:-}" '
  BEGIN { split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", mo, " ") }
  { d = $3; if (d ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/) d = (substr(d, 9, 2) + 0) " " mo[substr(d, 6, 2) + 0] " " substr(d, 1, 4); else d = "never"
    printf "  %d) %s, last used %s%s\n", NR, $2, d, ($1 == me ? " (this one)" : "") }'; }
device_id_at() { printf '%s\n' "$HTTP_BODY" | sed -n 's/^device=//p' | awk -F'\t' -v n="$1" 'NR==n{print $1}'; }

# --- actions that need an existing install ---
load_state
case "$ACTION" in
  status|mode|remove|update)
    [ -n "$DEVICE_KEY" ] || die "$PRODUCT is not set up on this computer yet. Run the install line first."
    case "$ACTION" in
      status)
        if [ -n "$QMODE" ]; then # TEL-4: the updater builds both, so the bytes shown are the bytes sent
          qu="$STATE_DIR/update.sh"
          [ -f "$STATE_DIR/payload/current" ] && [ -f "$STATE_DIR/payload/$(cat "$STATE_DIR/payload/current")/update.sh" ] && qu="$STATE_DIR/payload/$(cat "$STATE_DIR/payload/current")/update.sh"
          [ -f "$qu" ] || die "the helpers are not installed on this computer, so nothing is counted."
          exec /bin/sh "$qu" "$STATE_DIR" "$QMODE"
        fi
        if [ "$VERIFY" = 1 ]; then
          say "status --verify is not built yet."
          exit 0
        fi
        api GET /api/install/me "" "$DEVICE_KEY"
        [ "$HTTP_STATUS" = 200 ] || die "$PRODUCT did not accept this computer. The account may have ended, or this computer was removed. See $BASE_URL/account"

        ACCT_EMAIL="$(field email)"
        [ -n "$ACCT_EMAIL" ] || ACCT_EMAIL="none"

        THIS_NAME="$(field device_name)"
        [ -n "$THIS_NAME" ] || THIS_NAME="$(hostname 2>/dev/null || echo machine)"

        TOOLS="$(found_tools)"

        if [ -f "$STATE_DIR/no-hooks" ]; then HELPERS_STATUS="off"; else HELPERS_STATUS="on"; fi

        QR="$(cat "$STATE_DIR/state/quality" 2>/dev/null)" # what the service last said (TEL-7), else what was answered here
        case "$QR" in on|off) ;; *) QR="$(sed -n 's/^QUALITY_REPORT=\(.*\)$/\1/p' "$STATE_FILE" 2>/dev/null | head -n1)" ;; esac
        [ -n "$QR" ] || QR="off"

        REL="$(field current_release)"
        if [ -n "$REL" ]; then REL_LINE="$REL (current)"; else REL_LINE="none"; fi

        if [ -f "$STATE_DIR/payload/current" ]; then
          PAY_VER="$(cat "$STATE_DIR/payload/current")"
          HELP_LINE="$PAY_VER (current)"
        else
          HELP_LINE="not installed"
        fi

        ms=$(awk -v t="${CURL_TIME:-0}" 'BEGIN { printf "%d", t * 1000 }')
        [ "$ms" -ge 1 ] 2>/dev/null || ms=5

        say "$PRODUCT status"
        say "  Account:           $ACCT_EMAIL"
        say "  This computer:     $THIS_NAME"
        say "  Tools connected:   $TOOLS"
        say "  Helpers:           $HELPERS_STATUS"
        say "  Quality report:    $QR"
        say "  Rulebook version:  $REL_LINE"
        say "  Helper version:    $HELP_LINE"
        say "  Service:           reached in ${ms} ms"
        say "  Update mode:       $(field update_mode)"
        say "Computers ($(printf '%s\n' "$HTTP_BODY" | grep -c '^device=') of $(field machine_cap)):"; print_devices "$(field this_device)"
        ;;
      mode)
        case "$MODE_ARG" in auto|ask) ;; *) die "--mode takes auto or ask" ;; esac
        api POST /api/install/mode "{\"mode\":\"$MODE_ARG\"}" "$DEVICE_KEY"
        [ "$HTTP_STATUS" = 200 ] || die "the update mode could not be changed. Try again in a few minutes."
        say "Update mode is now: $MODE_ARG"
        ;;
      remove)
        api POST /api/install/remove-device "{\"deviceId\":$(json_str "$REMOVE_ID")}" "$DEVICE_KEY"
        [ "$HTTP_STATUS" = 200 ] || die "this account has no computer with that number."
        say "Computer removed."
        ;;
      update)
        cur="$(cat "$STATE_DIR/payload/current" 2>/dev/null || true)"
        case "$cur" in ''|*[!0-9A-Za-z.-]*) cur="" ;; esac
        u="$STATE_DIR/update.sh"
        [ -n "$cur" ] && [ -f "$STATE_DIR/payload/$cur/update.sh" ] && u="$STATE_DIR/payload/$cur/update.sh"
        if [ -f "$u" ]; then # UPD-8: a switch made here is repaired like any other
          /bin/sh "$u" "$STATE_DIR" --now >/dev/null 2>&1 || true
        fi
        V="$(cat "$STATE_DIR/payload/current" 2>/dev/null || true)"
        if [ -n "$V" ]; then
          say "Helper version: $V"
        else
          say "Helper version: not installed"
        fi
        ;;
    esac
    exit 0 ;;
  uninstall)
    say "Removing $PRODUCT from this computer..."
    DIRS_CREATED=""
    if [ -f "$STATE_DIR/dirs-created" ]; then
      DIRS_CREATED="$(awk '{ print length($0), $0 }' "$STATE_DIR/dirs-created" | sort -rn | cut -d' ' -f2-)"
    fi
    unregister_agents
    remove_m0t_cmd
    if [ -n "$DEVICE_KEY" ]; then api POST /api/install/uninstall "" "$DEVICE_KEY"; fi
    rm -rf "$STATE_DIR"
    if [ -n "$DIRS_CREATED" ]; then
      printf '%s\n' "$DIRS_CREATED" | while IFS= read -r d; do
        [ -n "$d" ] && rmdir "$d" 2>/dev/null || true
      done
    else
      rmdir "$HOME/.config/git" 2>/dev/null || true
      rmdir "$HOME/.config/devin" 2>/dev/null || true
      rmdir "${XDG_CONFIG_HOME:-$HOME/.config}" 2>/dev/null || true
      rmdir "$HOME/.codeium/windsurf" 2>/dev/null || true
      rmdir "$HOME/.codeium" 2>/dev/null || true
      rmdir "$HOME/.copilot/hooks" 2>/dev/null || true
      rmdir "${COPILOT_HOME:-$HOME/.copilot}" 2>/dev/null || true
      rmdir "$HOME/.cursor" 2>/dev/null || true
      rmdir "$HOME/.claude" 2>/dev/null || true
      rmdir "$HOME/.gemini" 2>/dev/null || true
      rmdir "${CODEX_DIR:-$HOME/.codex}" 2>/dev/null || true
      rmdir "$HOME/.devin" 2>/dev/null || true
      rmdir "$HOME/.local/bin" 2>/dev/null || true
      rmdir "$HOME/.local" 2>/dev/null || true
    fi
    say "$PRODUCT is removed from this computer. Nothing it added remains."
    say "Your account still exists. Delete it at $BASE_URL/account"
    exit 0 ;;
esac

# --- install / repair ---
if [ "$REPAIR" = 1 ] && [ -z "$DEVICE_KEY" ]; then
  die "this computer is not set up for $PRODUCT yet, so there is nothing to repair. To set it up, run the install line from $BASE_URL/account"
fi
if [ "$REPAIR" = 1 ]; then say "Updating the $PRODUCT setup on this computer"; else say "Installing $PRODUCT"; fi
[ -n "$CLAUDE_BIN$GEMINI_BIN$CODEX_BIN" ] || any_app || die "$PRODUCT works inside a coding tool, and none was found on this computer. Install one first (Claude Code is the easiest), then run the install line again. Help: $BASE_URL/docs/install"
say "Found on this computer: $(found_tools)"

FIRST_INSTALL=1
if [ -n "$DEVICE_KEY" ]; then
  api GET /api/install/me "" "$DEVICE_KEY"
  if [ "$HTTP_STATUS" = 200 ]; then FIRST_INSTALL=0; say "$PRODUCT is already set up here. Checking it and bringing it up to date."
  elif [ "$REPAIR" = 1 ]; then die "$PRODUCT did not accept this computer. The account may have ended, or this computer was removed. See $BASE_URL/account"
  else
    [ "$HTTP_STATUS" = 401 ] && say "This computer was disconnected from your $PRODUCT account, for example after months without use. Let's connect it again."
    DEVICE_KEY=""; DEVICE_ID=""
  fi
fi

if [ -z "$DEVICE_KEY" ]; then
  HOST_NAME="$(hostname 2>/dev/null || echo computer)"
  AUTH_JSON=""
  if [ -n "$CODE" ]; then
    AUTH_JSON="\"code\":$(json_str "$CODE")"
  else
    say ""
    EMAIL="$EMAIL_ARG"
    [ -n "$EMAIL" ] || { ask "What email address would you like to use for $PRODUCT?" ""; EMAIL="$REPLY"; }
    [ -n "$EMAIL" ] || die "an email address is needed to continue."
    # INS-14: the terms line and the question come before the code is sent; saying no sends nothing.
    api GET /api/install/terms
    [ "$HTTP_STATUS" = 200 ] || die "we couldn't reach $PRODUCT. Check your internet connection and try again."
    TERMS_LINE="$(field terms_line)"
    [ -n "$TERMS_LINE" ] && say "$TERMS_LINE"
    ask "Do you want to continue? (y/n)" "y"
    case "$REPLY" in
      y|Y|yes|Yes) ;;
      *) warn "No problem. Nothing was set up. Run the install line again whenever you're ready."; exit 1 ;;
    esac
    api POST /api/install/email-code "{\"email\":$(json_str "$EMAIL")}"
    case "$HTTP_STATUS" in
      200) ;;
      429) die "too many codes were asked for. Wait 15 minutes, then try again." ;;
      *) die "we could not send a code just now. Try again in a few minutes." ;;
    esac
    if [ -n "$ECODE_ARG" ]; then
      ECODE="$(printf '%s' "$ECODE_ARG" | tr -dc '0-9')"
    else
      say "We sent a 6-digit code to $EMAIL."
      ask "Enter the code"; ECODE="$(printf '%s' "$REPLY" | tr -dc '0-9')"
    fi
    AUTH_JSON="\"email\":$(json_str "$EMAIL"),\"emailCode\":$(json_str "$ECODE")"
  fi
  # TEL-1: the quality report is off until the person says yes. Yes and No weigh the same, Enter means No,
  # and --yes means No. The answer is sent once, with the registration of this computer.
  say ""
  say "Help improve $PRODUCT by sending a daily quality report?"
  ask "It's numbers only. Never your code, your files or what you type. (y/n)" "n"
  case "$REPLY" in
    y|Y|yes|Yes) QUALITY_REPORT="on"; QR_JSON=true ;;
    *) QUALITY_REPORT="off"; QR_JSON=false ;;
  esac
  REPLACE=""
  while :; do
    BODY="{${AUTH_JSON},\"hostname\":$(json_str "$HOST_NAME")${REPLACE:+,\"replaceDeviceId\":$(json_str "$REPLACE")},\"quality_report\":$QR_JSON}"
    api POST /api/install/device "$BODY"
    case "$HTTP_STATUS" in
      200) break ;;
      409)
        [ "$ASSUME_YES" = 1 ] || [ -z "$TTY" ] && die "your account already has the most computers allowed. Remove one at $BASE_URL/account, then run the install line again."
        say ""
        say "Your account already has $(field cap) computers, the most allowed:"; print_devices
        ask "Which one should this computer replace? Type its number, or press Enter to stop"
        [ -n "$REPLY" ] || { warn "No problem. Nothing was changed."; exit 1; }
        REPLACE="$(device_id_at "$REPLY")"; [ -n "$REPLACE" ] || die "there is no computer with that number. Run the install line again." ;;
      401) die "that code didn't work, or it is too old. Run the install line again for a new one." ;;
      403) die "this account can't be used right now. See $BASE_URL/account" ;;
      429)
        [ "$(field error)" = signup_limit ] && die "no more new accounts can be made from this network today. $(field message)"
        die "too many tries. Wait 15 minutes, then try again." ;;
      000) die "we couldn't reach $PRODUCT. Check your internet connection and try again." ;;
      *) die "something went wrong on our side. Try again in a few minutes." ;;
    esac
  done
  DEVICE_KEY="$(field device_key)"; DEVICE_ID="$(field device_id)"
  [ -n "$DEVICE_KEY" ] || die "something went wrong on our side. Try again in a few minutes."
  save_state
  (umask 077; mkdir -p "$STATE_DIR/state" && printf '%s\n' "$QUALITY_REPORT" > "$STATE_DIR/state/quality")
  say ""
  say "$TICK Your $PRODUCT account is ready"
fi

MCP_URL="$BASE_URL/mcp"
register_agents "$MCP_URL" "$DEVICE_KEY" || die "$PRODUCT couldn't connect to your coding tools. Help: $BASE_URL/docs/install#by-hand"

# Local profile (INS-10): stays on this computer, never sent to the service. Only the name is asked;
# a saved preference is kept, and --prefs replaces it.
OLD="$(existing_profile || true)"; P_NAME="${OLD%%|*}"; P_PREFS="${OLD#*|}"; [ "$OLD" = "" ] && P_PREFS=""
if [ "$PROFILE_SET" = 1 ]; then P_NAME="$PROFILE_NAME_ARG"; P_PREFS="$PROFILE_PREFS_ARG"
elif [ -n "$TTY" ] && [ "$ASSUME_YES" != 1 ]; then
  say ""
  ask "Your first name, so your coding tool knows what to call you (press Enter to skip)" "$P_NAME"; P_NAME="$REPLY"
fi

INS="$(mktemp)"; BLK="$(mktemp)"
api GET /api/install/instructions
[ "$HTTP_STATUS" = 200 ] || die "something went wrong on our side. Try again in a few minutes."
printf '%s\n' "$HTTP_BODY" > "$INS"
build_md_block "$BLK" "$P_NAME" "$P_PREFS" "$INS"
[ -n "$CLAUDE_BIN" ] && write_block "$HOME/.claude/CLAUDE.md" "$BEGIN_MD" "$END_MD" "$BLK"
[ -n "$GEMINI_BIN" ] && write_block "$HOME/.gemini/GEMINI.md" "$BEGIN_MD" "$END_MD" "$BLK"
[ -n "$CODEX_BIN" ] && write_block "$CODEX_DIR/AGENTS.md" "$BEGIN_MD" "$END_MD" "$BLK"
write_rule_files "$BLK"
rm -f "$INS" "$BLK"
setup_git_ignore

# INS-6: no update mode question (a new account is automatic) and no helpers question; both are on the account page.
setup_helpers
install_m0t_cmd

# BRG-1: tell the service which setup this computer now has (no personal data).
api POST /api/update/report "{\"setup\":$SETUP_VERSION,\"os\":\"sh\"}" "$DEVICE_KEY"

if [ "$REPAIR" = 1 ]; then
  say ""
  say "Done: $PRODUCT is up to date on this computer. Coding tools that were already open use it from their next session."
  exit 0
fi

say ""
if [ "$FIRST_INSTALL" != 1 ]; then
  say "$TICK $PRODUCT is up to date on this computer."
  say "Change any setting later: $BASE_URL/account"
  exit 0
fi

# INS-17: the Quick start. The first tool found is named; the others follow in brackets.
TOOLS_FOUND="$(found_tools)"
FIRST_TOOL="${TOOLS_FOUND%%, *}"
OTHER_TOOLS=""; [ "$TOOLS_FOUND" != "$FIRST_TOOL" ] && OTHER_TOOLS=" (or ${TOOLS_FOUND#*, })"
say "$PRODUCT is installed."
say ""
say "Quick start"
say "  1. Make a new folder for your project."
say "  2. Open that folder in $FIRST_TOOL$OTHER_TOOLS."
say "     If it was already open, close it and open it again."
say "  3. Type: run GENESIS"
say "     Then say what you want to build, in your own words."
say "     Already have a project? Open its folder and type: adopt this project"
[ "$HELPERS_CODEX" = 1 ] && say "  4. In Codex, type /hooks once and allow $PRODUCT."
say ""
say "Step by step: $BASE_URL/docs/first-session"
say "Change any setting later: $BASE_URL/account"
