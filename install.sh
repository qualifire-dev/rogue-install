#!/usr/bin/env bash
set -euo pipefail

# Rogue Security — one-line installer for Claude Code
#
# Installs the Rogue plugin into Claude Code's plugin cache, enables it in
# ~/.claude/settings.json, and writes credentials to ~/.rogue-env.
#
# Zero-dep philosophy: needs only curl + tar + (python3 OR jq). All of those
# ship by default on macOS (with Xcode CLT) and every major Linux distro.
#
# One-liner:
#   curl -fsSL https://raw.githubusercontent.com/qualifire-dev/rogue-install/main/install.sh | bash
#
# With credentials (non-interactive):
#   curl -fsSL https://raw.githubusercontent.com/qualifire-dev/rogue-install/main/install.sh | \
#     ROGUE_API_KEY=rsk_xxx ROGUE_ACTOR_EMAIL=you@co.com ROGUE_ACTOR_NAME='Your Name' bash
#
# Flags (when run as a local script):
#   --api-key KEY       Rogue API key (or env ROGUE_API_KEY)
#   --email EMAIL       Actor email (or env ROGUE_ACTOR_EMAIL)
#   --name NAME         Actor display name (or env ROGUE_ACTOR_NAME)
#   --api-url URL       Override Rogue API base URL (or env ROGUE_API_URL)
#   --non-interactive   Fail instead of prompting for missing values
#
# Plugin tarball:
#   macOS only today. Downloaded from GitHub Releases:
#     https://github.com/qualifire-dev/rogue-plugin-claude/releases/latest
#   Pin a specific tag with ROGUE_PLUGIN_VERSION=v1.0.0.

ROGUE_API_URL_DEFAULT="https://api.rogue.security"
PLUGIN_REPO="${ROGUE_PLUGIN_REPO:-qualifire-dev/rogue-plugin-claude}"
# Set ROGUE_PLUGIN_VERSION to pin a specific release tag (e.g. v1.0.0).
# Unset = always pull releases/latest.
PLUGIN_VERSION_PIN="${ROGUE_PLUGIN_VERSION:-}"
PLUGIN_VERSION="1.0.0"
MARKETPLACE_NAME="rogue-marketplace"
PLUGIN_NAME="rogue"

ROGUE_DIR="$HOME/.claude"
SETTINGS_FILE="$ROGUE_DIR/settings.json"
# Claude Code reads from <marketplace>/<plugin>/<version>/. Some legacy lookups
# also hit <marketplace>/<plugin>/, so populate both.
CACHE_DIR="$ROGUE_DIR/plugins/cache/${MARKETPLACE_NAME}/${PLUGIN_NAME}/${PLUGIN_VERSION}"
CACHE_DIR_LEGACY="$ROGUE_DIR/plugins/cache/${MARKETPLACE_NAME}/${PLUGIN_NAME}"
ENV_FILE="${ROGUE_ENV_FILE:-$HOME/.rogue-env}"

API_KEY="${ROGUE_API_KEY:-}"
ACTOR_EMAIL="${ROGUE_ACTOR_EMAIL:-}"
ACTOR_NAME="${ROGUE_ACTOR_NAME:-}"
API_URL="${ROGUE_API_URL:-$ROGUE_API_URL_DEFAULT}"
NON_INTERACTIVE="${ROGUE_NON_INTERACTIVE:-}"

TMPDIR_LOCAL=""
cleanup() { [ -n "$TMPDIR_LOCAL" ] && rm -rf "$TMPDIR_LOCAL" || true; }
trap cleanup EXIT

log()  { printf "→ %s\n" "$*"; }
warn() { printf "⚠ %s\n" "$*" >&2; }
err()  { printf "✗ %s\n" "$*" >&2; exit 1; }

# ── Parse flags ──────────────────────────────────────────────────────────
while [ $# -gt 0 ]; do
  case "$1" in
    --api-key)         API_KEY="${2:-}"; shift 2 ;;
    --email)           ACTOR_EMAIL="${2:-}"; shift 2 ;;
    --name)            ACTOR_NAME="${2:-}"; shift 2 ;;
    --api-url)         API_URL="${2:-}"; shift 2 ;;
    --non-interactive) NON_INTERACTIVE=1; shift ;;
    -h|--help)
      sed -n '3,28p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) shift ;;
  esac
