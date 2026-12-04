#!/bin/bash
# Installs Claude Tabs (or updates it; run it again after a `git pull`):
#  - the Hammerspoon module in ~/.hammerspoon/claude-tabs (your config.lua is kept)
#  - a block that loads it in ~/.hammerspoon/init.lua
#  - the "Claude Tabs Link Router" app in ~/Applications/Claude Tabs
#  - the Claude Code hooks in ~/.claude/settings.json (backed up once first)
#  - the claude-tabs command and its skill (~/.claude/skills/claude-tabs-handoff),
#    for handing a task to another account
set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
HSDIR="$HOME/.hammerspoon"
DEST="$HSDIR/claude-tabs"
APPS="$HOME/Applications/Claude Tabs"
ROUTER="$APPS/Claude Tabs Link Router.app"
SETTINGS="$HOME/.claude/settings.json"
SKILL="$HOME/.claude/skills/claude-tabs-handoff"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

say() { printf '%s\n' "$*"; }
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || die "Claude Tabs needs macOS (see docs/linux.md)."
has_app() { osascript -e "id of application id \"$1\"" >/dev/null 2>&1; }
has_app org.hammerspoon.Hammerspoon || die "Hammerspoon is not installed: brew install --cask hammerspoon"
has_app com.anthropic.claudefordesktop || die "Claude Desktop is not installed: https://claude.ai/download"

# 1. The module (if it is already loaded, copying its files reloads it by itself)
ALREADY=0; [ -f "$DEST/init.lua" ] && ALREADY=1
mkdir -p "$DEST"
cp "$SRC"/src/init.lua "$SRC"/src/strings.lua "$SRC"/src/ring.lua "$SRC"/src/panel.lua "$SRC"/src/hook.sh \
   "$SRC"/src/send-url.js "$SRC"/src/url-handler.js "$SRC"/src/claude-tabs "$DEST"/
chmod +x "$DEST/hook.sh" "$DEST/claude-tabs"
if [ ! -f "$DEST/config.lua" ]; then
  cp "$SRC/config.example.lua" "$DEST/config.lua"
  say "Created $DEST/config.lua: edit it to list your accounts."
fi

# 2. Load it from ~/.hammerspoon/init.lua (between markers, so uninstall.sh can remove it)
INIT="$HSDIR/init.lua"
touch "$INIT"
TMP=$(mktemp)
# Drop a previous block, and the unmarked lines of early versions.
awk '
  /^-- >>> claude-tabs/ { skip = 1; next }
  /^-- <<< claude-tabs/ { skip = 0; next }
  skip { next }
  /^ClaudeTabs = require\("claude-tabs"\)/ || /^ClaudeTabs\.start\(\)/ { next }
  /^-- Claude Tabs : onglets pour plusieurs profils Claude Desktop/ { next }
  { print }
' "$INIT" > "$TMP"
cat >> "$TMP" <<'EOF'
-- >>> claude-tabs (managed by claude-tabs/install.sh)
hs.autoLaunch(true)
require("hs.ipc")
ClaudeTabs = require("claude-tabs")
ClaudeTabs.start()
-- <<< claude-tabs
EOF
mv "$TMP" "$INIT"

# 3. The link router used by sign-in mode
mkdir -p "$APPS"
rm -rf "$ROUTER"
osacompile -o "$ROUTER" "$SRC/src/router.applescript"
PL="$ROUTER/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string local.claudetabs.router "$PL"
plutil -replace LSUIElement -bool true "$PL"
plutil -replace CFBundleURLTypes -json '[{"CFBundleURLName":"Claude Tabs link","CFBundleURLSchemes":["claude"]}]' "$PL"
codesign --force --deep -s - "$ROUTER" 2>/dev/null
"$LSREGISTER" -f "$ROUTER"

# 4. Claude Code hooks
mkdir -p "$(dirname "$SETTINGS")"
[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
[ -f "$SETTINGS.bak-claude-tabs" ] || cp "$SETTINGS" "$SETTINGS.bak-claude-tabs"
osascript -l JavaScript "$SRC/scripts/claude-settings.js" add "$SETTINGS" "$DEST/hook.sh" >/dev/null

# 5. The hand-off skill (every account's Claude Code reads ~/.claude/skills)
mkdir -p "$SKILL"
cp "$SRC/src/skill/SKILL.md" "$SKILL/SKILL.md"

# 6. (Re)load
HS=/Applications/Hammerspoon.app/Contents/Frameworks/hs/hs
# `hs` has no real time limit and hangs if Hammerspoon is busy reloading: cap it.
hsq() { perl -e 'alarm shift; exec @ARGV' 8 "$HS" -c "$1" 2>/dev/null; }
if pgrep -xq Hammerspoon; then
  if [ "$ALREADY" = 0 ]; then
    # The reload drops the CLI's connection, so its exit code means nothing.
    if [ "$(hsq 'return 1')" = 1 ]; then hsq 'hs.reload()' >/dev/null || true
    else say "Reload Hammerspoon (menu bar icon > Reload Config)."; fi
  fi
else
  open -a Hammerspoon
fi

say "Claude Tabs installed in $DEST"
say "Hooks added to $SETTINGS (first backup: $SETTINGS.bak-claude-tabs)"
say "Hand-off: $DEST/claude-tabs, skill in $SKILL"
say "First time? Give Hammerspoon Accessibility access: System Settings > Privacy & Security > Accessibility."
