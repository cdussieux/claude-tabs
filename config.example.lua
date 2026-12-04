-- Claude Tabs configuration.
-- install.sh copies this file to ~/.hammerspoon/claude-tabs/config.lua the
-- first time; edit that copy. Saving it reloads Claude Tabs.
return {
  -- "en" or "fr" (see src/strings.lua).
  language = "en",

  -- "window": the tab bar sits on top of the Claude window; drag the bar (or
  --           the window) to move the group, resize it by the window's edges.
  -- "screen": the bar and the windows take the whole `screen` below.
  mode = "window",
  -- Window mode: the group always fills the screen it is on. Drag it to
  -- another screen and it fills that one. false = free size (double-click the
  -- bar or ⌃⌥F to fill the screen, again to get the previous size back).
  autoFill = true,

  -- Starting screen (window mode) or dedicated screen (screen mode), by name
  -- as macOS shows it in System Settings > Displays (a part of it is enough).
  -- nil, or a screen that is not connected = the main screen.
  screen = nil,

  -- Tabs at first start. After that, add tabs with the "+" button and rename or
  -- remove them with a right-click; they are kept in profiles.json, next to
  -- this file (edit it by hand if you like, then reload).
  -- dataDir = nil is your usual Claude install (the account you are signed in
  -- to today). Each other account gets its own data folder, hence its own
  -- sign-in. No spaces in paths.
  profiles = {
    { id = "main", label = "Personal", color = "#D97757", dataDir = nil },
  },

  -- The "+" button after the last tab.
  addButton = true,

  -- Send the browser's "Open Claude" sign-in link to the tab that started the
  -- sign-in (without this, macOS gives it to the first Claude started).
  autoSignIn = true,

  -- Shortcuts: mods + 1, 2, 3… go to tab n; + F fills the screen; + E moves to
  -- the next screen; + L starts sign-in mode for the current tab; + N opens
  -- the next session waiting for you.
  hotkeyMods = { "ctrl", "alt" },

  -- Modifier + scroll (mouse or trackpad) while Claude is in front:
  -- up = previous tab, down = next. Modifier: "cmd", "alt", "ctrl" or "shift".
  scrollSwitch = true,
  scrollModifier = "cmd",
  scrollInvert = false,

  barHeight = 30,

  -- Keep the bar above other windows.
  alwaysOnTop = true,

  -- Bring any Claude window that gets focus (Cmd-Tab, a notification…) back
  -- under the tab bar.
  snapOnFocus = true,

  -- Counters in the menu bar (✳︎).
  menubar = true,

  -- A "working" or "waiting" session with no news for this long is forgotten (seconds).
  workingTimeout = 1800,
  -- A session whose last turn ended on a question for you stays "waiting for
  -- you" this long at most (seconds), unless you answer or ⌥-click it away.
  waitingMaxAge = 86400,

  -- Each tab shows its account's weekly usage and when it resets
  -- ("Personal · 7% · ↻ Sun 17:00"), with a gauge (bar = usage, tick = share
  -- of the week gone by), from the readings Claude saves itself. Dimmed when
  -- older than 40 min.
  usage = true,
  -- Claude only keeps reading usage while its usage menu (right-click on its
  -- menu bar icon) was opened in the last 24 h. With this on, when a tab's
  -- numbers are stale and you have been idle for usageIdle seconds (screen on
  -- and unlocked), Claude Tabs opens that menu for a moment and closes it.
  usageRefresh = true,
  usageIdle = 120,

  -- Sessions panel: the session button, a tab's badges and the menu bar icon
  -- open a panel with one row per session (waiting / working / done). false:
  -- plain menus instead.
  panel = true,
  -- Left alone this many seconds (no key, click or mouse move), the panel opens
  -- by itself, larger, at the top right of the bar's screen: follow your
  -- sessions from a distance. Any key or a click closes it. false: never.
  panelWhenIdle = false,
  -- A notification when a session is stopped by the usage limit, and when
  -- that limit has reset. false: only the panel shows it.
  limitNotifications = true,

  -- Session ring: your latest Code sessions, all accounts mixed, in a ring
  -- around the pointer; point at one and click (or press the shortcut again)
  -- to open it in its account. Each slice shows the session's state like the
  -- tabs (! waiting for you, ⋯ working, ✓ done). Works from any app: a mouse
  -- button can send the shortcut (Logi Options+, G HUB…).
  ring = true,
  ringHotkey = { mods = { "ctrl", "alt", "shift", "cmd" }, key = "R" },
  ringCount = 6,

  -- `claude-tabs handoff` (an agent handing a task to another account) types
  -- the brief in a new session there. true = Claude Tabs also presses Enter,
  -- once the brief is in the message box and nothing else has the focus: the
  -- agent's brief then becomes your prompt in that account without you
  -- reading it first.
  handoffAutoSend = false,

  -- Path to Claude.app, if it is not found automatically.
  -- claudeApp = "/Applications/Claude.app",
}