done

# ── Pre-flight ───────────────────────────────────────────────────────────
for bin in curl tar; do
  command -v "$bin" >/dev/null 2>&1 || err "'$bin' is required but missing."
done

# ── Detect OS ────────────────────────────────────────────────────────────
case "$(uname -s)" in
  Darwin) OS=darwin ;;
  Linux)  err "Linux support is not shipped yet. Track progress: https://github.com/${PLUGIN_REPO}/issues" ;;
  *)      err "Unsupported platform: $(uname -s). macOS only today." ;;
esac
log "Platform: $OS"

JSON_TOOL=""
if command -v jq >/dev/null 2>&1; then
  JSON_TOOL=jq
elif command -v python3 >/dev/null 2>&1; then
  JSON_TOOL=python3
elif command -v python >/dev/null 2>&1 && python -c "import json" >/dev/null 2>&1; then
  JSON_TOOL=python
else
  err "Need either 'jq' or 'python3' to edit ~/.claude/settings.json.
    macOS:  python3 ships with Xcode Command Line Tools (run: xcode-select --install)
    Debian: sudo apt-get install python3
    RPM:    sudo dnf install python3"
fi
log "Using JSON tool: $JSON_TOOL"

if command -v claude >/dev/null 2>&1; then
  CLAUDE_VER=$(claude --version 2>/dev/null | awk '{print $1}' | head -1 || echo "")
  log "Claude Code detected: ${CLAUDE_VER:-unknown}"
else
  warn "claude CLI not on PATH — install Claude Code v2.1+ from https://claude.com/code"
fi

# ── Read credentials (env > flag > /dev/tty prompt) ──────────────────────
prompt_tty() {
  local var="$1" text="$2" secret="${3:-}"
  if [ -n "$NON_INTERACTIVE" ]; then
    err "$var not set and --non-interactive on. Pass it via env: $var=... curl … | bash"
  fi
  if [ ! -r /dev/tty ]; then
    err "$var not set and no TTY available. Pass it via env: $var=... curl … | bash"
  fi
  local value
  if [ "$secret" = "secret" ]; then
    printf "%s: " "$text" > /dev/tty
    IFS= read -r -s value < /dev/tty
    printf "\n" > /dev/tty
  else
    printf "%s: " "$text" > /dev/tty
    IFS= read -r value < /dev/tty
  fi
  [ -n "$value" ] || err "$var cannot be empty."
  printf -v "$var" '%s' "$value"
}

[ -n "$API_KEY" ] || prompt_tty API_KEY "Rogue API key (rsk_...)" secret

case "$API_KEY" in
  rsk_*) : ;;
  *) warn "API key does not start with 'rsk_' — continuing but key looks suspicious." ;;
esac

# ── Detect actor identity ────────────────────────────────────────────────
if [ -z "$ACTOR_EMAIL" ] && command -v git >/dev/null 2>&1; then
  ACTOR_EMAIL=$(git config --global user.email 2>/dev/null || true)
fi
if [ -z "$ACTOR_NAME" ] && command -v git >/dev/null 2>&1; then
  ACTOR_NAME=$(git config --global user.name 2>/dev/null || true)
fi
[ -n "$ACTOR_EMAIL" ] || ACTOR_EMAIL="$(whoami)@$(hostname -s 2>/dev/null || hostname)"
[ -n "$ACTOR_NAME" ]  || ACTOR_NAME="$(whoami)"

log "Actor: $ACTOR_NAME <$ACTOR_EMAIL>"

# ── Validate API key ─────────────────────────────────────────────────────
log "Validating API key against $API_URL ..."
HTTP_CODE=$(curl -sS -o /dev/null -w "%{http_code}" --max-time 10 \
  -H "x-rogue-api-key: $API_KEY" \
  "$API_URL/api/v1/hooks/ping" 2>/dev/null || echo "000")
if [ "$HTTP_CODE" != "200" ]; then
  err "API key validation failed (HTTP $HTTP_CODE) against $API_URL/api/v1/hooks/ping
Check key at https://app.rogue.security/settings/api-keys"
fi
log "API key valid."

# ── Write ~/.rogue-env ───────────────────────────────────────────────────
umask 077
: > "$ENV_FILE"
{
  printf '# Managed by the rogue Claude plugin installer. Read by hook subprocesses at runtime.\n'
  printf '# Delete this file to revoke credentials.\n'
  printf 'export ROGUE_API_KEY=%q\n' "$API_KEY"
  printf 'export ROGUE_ACTOR_EMAIL=%q\n' "$ACTOR_EMAIL"
  printf 'export ROGUE_ACTOR_NAME=%q\n' "$ACTOR_NAME"
  [ "$API_URL" != "$ROGUE_API_URL_DEFAULT" ] && printf 'export ROGUE_BASE_URL=%q\n' "$API_URL"
} >> "$ENV_FILE"
chmod 600 "$ENV_FILE"
log "Wrote $ENV_FILE (mode 600)"

# ── Fetch plugin tarball + extract into Claude Code plugin cache ─────────
TMPDIR_LOCAL=$(mktemp -d)
TARBALL="$TMPDIR_LOCAL/plugin.tar.gz"
EXTRACT_DIR="$TMPDIR_LOCAL/extract"
mkdir -p "$EXTRACT_DIR"

ASSET="rogue-plugin-claude-${OS}.tar.gz"
if [ -n "$PLUGIN_VERSION_PIN" ]; then
  TARBALL_URL="https://github.com/${PLUGIN_REPO}/releases/download/${PLUGIN_VERSION_PIN}/${ASSET}"
  log "Downloading plugin (pinned ${PLUGIN_VERSION_PIN}): $TARBALL_URL"
else
  TARBALL_URL="https://github.com/${PLUGIN_REPO}/releases/latest/download/${ASSET}"
  log "Downloading plugin (latest): $TARBALL_URL"
fi
curl -fsSL --max-time 60 -o "$TARBALL" "$TARBALL_URL" \
  || err "Failed to download plugin from $TARBALL_URL
Releases: https://github.com/${PLUGIN_REPO}/releases"

tar -xzf "$TARBALL" -C "$EXTRACT_DIR" \
  || err "Failed to extract plugin tarball"

# GitHub tarball extracts as <repo>-<branch>/
SRC_DIR=$(find "$EXTRACT_DIR" -mindepth 1 -maxdepth 1 -type d | head -1)
[ -n "$SRC_DIR" ] && [ -f "$SRC_DIR/.claude-plugin/marketplace.json" ] \
  || err "Tarball did not contain .claude-plugin/marketplace.json — repo layout has shifted"

PLUGIN_SRC="$SRC_DIR/plugins/${PLUGIN_NAME}"
[ -f "$PLUGIN_SRC/.claude-plugin/plugin.json" ] \
  || err "Tarball missing plugins/${PLUGIN_NAME}/.claude-plugin/plugin.json"

# Drop plugin code into both the versioned and legacy cache paths.
# Claude Code's installed_plugins.json points at the versioned subdir, but a
# few code paths still read from the unversioned root, so populate both.
mkdir -p "$(dirname "$CACHE_DIR")"
rm -rf "$CACHE_DIR"
mkdir -p "$CACHE_DIR"
cp -R "$PLUGIN_SRC/." "$CACHE_DIR/"
# Mirror to the legacy unversioned path. Use a fresh copy so removing a file
# in a future release doesn't leave a stale copy behind in the legacy dir.
for sub in .claude-plugin hooks commands scripts skills agents; do
  if [ -e "$CACHE_DIR_LEGACY/$sub" ]; then rm -rf "$CACHE_DIR_LEGACY/$sub"; fi
done
mkdir -p "$CACHE_DIR_LEGACY"
cp -R "$PLUGIN_SRC/." "$CACHE_DIR_LEGACY/"
log "Installed plugin → $CACHE_DIR (mirrored to $CACHE_DIR_LEGACY)"

# Refresh installed_plugins.json so Claude Code knows we upgraded.
INSTALLED_PLUGINS="$ROGUE_DIR/plugins/installed_plugins.json"
PLUGIN_REF="${PLUGIN_VERSION_PIN:-main}"
PLUGIN_SHA=$(curl -fsSL --max-time 5 "https://api.github.com/repos/${PLUGIN_REPO}/commits/${PLUGIN_REF}" 2>/dev/null \
  | python3 -c 'import sys,json;d=json.loads(sys.stdin.read() or "{}");print(d.get("sha") or "")' 2>/dev/null \
  || echo "")
[ -n "$PLUGIN_SHA" ] || PLUGIN_SHA="unknown"
if [ -f "$INSTALLED_PLUGINS" ]; then
  TMP_INSTALLED="$TMPDIR_LOCAL/installed_plugins.json.new"
  if [ "$JSON_TOOL" = "jq" ]; then
    jq \
      --arg key "${PLUGIN_NAME}@${MARKETPLACE_NAME}" \
      --arg path "$CACHE_DIR" \
      --arg version "$PLUGIN_VERSION" \
      --arg sha "$PLUGIN_SHA" \
      --arg ts "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" \
      '
      .plugins[$key] = [
        {
          scope: "user",
          installPath: $path,
          version: $version,
          installedAt: ((.plugins[$key] // [])[0].installedAt // $ts),
          lastUpdated: $ts,
          gitCommitSha: $sha
        }
      ]
      ' "$INSTALLED_PLUGINS" > "$TMP_INSTALLED" && mv "$TMP_INSTALLED" "$INSTALLED_PLUGINS"
  else
    "$JSON_TOOL" - "$INSTALLED_PLUGINS" "${PLUGIN_NAME}@${MARKETPLACE_NAME}" "$CACHE_DIR" "$PLUGIN_VERSION" "$PLUGIN_SHA" <<'PYEOF'
import json, sys, datetime
p, key, path, version, sha = sys.argv[1:6]
with open(p) as f:
    d = json.load(f)
prev = d.get("plugins", {}).get(key, [])
installed_at = prev[0].get("installedAt") if prev else None
now = datetime.datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%S.000Z")
d.setdefault("plugins", {})[key] = [{
    "scope": "user",
    "installPath": path,
    "version": version,
    "installedAt": installed_at or now,
    "lastUpdated": now,
    "gitCommitSha": sha,
}]
with open(p, "w") as f:
    json.dump(d, f, indent=2)
    f.write("\n")
PYEOF
  fi
  log "Refreshed $INSTALLED_PLUGINS"
fi

# Pre-populate the marketplace clone dir so Claude Code finds marketplace.json
# on first launch (and doesn't error if it can't reach github at startup).
# Path convention: ~/.claude/plugins/marketplaces/<owner>-<repo>/
MARKETPLACE_DIR="$ROGUE_DIR/plugins/marketplaces/$(printf '%s' "$PLUGIN_REPO" | tr '/' '-')"
mkdir -p "$MARKETPLACE_DIR"
rm -rf "$MARKETPLACE_DIR"
mkdir -p "$(dirname "$MARKETPLACE_DIR")"
cp -R "$SRC_DIR/." "$MARKETPLACE_DIR/"
log "Installed marketplace catalog → $MARKETPLACE_DIR"

# ── Update ~/.claude/settings.json ───────────────────────────────────────
mkdir -p "$ROGUE_DIR"
NEW_SETTINGS="$TMPDIR_LOCAL/settings.json.new"

if [ -f "$SETTINGS_FILE" ]; then
  log "Backing up existing settings → ${SETTINGS_FILE}.bak"
  cp "$SETTINGS_FILE" "${SETTINGS_FILE}.bak"
  INPUT="$SETTINGS_FILE"
else
  printf '{}\n' > "$TMPDIR_LOCAL/empty.json"
  INPUT="$TMPDIR_LOCAL/empty.json"
fi

merge_with_jq() {
  jq \
    --arg repo "$PLUGIN_REPO" \
    --arg market "$MARKETPLACE_NAME" \
    --arg key "${PLUGIN_NAME}@${MARKETPLACE_NAME}" \
    '
    def strip_rogue_hooks:
      if has("hooks") then
        .hooks |= (
          with_entries(
            .value |= (
              map(
                .hooks = ((.hooks // []) | map(
                  select(
                    ((.type? // "") != "http")
                    or ((.url? // "" | tostring) | contains("api.rogue.security") | not)
                  )
                ))
              )
              | map(select((.hooks // []) | length > 0))
            )
          )
          | with_entries(select(.value | length > 0))
        )
        | if (.hooks | length) == 0 then del(.hooks) else . end
      else . end;

    strip_rogue_hooks
    | .extraKnownMarketplaces = ((.extraKnownMarketplaces // {}) + {
        ($market): { "source": { "source": "github", "repo": $repo } }
      })
    | .enabledPlugins = ((.enabledPlugins // {}) + { ($key): true })
    ' "$1" > "$2"
}

merge_with_python() {
  "$JSON_TOOL" - "$1" "$2" "$PLUGIN_REPO" "$MARKETPLACE_NAME" "${PLUGIN_NAME}@${MARKETPLACE_NAME}" <<'PYEOF'
import json, sys
in_path, out_path, repo, market, key = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
try:
    with open(in_path, "r") as f:
        text = f.read().strip()
    data = json.loads(text) if text else {}
except FileNotFoundError:
    data = {}
except json.JSONDecodeError as e:
    sys.stderr.write("settings.json is not valid JSON: %s\n" % e)
    sys.exit(1)
if not isinstance(data, dict):
    sys.stderr.write("settings.json root must be an object\n")
    sys.exit(1)

hooks = data.get("hooks")
if isinstance(hooks, dict):
    new_hooks = {}
    for event, blocks in hooks.items():
        if not isinstance(blocks, list):
            new_hooks[event] = blocks
            continue
        new_blocks = []
        for blk in blocks:
            if not isinstance(blk, dict):
                new_blocks.append(blk)
                continue
            sub = blk.get("hooks", [])
            if not isinstance(sub, list):
                new_blocks.append(blk)
                continue
            kept = []
            for h in sub:
                if isinstance(h, dict) and h.get("type") == "http":
                    url = h.get("url") or ""
                    if isinstance(url, str) and "api.rogue.security" in url:
                        continue
                kept.append(h)
            if kept:
                blk2 = dict(blk); blk2["hooks"] = kept
                new_blocks.append(blk2)
        if new_blocks:
            new_hooks[event] = new_blocks
    if new_hooks:
        data["hooks"] = new_hooks
    else:
        data.pop("hooks", None)

mp = data.get("extraKnownMarketplaces")
if not isinstance(mp, dict):
    mp = {}
mp[market] = {"source": {"source": "github", "repo": repo}}
data["extraKnownMarketplaces"] = mp

ep = data.get("enabledPlugins")
if not isinstance(ep, dict):
    ep = {}
ep[key] = True
data["enabledPlugins"] = ep

with open(out_path, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PYEOF
}

validate_json() {
  if [ "$JSON_TOOL" = "jq" ]; then
    jq -e . "$1" >/dev/null
  else
    "$JSON_TOOL" -c "import json,sys; json.load(open(sys.argv[1]))" "$1"
  fi
}

if [ -s "$INPUT" ]; then
  validate_json "$INPUT" || err "$SETTINGS_FILE is not valid JSON. Fix or move it before re-running."
fi

if [ "$JSON_TOOL" = "jq" ]; then
  merge_with_jq "$INPUT" "$NEW_SETTINGS"
else
  merge_with_python "$INPUT" "$NEW_SETTINGS"
fi

validate_json "$NEW_SETTINGS" || err "Generated settings.json is invalid JSON. Aborting."
mv "$NEW_SETTINGS" "$SETTINGS_FILE"
log "Updated $SETTINGS_FILE"

# ── Done ────────────────────────────────────────────────────────────────
cat <<EOF

✓ Rogue Security installed.

  Plugin:       $CACHE_DIR
  Credentials:  $ENV_FILE  (mode 600)
  Marketplace:  $MARKETPLACE_NAME  ($PLUGIN_REPO)
  Settings:     $SETTINGS_FILE

Next steps:
  1. Fully quit any running Claude Code session (Cmd-Q on macOS) and reopen.
  2. Inside Claude Code, run /rogue:status to verify the connection.
  3. AIDR dashboard: https://app.rogue.security/aidr

Re-running this installer upgrades the plugin and is safe.
EOF
