-- Claude Tabs: browser-style tabs for several Claude Desktop accounts on macOS.
--
-- Each account ("profile") is its own instance of Claude.app, started with its
-- own --user-data-dir, so each has its own sign-in. All the windows sit at the
-- same place under a tab bar; clicking a tab (or ctrl+alt+N) brings that
-- account's window to the front. Each tab counts its account's Code sessions:
-- working, done but not yet read, and waiting for you (see "Sessions" below).
--
-- Loaded by ~/.hammerspoon/init.lua:  ClaudeTabs = require("claude-tabs"); ClaudeTabs.start()

local M = {}

local BUNDLE = "com.anthropic.claudefordesktop"
local HOME = os.getenv("HOME")
local DIR = hs.configdir .. "/claude-tabs"
local LAUNCHER_DIR = HOME .. "/Applications/Claude Tabs"

local log = hs.logger.new("claudeTabs", "info")
local cfg = dofile(DIR .. "/config.lua")
local STRINGS = dofile(DIR .. "/strings.lua")
local S = STRINGS[cfg.language or "en"] or STRINGS.en
local BAR_H = cfg.barHeight or 30
local CLAUDE_APP = cfg.claudeApp or hs.application.pathForBundleID(BUNDLE) or "/Applications/Claude.app"
local MODS = cfg.hotkeyMods or { "ctrl", "alt" }

local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local function readFile(path)
  local f = io.open(path, "r"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end

local function writeFile(path, s)
  local f = assert(io.open(path, "w")); f:write(s); f:close()
end

local function sameRect(a, b, tol)
  tol = tol or 2
  return math.abs(a.x - b.x) <= tol and math.abs(a.y - b.y) <= tol
    and math.abs(a.w - b.w) <= tol and math.abs(a.h - b.h) <= tol
end

---------------------------------------------------------------------------
-- Profiles
---------------------------------------------------------------------------

local function expand(p)
  if not p then return nil end
  return (p:gsub("^~", HOME):gsub("/+$", ""))
end

-- The tabs live in profiles.json, edited by the "+" button and the tab menu
-- (right-click). On first start it is seeded from config.profiles.
local PROFILES_FILE = DIR .. "/profiles.json"
local PALETTE = { "#D97757", "#4F8EF7", "#3DBE8B", "#B07CE8", "#E8B13C", "#E86A8C", "#4FC3C7", "#9AA0A6" }

local function newProfile(p, i)
  return {
    id = p.id, label = p.label or p.id, color = p.color or PALETTE[(i - 1) % #PALETTE + 1],
    rawDataDir = p.dataDir, dataDir = expand(p.dataDir), index = i,
    notes = p.notes,  -- for agents: what this account has (connectors…), see `claude-tabs accounts`
    pid = nil,
    sessions = {},  -- cliSessionId -> { state = "working"|"done"|"attention", at = ms, file = path }
  }
end

local function loadProfileList()
  local s = readFile(PROFILES_FILE)
  local ok, list = pcall(function() return s and hs.json.decode(s) end)
  if ok and type(list) == "table" and #list > 0 then return list end
  list = {}
  for _, p in ipairs(cfg.profiles or { { id = "main", label = "Claude" } }) do
    list[#list + 1] = { id = p.id, label = p.label, color = p.color, dataDir = p.dataDir, notes = p.notes }
  end
  writeFile(PROFILES_FILE, hs.json.encode(list, true))
  return list
end

local profiles, byId = {}, {}
for i, p in ipairs(loadProfileList()) do
  profiles[i] = newProfile(p, i)
  byId[p.id] = profiles[i]
end

local function saveProfileList()
  local list = {}
  for _, p in ipairs(profiles) do
    list[#list + 1] = { id = p.id, label = p.label, color = p.color, dataDir = p.rawDataDir, notes = p.notes }
  end
  writeFile(PROFILES_FILE, hs.json.encode(list, true))
end

local activeId = nil
local signInTarget = nil  -- profile in sign-in mode (see M.startSignIn)
local pidCache = {}       -- pid -> profile (or false when unknown)

-- Which profile does a Claude process belong to? Read from its command line.
local function profileForCommand(cmd)
  local flag = "--user-data-dir="
  local s = cmd:find(flag, 1, true)
  if not s then
    for _, p in ipairs(profiles) do if not p.dataDir then return p end end
    return nil
  end
  local rest = cmd:sub(s + #flag)
  for _, p in ipairs(profiles) do
    if p.dataDir and rest:sub(1, #p.dataDir) == p.dataDir then
      local after = rest:sub(#p.dataDir + 1, #p.dataDir + 1)
      if after == "" or after == "/" or after:match("%s") then return p end
    end
  end
  return nil
end

local function pidProfile(pid)
  if not pid then return nil end
  if pidCache[pid] == nil then
    local out = hs.execute("/bin/ps -p " .. math.tointeger(pid) .. " -o command=") or ""
    out = out:gsub("%s+$", "")
    pidCache[pid] = (out ~= "" and profileForCommand(out)) or false
  end
  return pidCache[pid] or nil
end

local function pidAlive(pid)
  local out = hs.execute("/bin/ps -p " .. math.tointeger(pid) .. " -o command=") or ""
  return out:find(CLAUDE_APP .. "/Contents/MacOS/", 1, true) ~= nil
end

-- Running instances of a profile, from `ps` (not the app list, which can miss one).
local function psPids(p)
  local pids, exe = {}, CLAUDE_APP .. "/Contents/MacOS/Claude"
  local out = hs.execute("/bin/ps -axo pid=,command=") or ""
  for pid, cmd in out:gmatch("%s*(%d+) ([^\n]+)") do
    local after = cmd:sub(#exe + 1, #exe + 1)
    if cmd:sub(1, #exe) == exe and (after == "" or after == " ")
      and profileForCommand(cmd) == p then
      pids[#pids + 1] = tonumber(pid)
    end
  end
  return pids
end

local function refresh()
  local seen = {}
  for _, app in ipairs(hs.application.applicationsForBundleID(BUNDLE)) do
    local pid = app:pid()
    local p = pidProfile(pid)
    if p then
      seen[p.id] = seen[p.id] or {}
      seen[p.id][pid] = true
    end
  end
  for _, p in ipairs(profiles) do
    local pids = seen[p.id]
    if pids then
      -- Two copies of one account (one started by hand): keep the one already
      -- in use, else the oldest, so links never go to one then the other.
      if not (p.pid and pids[p.pid]) then
        local first
        for pid in pairs(pids) do if not first or pid < first then first = pid end end
        p.pid = first
      end
    end
  end
  for _, p in ipairs(profiles) do
    -- The app list sometimes leaves out a Claude busy handling a link: an
    -- instance still in `ps` is still running.
    if not seen[p.id] and p.pid and pidAlive(p.pid) then seen[p.id] = { [p.pid] = true } end
    if not seen[p.id] then
      p.pid = nil
      -- Instance closed: nothing runs or waits any more; unread sessions stay unread.
      for id, s in pairs(p.sessions) do
        if s.state ~= "done" then p.sessions[id] = nil end
      end
    end
  end
end

local function isFrontmost(p)
  local front = hs.application.frontmostApplication()
  return p.pid ~= nil and front ~= nil and front:pid() == p.pid
end

---------------------------------------------------------------------------
-- Sessions: who is working, who is done, who is waiting for you
--
-- Claude Code hooks (hook.sh) report when a session starts a turn (prompt),
-- ends it (stop), or waits for you (question, permission). Claude Desktop
-- writes one file per Code session (claude-code-sessions/…/local_*.json) with
-- lastFocusedAt (last time you opened it) and lastTurnEdgeAt (start or end of
-- the last turn). A finished session counts as read once you open it after
-- its turn ended: it becomes idle again and leaves the counters.
---------------------------------------------------------------------------

local SESSIONS_KEY = "claudeTabs.sessions"

local function nowMs() return math.floor(hs.timer.secondsSinceEpoch() * 1000) end

local function dataDir(p)
  return p.dataDir or (HOME .. "/Library/Application Support/Claude")
end

local function sessionsDir(p) return dataDir(p) .. "/claude-code-sessions" end

local function findSessionFile(p, cliId)
  if not cliId or not cliId:match("^[%w%-]+$") then return nil end
  local out = hs.execute("/usr/bin/grep -r -l -F --include='local_*.json' "
    .. shq('"cliSessionId":"' .. cliId .. '"') .. " " .. shq(sessionsDir(p)) .. " 2>/dev/null")
  return out and out:match("[^\n]+") or nil
end

local function sessionInfo(path)
  local s = path and readFile(path)
  if not s then return nil end
  return {
    focused = tonumber(s:match('"lastFocusedAt":(%d+)')) or 0,
    edge = tonumber(s:match('"lastTurnEdgeAt":(%d+)')) or 0,
    archived = s:find('"isArchived":true', 1, true) ~= nil,
  }
end

-- The session shown in an account's window: the one opened last.
local function displayedSessionFile(p)
  local out = hs.execute("/usr/bin/grep -r -o -E --include='local_*.json' '\"lastFocusedAt\":[0-9]+' "
    .. shq(sessionsDir(p)) .. " 2>/dev/null") or ""
  local bestPath, best = nil, -1
  for path, t in out:gmatch('([^\n]+):"lastFocusedAt":(%d+)') do
    t = tonumber(t)
    if t > best then best, bestPath = t, path end
  end
  return bestPath
end

local function saveSessions()
  local all = {}
  for _, p in ipairs(profiles) do all[p.id] = p.sessions end
  hs.settings.set(SESSIONS_KEY, all)
end

local function loadSessions()
  local all = hs.settings.get(SESSIONS_KEY) or {}
  -- Copy each table: equal saved values (e.g. empty ones) can come back as
  -- one shared Lua table, which would make every tab show the same sessions.
  for _, p in ipairs(profiles) do
    p.sessions = {}
    for id, s in pairs(all[p.id] or {}) do
      p.sessions[id] = { state = s.state, at = s.at, file = s.file }
    end
  end
end

local function counts(p)
  local w, d, a = 0, 0, 0
  for _, s in ipairs(p.view or {}) do
    if s.state == "working" then w = w + 1
    elseif s.state == "done" then d = d + 1
    elseif s.state == "attention" then a = a + 1 end
  end
  return w, d, a
end

local function setSession(p, cliId, state)
  local s = p.sessions[cliId] or {}
  s.state, s.at = state, nowMs()
  s.file = s.file or findSessionFile(p, cliId)
  p.sessions[cliId] = s
  return s
end

-- The displayed session has been seen: if it had finished, it is no longer unread.
local function markDisplayedSeen(p)
  local shown = displayedSessionFile(p)
  if not shown then return false end
  local changed = false
  for id, s in pairs(p.sessions) do
    if s.state == "done" and s.file == shown then p.sessions[id] = nil; changed = true end
  end
  return changed
end

-- Re-read the files of the tracked sessions.
local function rescan(p)
  local changed = false
  for id, s in pairs(p.sessions) do
    s.file = s.file or findSessionFile(p, id)
    local info = s.file and sessionInfo(s.file)
    if s.file and (not info or info.archived) then
      p.sessions[id] = nil; changed = true            -- deleted or archived
    elseif info and s.state == "done" and info.focused > s.at then
      p.sessions[id] = nil; changed = true            -- opened since: read
    elseif info and s.state == "working" and info.edge > s.at + 2000 then
      p.sessions[id] = nil; changed = true            -- turn ended without "stop" (interrupted)
    end
  end
  if changed then saveSessions() end
  return changed
end

---------------------------------------------------------------------------
-- What each session is doing, from Claude's own files
--
-- The hooks miss two things: agents a session leaves running in the
-- background after its turn has ended, and turns Claude starts by itself
-- (when such an agent reports back). They also only see a question that
-- stops a turn (permission, AskUserQuestion), not one Claude asks in its last
-- message. So Claude Tabs also reads, every 30 s and when Claude rewrites a
-- session file:
--  - the session files of the last 24 h (re-read only when they changed):
--    title, and the summary Claude writes after each turn, which says when
--    the session is blocked and what it needs from you;
--  - each session's conversation files in ~/.claude/projects: a background
--    agent is at work until it hands its report back (SubagentHandback) or
--    ends its turn, and for at most AGENT_MAX after its last write.
-- p.view lists the sessions to show: { state, at, title, why, id, agents, p }.
---------------------------------------------------------------------------

local PROJECTS = HOME .. "/.claude/projects"
local RECENT_MS = (cfg.waitingMaxAge or 86400) * 1000
local AGENT_MAX = 1200     -- seconds: an agent silent this long has stopped
local MAIN_ACTIVE = 60     -- seconds
local DISMISS_KEY = "claudeTabs.dismissed"
local dismissed = {}       -- session id -> lastTurnEdgeAt of the turn you dropped
                           -- ("seen:" .. id: hidden from "Seen" too)
local fileCache = {}       -- session file -> { mtime, info }
local projectDirs = {}     -- CLI session id -> { dir, at }

local function mtime(path) return hs.fs.attributes(path, "modification") end

local function listDir(dir)
  local names = {}
  local ok, iter, obj = pcall(hs.fs.dir, dir)
  if ok and iter then
    for name in iter, obj do
      if name:sub(1, 1) ~= "." then names[#names + 1] = name end
    end
  end
  return names
end

local function nonEmpty(s) return type(s) == "string" and s ~= "" and s or nil end

local function decodeSession(path)
  local mt = mtime(path)
  if not mt then fileCache[path] = nil; return nil end
  local c = fileCache[path]
  if c and c.mtime == mt then return c.info end
  local ok, d = pcall(hs.json.decode, readFile(path) or "")
  if not ok or type(d) ~= "table" then return c and c.info end
  local sum = type(d.postTurnSummary) == "table" and d.postTurnSummary or {}
  -- The summary is about the last turn only if it names Claude's last message.
  local fresh = d.postTurnSummaryFor ~= nil and d.postTurnSummaryFor == d.lastAssistantUuid
  local cwd = nonEmpty(d.cwd)
  local info = {
    id = nonEmpty(d.sessionId) or path:match("(local_[%w%-]+)%.json$"),
    cli = nonEmpty(d.cliSessionId),
    title = nonEmpty(d.title) or (cwd and cwd:match("([^/]+)/?$")) or "?",
    cwd = cwd,
    edge = tonumber(d.lastTurnEdgeAt) or 0,
    focused = tonumber(d.lastFocusedAt) or 0,
    task = nonEmpty(d.scheduledTaskId),
    activity = tonumber(d.lastActivityAt) or 0,
    archived = d.isArchived == true,
    needs = fresh and (nonEmpty(sum.needs_action)
      or (sum.status_category == "blocked" and (nonEmpty(sum.status_detail) or "…"))) or nil,
    detail = fresh and nonEmpty(sum.status_detail) or nil,
  }
  fileCache[path] = { mtime = mt, info = info }
  return info
end

-- Archived? Without decoding the whole file (most old sessions are archived).
local archivedFile
do
  local cache = {}   -- session file -> { mtime, archived }
  function archivedFile(path)
    local mt = mtime(path)
    local c = cache[path]
    if c and c.mtime == mt then return c.archived end
    local a = (readFile(path) or ""):find('"isArchived":true', 1, true) ~= nil
    cache[path] = { mtime = mt, archived = a }
    return a
  end
end

-- The folder of ~/.claude/projects that holds a session's conversation.
local function projectDir(info)
  local cli = info.cli
  if not cli then return nil end
  local c = projectDirs[cli]
  if c and (c.dir and mtime(c.dir .. "/" .. cli .. ".jsonl") or (not c.dir and os.time() - c.at < 600)) then
    return c.dir
  end
  local dir = info.cwd and (PROJECTS .. "/" .. (info.cwd:gsub("[^%w]", "-")))
  if not (dir and mtime(dir .. "/" .. cli .. ".jsonl")) then
    dir = nil
    for _, name in ipairs(listDir(PROJECTS)) do
      if mtime(PROJECTS .. "/" .. name .. "/" .. cli .. ".jsonl") then dir = PROJECTS .. "/" .. name; break end
    end
  end
  projectDirs[cli] = { dir = dir, at = os.time() }
  return dir
end

-- When a conversation line was written (s), from its "timestamp" (UTC). The
-- file's date is not enough: opening an old session rewrites its files.
local stampOf
do
  local UTC_OFFSET = os.time() - os.time(os.date("!*t"))
  function stampOf(line)
    local y, mo, d, h, mi, se = line:match('"timestamp":"(%d+)%-(%d+)%-(%d+)T(%d+):(%d+):(%d+)')
    if not y then return nil end
    return os.time({ year = tonumber(y), month = tonumber(mo), day = tonumber(d),
      hour = tonumber(h), min = tonumber(mi), sec = tonumber(se), isdst = false }) + UTC_OFFSET
  end
end

-- Does the conversation end with Claude's final answer (or is it mid-turn)?
-- Also: when its last message was written (s), if it says.
local function endsWithAnswer(path)
  local f = io.open(path, "rb")
  if not f then return true end
  local size = f:seek("end")
  f:seek("set", math.max(0, size - 32768))
  local s = f:read("a") or ""
  f:close()
  local lines = {}
  for line in s:gmatch("[^\n]+") do lines[#lines + 1] = line end
  for i = #lines, 1, -1 do
    local l = lines[i]
    if l:find('"type":"assistant"', 1, true) then return l:find('"stop_reason":"end_turn"', 1, true) ~= nil, stampOf(l) end
    if l:find('"type":"user"', 1, true) then return false, stampOf(l) end
  end
  return true
end

-- Was the last turn stopped by the account's usage limit? (No hook says so.)
-- Claude ends it with "You've hit your 5-hour limit · resets 5:10pm (…)", or
-- the turn is cut off after the "Usage limit reached" warning.
-- Returns false, or { kind = "5-hour", resets = "5:10pm", at = s or nil }.
local cutByLimit
do
local limitCache = {}   -- conversation file -> { mtime, hit }

-- "5:10pm" said at `said` (s): the next such time after it.
local function resetTime(txt, said)
  local h, m, ap = (txt or ""):match("(%d+):?(%d*)%s*([ap]m)")
  if not h then return nil end
  h, m = tonumber(h) % 12 + (ap == "pm" and 12 or 0), tonumber(m) or 0
  local d = os.date("*t", said)
  d.hour, d.min, d.sec = h, m, 0
  local t = os.time(d)
  if t < said then t = t + 86400 end
  return t
end

function cutByLimit(path, mt)
  local c = limitCache[path]
  if c and c.mtime == mt then return c.hit end
  local hit = false
  local f = io.open(path, "rb")
  if f then
    local size = f:seek("end")
    f:seek("set", math.max(0, size - 32768))
    local s = f:read("a") or ""
    f:close()
    local lines = {}
    for line in s:gmatch("[^\n]+") do lines[#lines + 1] = line end
    for i = #lines, 1, -1 do
      local l = lines[i]
      if l:find('"type":"assistant"', 1, true) then
        local msg = l:match("You've hit your ([^\"]-limit[^\"]*)")
        if msg then
          local resets = msg:match("resets ([%d:]+%s*[ap]m)")
          hit = { kind = msg:match("^(.-) limit") or "", resets = resets,
            at = resetTime(resets, (mt or os.time()) - 60) }
        end
        break
      elseif l:find('"type":"user"', 1, true) then
        if l:find("Usage limit reached", 1, true) then hit = { kind = "", resets = nil } end
        if hit or not l:find('"tool_result"', 1, true) then break end
      end
    end
  end
  limitCache[path] = { mtime = mt, hit = hit }
  return hit
end
end

-- Is this background agent still at work? Its last message from Claude says:
-- a hand-back or a final answer ends it; anything else means more to come.
local function agentRunning(path, t, now)
  if not t or now - t > AGENT_MAX then return false end
  local f = io.open(path, "rb")
  if not f then return false end
  local size = f:seek("end")
  f:seek("set", math.max(0, size - 65536))
  local s = f:read("a") or ""
  f:close()
  local lines = {}
  for line in s:gmatch("[^\n]+") do lines[#lines + 1] = line end
  for i = #lines, 1, -1 do
    local l = lines[i]
    if l:find('"type":"assistant"', 1, true) then
      local at = stampOf(l)
      if at and now - at > AGENT_MAX then return false end   -- file only rewritten
      return not (l:find('"name":"SubagentHandback"', 1, true) or l:find('"stop_reason":"end_turn"', 1, true))
    end
  end
  return true   -- nothing from Claude yet: just started
end

-- Main conversation mid-turn?, background agents at work, last write (s).
local function activity(info, now)
  local dir = projectDir(info)
  if not dir then return false, 0, 0 end
  local main = dir .. "/" .. info.cli .. ".jsonl"
  local mt = mtime(main) or 0
  local active = false
  if now - mt < MAIN_ACTIVE then
    local answered, at = endsWithAnswer(main)
    active = not answered and now - (at or mt) < MAIN_ACTIVE
  end
  local agents, sub = 0, dir .. "/" .. info.cli .. "/subagents"
  for _, name in ipairs(listDir(sub)) do
    if name:match("%.jsonl$") then
      local t = mtime(sub .. "/" .. name)
      if agentRunning(sub .. "/" .. name, t, now) then agents = agents + 1 end
      if t and t > mt then mt = t end
    end
  end
  return active, agents, mt
end

local function buildView(p)
  local now = hs.timer.secondsSinceEpoch()
  local nowms = now * 1000
  local view, cliOf = {}, {}
  local candidates, older, seen = {}, {}, {}
  for cli, h in pairs(p.sessions) do
    if h.file then cliOf[h.file] = cli; candidates[h.file] = true end
  end
  local root = sessionsDir(p)
  for _, a in ipairs(listDir(root)) do
    for _, o in ipairs(listDir(root .. "/" .. a)) do
      local dir = root .. "/" .. a .. "/" .. o
      for _, name in ipairs(listDir(dir)) do
        if name:match("^local_.+%.json$") then
          local path = dir .. "/" .. name
          local mt = mtime(path)
          if mt and (now - mt) * 1000 < RECENT_MS then candidates[path] = true
          elseif mt then older[#older + 1] = path end
        end
      end
    end
  end
  -- The session shown in the window: the one focused last (focusing rewrites
  -- its file, so it is among the recent ones).
  local shown, best = nil, 0
  for path in pairs(candidates) do
    local k = decodeSession(path)
    if k and k.focused > best then shown, best = path, k.focused end
  end
  for path in pairs(candidates) do
    local k = decodeSession(path)
    local cli = cliOf[path]
    local h = cli and p.sessions[cli]
    if k and not k.archived then
      local active, agents, last = activity(k, now)
      if h and last * 1000 > (h.alive or 0) then h.alive = last * 1000 end
      local e = { id = k.id, title = k.title, agents = agents, p = p, detail = k.detail, task = k.task }
      if h and h.state == "attention" then
        e.state, e.at, e.why = "attention", h.at, S.whyPermission
      elseif (h and h.state == "working") or active or agents > 0 then
        e.state = "working"
        e.at = (h and h.state == "working" and h.at) or (k.edge > 0 and k.edge) or nowms
      elseif k.needs and k.edge > nowms - RECENT_MS and dismissed[k.id] ~= k.edge then
        e.state, e.at, e.why, e.edge = "attention", k.edge, k.needs, k.edge
      elseif h and h.state == "done" then
        e.state, e.at, e.why = "done", h.at, k.detail
      elseif k.edge > k.focused and k.edge > nowms - RECENT_MS and dismissed[k.id] ~= k.edge
          and path ~= shown then
        -- Its last turn ended (no hook said so: stopped by the usage limit,
        -- by an error, or Claude Tabs was not running) and was not opened since.
        local dir = projectDir(k)
        local conv = dir and dir .. "/" .. k.cli .. ".jsonl"
        local limit = conv and cutByLimit(conv, mtime(conv))
        if limit then
          e.state, e.limit = "attention", limit
          e.why = limit.at and (limit.at <= now and S.limitReady(limit.kind, limit.resets, limit.at)
            or S.limitUntil(limit.kind, limit.resets, limit.at)) or S.whyLimit
        else
          e.state, e.why = "done", k.detail
        end
        e.at, e.edge = k.edge, k.edge
      end
      if e.state then view[#view + 1] = e
      elseif dismissed["seen:" .. (k.id or "")] ~= k.edge then
        e.state, e.at, e.edge = "seen", math.max(k.edge, k.activity), k.edge
        seen[#seen + 1] = e
      end
    end
  end
  -- The other sessions, until archived or deleted: seen, nothing new.
  for _, path in ipairs(older) do
    if not archivedFile(path) then
      local k = decodeSession(path)
      if k and not k.archived and dismissed["seen:" .. (k.id or "")] ~= k.edge then
        seen[#seen + 1] = { id = k.id, title = k.title, agents = 0, p = p, detail = k.detail,
          task = k.task, state = "seen", at = math.max(k.edge, k.activity), edge = k.edge }
      end
    end
  end
  -- A scheduled task starts a new session each run: of its finished runs, show
  -- only the latest (older runs still show while they work or wait for you).
  local latest = {}
  for _, l in ipairs({ view, seen }) do
    for _, e in ipairs(l) do
      if e.task and (e.at or 0) > (latest[e.task] or 0) then latest[e.task] = e.at or 0 end
    end
  end
  for _, l in ipairs({ view, seen }) do
    for i = #l, 1, -1 do
      local e = l[i]
      if e.task and (e.state == "done" or e.state == "seen") and not e.limit and (e.at or 0) < latest[e.task] then
        table.remove(l, i)
      end
    end
  end
  p.seen = seen
  -- Sessions the hooks know of, whose file was not found (yet).
  for cli, h in pairs(p.sessions) do
    if not h.file then
      view[#view + 1] = { state = h.state, at = h.at, title = cli:sub(1, 8), agents = 0, p = p }
    end
  end
  p.view = view
end

local function buildViews()
  for _, p in ipairs(profiles) do buildView(p) end
end

-- The latest sessions, all accounts mixed, for the session ring. Session
-- files weigh ~200 KB and hold dozens of nested "title" keys: decoding them
-- whole took ~380 ms for the ring, so this reads the few fields it needs
-- from the text (the session's own title is the one just before
-- "titleSource"), cached by date, with a full decode when that fails.
local quickCache = {}

local function quickInfo(path, mt)
  local c = quickCache[path]
  if c and c.mt == mt then return c.info end
  local s = readFile(path) or ""
  local info
  local id = s:match('"sessionId":"(local_[^"]+)"')
  local stop = id and s:find(',"titleSource"', 1, true)
  if stop then
    local chunk, start = s:sub(math.max(1, stop - 4000), stop - 1), nil
    local i = 1
    while true do
      local j = chunk:find('"title":"', i, true)
      if not j then break end
      start, i = j, j + 1
    end
    local ok, v = pcall(hs.json.decode, start and ("[" .. chunk:sub(start + 8) .. "]") or "")
    if ok and type(v) == "table" and type(v[1]) == "string" then
      info = { id = id, title = v[1], archived = s:find('"isArchived":true', 1, true) ~= nil,
        activity = tonumber(s:match('"lastActivityAt":(%d+)')) }
    end
  end
  if not info then
    local ok, d = pcall(hs.json.decode, s)
    if ok and type(d) == "table" and nonEmpty(d.sessionId) then
      info = { id = d.sessionId, archived = d.isArchived == true, activity = tonumber(d.lastActivityAt),
        title = nonEmpty(d.title) or (nonEmpty(d.cwd) and d.cwd:match("([^/]+)/?$")) or "?" }
    end
  end
  quickCache[path] = { mt = mt, info = info }
  return info
end

function M.recentSessions(n)
  local files = {}
  for _, p in ipairs(profiles) do
    local root = sessionsDir(p)
    for _, a in ipairs(listDir(root)) do
      for _, o in ipairs(listDir(root .. "/" .. a)) do
        local dir = root .. "/" .. a .. "/" .. o
        for _, name in ipairs(listDir(dir)) do
          if name:match("^local_.+%.json$") then
            local path = dir .. "/" .. name
            local mt = mtime(path)
            if mt then files[#files + 1] = { path = path, mt = mt, p = p } end
          end
        end
      end
    end
  end
  table.sort(files, function(a, b) return a.mt > b.mt end)
  -- By last activity, not file date: focusing a session rewrites its file, so
  -- an old session just looked at is newer on disk than one active since.
  -- A file is written at least when its activity changes (activity <= date),
  -- so reading by date can stop once a file is older than the n-th activity.
  local out = {}
  local function nth()
    table.sort(out, function(a, b) return a.at > b.at end)
    return out[n] and out[n].at or 0
  end
  for _, f in ipairs(files) do
    if #out >= n and f.mt * 1000 < nth() then break end
    local info = quickInfo(f.path, f.mt)
    if info and not info.archived then
      local e = { id = info.id, title = info.title, at = info.activity or f.mt * 1000, p = f.p }
      for _, v in ipairs(f.p.view or {}) do
        if v.id == info.id then e.state = v.state end
      end
      out[#out + 1] = e
    end
  end
  nth()
  for i = #out, n + 1, -1 do out[i] = nil end
  return out
end

---------------------------------------------------------------------------
-- Layout: where the bar and the windows go
---------------------------------------------------------------------------

local function configuredScreen()
  return cfg.screen and hs.screen.find(cfg.screen) or nil
end

local function targetScreen()
  return configuredScreen() or hs.screen.primaryScreen()
end

-- Two modes (config.mode):
--  "screen": the bar and the windows take the whole configured screen.
--  "window": the group (bar + window) moves and resizes like a window; its
--            place is remembered.
local WINDOW_MODE = (cfg.mode or "window") == "window"
-- autoFill: the group always fills the screen it is on. Moving it (bar or
-- window) to another screen makes it fill that screen.
local AUTO_FILL = WINDOW_MODE and cfg.autoFill ~= false
local GROUP_KEY = "claudeTabs.groupFrame"
local groupFrame  -- window mode: the group's frame, bar included

local function onSomeScreen(f)
  for _, s in ipairs(hs.screen.allScreens()) do
    local i = s:frame():intersect(f)
    if i.w >= 200 and i.h >= 100 then return true end
  end
  return false
end

local function currentGroupFrame()
  if not WINDOW_MODE then return targetScreen():frame() end
  if not groupFrame then
    local saved = hs.settings.get(GROUP_KEY)
    if saved and saved.w then groupFrame = hs.geometry.rect(saved.x, saved.y, saved.w, saved.h) end
  end
  if not groupFrame or not onSomeScreen(groupFrame) then
    groupFrame = targetScreen():frame()
  end
  return groupFrame
end

local function setGroupFrame(f)
  groupFrame = hs.geometry.rect(f.x, f.y, f.w, f.h)
  hs.settings.set(GROUP_KEY, { x = f.x, y = f.y, w = f.w, h = f.h })
end

local function zone()
  local f = currentGroupFrame()
  return {
    bar = hs.geometry.rect(f.x, f.y, f.w, BAR_H),
    win = hs.geometry.rect(f.x, f.y + BAR_H, f.w, f.h - BAR_H),
  }
end

-- The screen the group is on (the one under the middle of its bar).
local function groupScreen()
  local g = currentGroupFrame()
  local center = hs.geometry.point(g.x + g.w / 2, g.y + BAR_H / 2)
  for _, s in ipairs(hs.screen.allScreens()) do
    if center:inside(s:fullFrame()) then return s end
  end
  return targetScreen()
end

local function isTabWindow(w)
  if not w or not w:isStandard() then return false end
  local f = w:frame()
  return f.w >= 400 and f.h >= 300
end

local function placeWindow(w)
  -- A macOS full-screen window lives on its own Space and cannot be stacked
  -- with the others: take it out of full screen, then place it once the
  -- animation is over.
  if w:isFullScreen() then
    w:setFullScreen(false)
    local tries = 0
    local t
    t = hs.timer.doEvery(0.5, function()
      tries = tries + 1
      if not w:isFullScreen() then
        local target = zone().win
        w:setFrame(target, 0)
        local f = w:frame()
        if (math.abs(f.y - target.y) <= 1 and math.abs(f.h - target.h) <= 1) or tries >= 10 then
          t:stop(); w:focus()
        end
      elseif tries >= 10 then
        t:stop()
      end
    end)
    return
  end
  local target = zone().win
  if not sameRect(w:frame(), target, 1) then
    w:setFrame(target, 0)
    -- Claude sometimes ignores a small shrink (e.g. when the Dock shows up):
    -- go through a smaller size first, then the right one.
    if not sameRect(w:frame(), target, 2) then
      w:setSize({ w = target.w - 50, h = target.h - 50 })
      w:setFrame(target, 0)
    end
  end
end

local function profileWindow(p)
  if not p.pid then return nil end
  local app = hs.application.applicationForPID(p.pid)
  if not app then return nil end
  local w = app:mainWindow()
  if isTabWindow(w) then return w end
  for _, win in ipairs(app:allWindows()) do
    if isTabWindow(win) then return win end
  end
  return nil
end

-- When is the bar shown?
--  "screen" mode, configured screen connected: always.
--  otherwise: only while a Claude window is in front, so it never covers other apps.
local function barVisible()
  if not WINDOW_MODE and configuredScreen() then return true end
  local front = hs.application.frontmostApplication()
  if not front or front:bundleID() ~= BUNDLE then return false end
  if WINDOW_MODE then
    local p = activeId and byId[activeId]
    local w = p and profileWindow(p)
    if w and (w:isFullScreen() or w:isMinimized()) then return false end
  end
  return true
end

---------------------------------------------------------------------------
-- Launching profiles, and one small launcher .app per profile
---------------------------------------------------------------------------

local function launchCommand(p)
  local cmd = "/usr/bin/open -n -a " .. shq(CLAUDE_APP)
  if p.dataDir then cmd = cmd .. " --args --user-data-dir=" .. shq(p.dataDir) end
  return cmd
end

-- Start a closed account. Never a second copy of a running one: two Claude
-- instances on the same data dir would fight over it.
local function launch(p)
  refresh()
  local running = psPids(p)
  if p.pid or #running > 0 then
    p.pid = p.pid or running[1]
    log.i("not launching " .. p.id .. ": already running (pid " .. math.tointeger(p.pid) .. ")")
    return false
  end
  if p.dataDir then hs.execute("mkdir -p " .. shq(p.dataDir)) end
  log.i("launching profile " .. p.id)
  hs.execute(launchCommand(p))
  return true
end

-- A running account whose window was not found (busy, on another Space, or
-- closed): bring it forward as a click on its Dock icon would, which also
-- reopens a closed window.
local function reopen(p)
  local app = hs.application.applicationForPID(p.pid)
  if app then app:activate(true) end
  hs.execute("/usr/bin/osascript -l JavaScript " .. shq(DIR .. "/send-url.js")
    .. " " .. math.tointeger(p.pid) .. " --reopen 2>&1")
end

-- Run fn once the account has a window, starting it first if it is closed
-- (then a few seconds more for Claude to load). failed() after 45 s.
local startWaits = {}
local function whenRunning(p, fn, failed)
  refresh()
  if p.pid and profileWindow(p) then fn(); return end
  if not p.pid then launch(p) end
  local key, tries = {}, 0
  startWaits[key] = hs.timer.doEvery(1, function()
    tries = tries + 1
    refresh()
    if p.pid and profileWindow(p) then
      startWaits[key]:stop()
      startWaits[key] = hs.timer.doAfter(4, function() startWaits[key] = nil; fn() end)
    elseif tries >= 45 then
      startWaits[key]:stop(); startWaits[key] = nil
      if failed then failed() end
    end
  end)
end

-- ~/Applications/Claude Tabs/Claude <Label>.app, for Spotlight and the Dock.
function M.makeLaunchers()
  hs.execute("mkdir -p " .. shq(LAUNCHER_DIR))
  for _, p in ipairs(profiles) do
    local app = LAUNCHER_DIR .. "/Claude " .. p.label .. ".app"
    local script = "#!/bin/sh\n"
    if p.dataDir then script = script .. "mkdir -p " .. shq(p.dataDir) .. "\n" end
    script = script .. "exec " .. launchCommand(p) .. "\n"
    local exe = app .. "/Contents/MacOS/launch"
    if readFile(exe) ~= script then
      hs.execute("mkdir -p " .. shq(app .. "/Contents/MacOS") .. " " .. shq(app .. "/Contents/Resources"))
      writeFile(exe, script)
      hs.execute("chmod +x " .. shq(exe))
      hs.execute("cp " .. shq(CLAUDE_APP .. "/Contents/Resources/electron.icns") .. " "
        .. shq(app .. "/Contents/Resources/AppIcon.icns") .. " 2>/dev/null")
      writeFile(app .. "/Contents/Info.plist", ([[
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>launch</string>
  <key>CFBundleIdentifier</key><string>local.claudetabs.%s</string>
  <key>CFBundleName</key><string>Claude %s</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
]]):format(p.id, p.label))
      log.i("launcher written: " .. app)
    end
  end
end

---------------------------------------------------------------------------
-- Plan usage
--
-- Claude itself writes each usage reading of its account to
-- plan-usage-history.json in its data folder (u.sd = weekly %, u.fh = 5-hour
-- %). Reading that file costs nothing and needs no credentials. But Claude
-- only keeps reading in the background (every 5 to 15 min) while its own
-- usage menu (right-click on its menu bar icon) was opened in the last 24 h.
-- So when an account's numbers go stale and you are away from the keyboard,
-- Claude Tabs opens that menu for a moment and closes it (Escape). The menu
-- also gives the time left before the weekly reset, which the file lacks.
---------------------------------------------------------------------------

local SHOW_USAGE = cfg.usage ~= false
local USAGE_REFRESH = SHOW_USAGE and cfg.usageRefresh ~= false
local USAGE_IDLE = cfg.usageIdle or 120   -- seconds without keyboard or mouse
local USAGE_STALE = 40 * 60               -- Claude reads at least every 15 min
local USAGE_RETRY = 30 * 60               -- between two tries for one account
local RESET_KEY = "claudeTabs.usageResetWindow"
local WEEK = 7 * 86400
-- profile id -> { lo = s, hi = s }: the weekly reset falls between lo and hi.
-- Each clue narrows it down: the menu's rounded "Resets 3d" (about 3 days from
-- now), and a drop of the weekly % in the history (a reset between those two
-- readings). The reset comes back every 7 days, so an old clue still holds,
-- a whole number of weeks later.
local resetWin = {}
local pokeAt = {}                          -- profile id -> last try (epoch s)

local function nowS() return hs.timer.secondsSinceEpoch() end

-- The same window, moved by whole weeks to the next reset still to come.
local function ahead(lo, hi, now)
  while hi <= now do lo, hi = lo + WEEK, hi + WEEK end
  return lo, hi
end

local function addResetClue(p, lo, hi)
  local now = nowS()
  lo, hi = ahead(lo, hi, now)
  local w = resetWin[p.id]
  if w then
    local wlo, whi = ahead(w.lo, w.hi, now)
    local nlo, nhi = math.max(lo, wlo), math.min(hi, whi)
    -- No overlap: the reset time changed. Start over from the new clue.
    if nlo < nhi then lo, hi = nlo, nhi end
  end
  if not w or w.lo ~= lo or w.hi ~= hi then
    resetWin[p.id] = { lo = lo, hi = hi }
    hs.settings.set(RESET_KEY, resetWin)
  end
end

-- Middle of the next reset window, and its width (seconds).
local function resetInfo(p)
  local w = resetWin[p.id]
  if not w then return nil end
  local lo, hi = ahead(w.lo, w.hi, nowS())
  return (lo + hi) / 2, hi - lo
end

-- Re-read an account's usage file if it changed. Returns true when it did.
local function readUsage(p)
  local path = dataDir(p) .. "/plan-usage-history.json"
  local attr = hs.fs.attributes(path)
  local mtime = attr and attr.modification or false
  if mtime == p.usageMtime then return false end
  p.usageMtime = mtime
  local s = mtime and readFile(path)
  local ok, d = pcall(function() return s and hs.json.decode(s) end)
  local samples = {}
  for _, x in ipairs(ok and type(d) == "table" and type(d.samples) == "table" and d.samples or {}) do
    if type(x) == "table" and tonumber(x.t) and type(x.u) == "table" then samples[#samples + 1] = x end
  end
  table.sort(samples, function(a, b) return a.t < b.t end)
  local last = samples[#samples]
  p.usage = last and { week = tonumber(last.u.sd), five = tonumber(last.u.fh), at = last.t / 1000 } or nil
  -- The weekly % only grows until the reset: the last clear drop between two
  -- close readings of this account dates the reset.
  local prev, drop
  for _, x in ipairs(samples) do
    if x.org == last.org then
      local a, b = prev and tonumber(prev.u.sd), tonumber(x.u.sd)
      if a and b and b < a and (b <= 1 or a - b >= 2) and x.t - prev.t <= 3 * 3600 * 1000 then
        drop = { prev.t / 1000, x.t / 1000 }
      end
      prev = x
    end
  end
  if drop then addResetClue(p, drop[1], drop[2]) end
  return true
end

-- "3j 7h", "7h", "<1h"
local function countdown(secs)
  local d, h = math.floor(secs / 86400), math.floor(secs % 86400 / 3600)
  if d > 0 then return d .. S.unitDay .. (h > 0 and (" " .. h .. S.unitHour) or "") end
  if h > 0 then return h .. S.unitHour end
  return "<1" .. S.unitHour
end

-- "dim. 17h" when known to the hour, else "~dim.".
local function resetLabel(p)
  local mid, width = resetInfo(p)
  if not mid then return nil end
  local exact = width <= 3 * 3600
  local d = os.date("*t", math.floor(exact and mid + 1800 or mid))
  local today = os.date("*t")
  local day = (d.year == today.year and d.yday == today.yday) and S.today or S.days[d.wday]
  return exact and S.resetAt:format(day, d.hour) or ("~" .. day), exact
end

-- Share of the week gone by (0 to 1), when the reset is known.
local function weekElapsed(p)
  local mid = resetInfo(p)
  if not mid then return nil end
  return math.max(0, math.min(1, 1 - (mid - nowS()) / WEEK))
end

-- "over": at this pace, over 100 % before the reset. "ahead": using it faster
-- than the week goes by. Without a known reset, plain thresholds.
local function pace(p)
  local u, e = p.usage.week, weekElapsed(p)
  if not e then return u >= 80 and "over" or u >= 50 and "ahead" or "ok" end
  if u >= 90 or (e >= 0.1 and u / e >= 100) then return "over" end
  if u >= 10 and u > e * 100 then return "ahead" end
  return "ok"
end
local PACE_COLORS = { over = "#FF453A", ahead = "#F5A623" }

local function usageStale(p)
  return not p.usage or nowS() - p.usage.at > USAGE_STALE
end

-- For the tab: "  ·  8 %  ·  ↻ dim. 17h", coloured by pace, dimmed when stale.
-- `style(color, font)` gives the tab's text attributes.
local function usageTag(p, style)
  if not SHOW_USAGE or not p.usage or not p.usage.week then return nil end
  local hex = PACE_COLORS[pace(p)]
  local color = hex and { hex = hex } or { white = 1 }
  color.alpha = usageStale(p) and 0.4 or 0.85
  local text = hs.styledtext.new("  ·  " .. S.pct:format(p.usage.week), style(color))
  local r = resetLabel(p)
  if r then
    local soft = { white = 1, alpha = color.alpha }
    text = text .. hs.styledtext.new("  ·  ", style(soft))
      -- The arrow is missing from Helvetica Neue: take it from the system font.
      .. hs.styledtext.new("↻ ", style(soft, { name = ".AppleSystemUIFont", size = 12 }))
      .. hs.styledtext.new(r, style(soft))
  end
  return text
end

-- For the menus: "semaine 8 % · ↻ dim. 17h (dans 3j 7h) · 5 h 3 % · il y a 4 min"
local function usageDetail(p)
  if not p.usage then return nil end
  local parts = {}
  if p.usage.week then
    local part = S.usageWeek:format(S.pct:format(p.usage.week))
    local r, exact = resetLabel(p)
    if r then
      local mid = resetInfo(p)
      part = part .. " · ↻ " .. r .. " (" .. S.inTime:format((exact and "" or "~")
        .. countdown(math.max(0, mid - nowS()))) .. ")"
    end
    parts[#parts + 1] = part
  end
  if p.usage.five then parts[#parts + 1] = S.usageFive:format(S.pct:format(p.usage.five)) end
  local age = nowS() - p.usage.at
  parts[#parts + 1] = age < 60 and S.usageNow
    or S.usageAge:format(age < 3600 and (math.floor(age / 60) .. " " .. S.unitMin) or countdown(age))
  return table.concat(parts, " · ")
end

-- Time to the weekly reset, from the open usage menu: a "Weekly · all models"
-- row followed by "12% · Resets 3d" (or "4h", "2d 5h"…). Claude rounds down:
-- "3d" is between 3 and 4 days. Returns the earliest and latest number of
-- seconds it can mean.
local UNITS = { d = 86400, h = 3600, m = 60 }
local function weeklyResetFromMenu(menu)
  for _, item in ipairs(menu:attributeValue("AXChildren") or {}) do
    local group = (item:attributeValue("AXChildren") or {})[1]
    local texts = {}
    for _, c in ipairs(group and group:attributeValue("AXChildren") or {}) do
      local v = c:attributeValue("AXValue")
      if type(v) == "string" then texts[#texts + 1] = v end
    end
    if texts[1] and texts[1]:match("^Weekly") and texts[2] then
      local rest = texts[2]:match("Resets%s+(.*)")
      if not rest then return nil end
      local secs, smallest = 0, nil
      for n, u in rest:gmatch("(%d+)%s*([dhm])") do
        secs = secs + tonumber(n) * UNITS[u]
        smallest = math.min(smallest or math.huge, UNITS[u])
      end
      if not smallest then return nil end
      return secs, secs + smallest
    end
  end
end

-- Open this account's usage menu (right-click on its Claude's menu bar icon),
-- read the reset time, close it. Claude counts that as "menu opened": it
-- refreshes now and keeps refreshing for 24 h. `done(ok)` is called after.
local function pokeUsage(p, done)
  done = done or function() end
  pokeAt[p.id] = nowS()
  local app = p.pid and hs.application.applicationForPID(p.pid)
  local ax = app and hs.axuielement.applicationElement(app)
  local bar = ax and ax:attributeValue("AXExtrasMenuBar")
  local icon = bar and (bar:attributeValue("AXChildren") or {})[1]
  local f = icon and icon:attributeValue("AXFrame")
  if not f then log.i("usage: no menu bar icon for " .. p.id); return done(false) end
  local pt = { x = f.x + f.w / 2, y = f.y + f.h / 2 }
  -- Only click if that spot really shows this Claude's icon (not hidden
  -- behind the notch, nor covered).
  local hit = hs.axuielement.systemElementAtPosition(pt)
  if not hit or hit:pid() ~= p.pid then
    log.i("usage: menu bar icon of " .. p.id .. " not visible"); return done(false)
  end
  local back = hs.mouse.absolutePosition()
  hs.eventtap.rightClick(pt)
  -- The menu opens under the icon: check it is there before pressing Escape,
  -- so the key can never reach a window (and stop a session). Claude can take
  -- a moment to build it: look for up to 2 s.
  local tries = 0
  local function check()
    tries = tries + 1
    local e = hs.axuielement.systemElementAtPosition({ x = pt.x, y = f.y + f.h + 20 })
    local open = e and e:pid() == p.pid and e:attributeValue("AXRole") == "AXMenuItem"
    if not open and tries < 8 then hs.timer.doAfter(0.25, check); return end
    if open then
      local lo, hi = weeklyResetFromMenu(e:attributeValue("AXParent"))
      if lo then addResetClue(p, nowS() + lo - 60, nowS() + hi + 60) end
      hs.eventtap.keyStroke({}, "escape", 0)
      log.i("usage: opened the usage menu of " .. p.id)
    else
      log.i("usage: menu of " .. p.id .. " did not open")
    end
    hs.mouse.absolutePosition(back)
    done(open)
  end
  hs.timer.doAfter(0.4, check)
end

---------------------------------------------------------------------------
-- Tab bar and menu bar item
---------------------------------------------------------------------------

local COLORS = {
  bg = { hex = "#1B1B1D" },
  tab = { hex = "#2C2C2F" },
  working = { hex = "#5E9BFF" },
  done = { hex = "#34C759" },
  attention = { hex = "#FF453A" },
}

local canvas, menubar
local draw, drawBar

local function stateText(p)
  if signInTarget == p.id then return S.signInHint end
  if not p.pid then return S.closed end
  return ""
end

-- Counters as text, for the menu: "1 working · 3 done · 1 waiting for you".
local function countsText(p)
  local w, d, a = counts(p)
  local parts = {}
  if w > 0 then parts[#parts + 1] = S.working(w) end
  if d > 0 then parts[#parts + 1] = S.done(d) end
  if a > 0 then parts[#parts + 1] = S.waiting(a) end
  return table.concat(parts, " · ")
end

-- Badges, left to right: working (⋯ 2), done (✓ 1), waiting for you (! 1).
local GLYPHS = { working = "⋯", done = "✓", attention = "!" }
local BADGE_H, BADGE_GAP = 16, 4
local UI_FONT = ".AppleSystemUIFont"
local queueW = 0   -- width of the "waiting for you" button, 0 when hidden
local hitBadges = {}  -- tab index -> { x1, x2 } of its badges on the bar

local function pillText(glyph, label, color)
  return hs.styledtext.new(glyph .. " ", { font = { name = UI_FONT, size = 11 }, color = color })
    .. hs.styledtext.new(label, { font = { name = "HelveticaNeue-Bold", size = 11 }, color = color })
end

local function badgeList(p)
  local w, d, a = counts(p)
  local list = {}
  local function add(n, state, textColor)
    if n == 0 then return end
    local t = pillText(GLYPHS[state], n > 99 and "99+" or tostring(n), textColor)
    list[#list + 1] = { text = t, color = COLORS[state], w = math.ceil(hs.drawing.getTextDrawingSize(t).w) + 12 }
  end
  add(w, "working", { hex = "#0B2A55" })
  add(d, "done", { hex = "#0E3B18" })
  add(a, "attention", { white = 1 })
  return list
end

---------------------------------------------------------------------------
-- Session menus: click a tab's badges for its sessions, the red "waiting for
-- you" button (or the menu bar item) for all accounts. Click a session to
-- open it in its account; ⌥-click one that waits to drop it until its next turn.
---------------------------------------------------------------------------

local ORDER = { "attention", "working", "done" }
local SECTION = { attention = S.secWaiting, working = S.secWorking, done = S.secDone }

local function agoText(ms)
  local s = math.max(0, (nowMs() - ms) / 1000)
  if s < 3600 then return math.max(1, math.floor(s / 60)) .. " " .. S.unitMin end
  if s < 86400 then return math.floor(s / 3600) .. " " .. S.unitHour end
  return math.floor(s / 86400) .. " " .. S.unitDay
end

local function truncate(s, n)
  local len = utf8.len(s)
  if len and len > n then return s:sub(1, utf8.offset(s, n) - 1) .. "…" end
  return s
end

local function sortedEntries(list, state)
  local l = {}
  for _, e in ipairs(list) do if e.state == state then l[#l + 1] = e end end
  -- Waiting: oldest first. Others: latest first.
  table.sort(l, function(a, b)
    if state == "attention" then return a.at < b.at end
    return a.at > b.at
  end)
  return l
end

local function allEntries(state)
  local all = {}
  for _, p in ipairs(profiles) do
    for _, e in ipairs(p.view or {}) do all[#all + 1] = e end
  end
  return sortedEntries(all, state)
end

local function sessionItem(e, withAccount)
  local font = { name = UI_FONT, size = 13 }
  -- System colours: they follow the menu's light or dark look.
  local label = { list = "System", name = "labelColor" }
  local grey = { list = "System", name = "secondaryLabelColor" }
  local t = hs.styledtext.new(GLYPHS[e.state] .. "  ", { color = COLORS[e.state], font = font })
  if withAccount then t = t .. hs.styledtext.new(e.p.label .. "   ", { color = { hex = e.p.color }, font = font }) end
  t = t .. hs.styledtext.new(truncate(e.title, 60), { font = font, color = label })
    .. hs.styledtext.new("   " .. agoText(e.at), { color = grey, font = { name = UI_FONT, size = 12 } })
  local sub = {}
  if e.why then sub[#sub + 1] = e.why end
  if e.agents and e.agents > 0 then sub[#sub + 1] = S.agents(e.agents) end
  if #sub > 0 then
    t = t .. hs.styledtext.new("\n      " .. truncate(table.concat(sub, " · "), 90),
      { color = grey, font = { name = UI_FONT, size = 11 } })
  end
  return {
    title = t,
    fn = function(mods)
      if mods and mods.alt and e.edge then M.dismiss(e.p.id, e.id, e.edge)
      else M.openSession(e.p.id, e.id) end
    end,
  }
end

local function dismissHint(items, entries)
  for _, e in ipairs(entries) do
    if e.edge then
      items[#items + 1] = { title = "-" }
      items[#items + 1] = { title = S.dismissHint, disabled = true }
      return
    end
  end
end

-- Sections are open; click a section's title to fold or unfold it (kept
-- across menus and reloads). `reopen` shows the menu again in the same place,
-- since a menu closes on any click.
local FOLD_KEY = "claudeTabs.folded"
local folded = hs.settings.get(FOLD_KEY) or {}

local function addSection(items, st, list, withAccount, reopen, label)
  if #list == 0 then return end
  local t = hs.styledtext.new((folded[st] and "▸  " or "▾  ") .. (label or SECTION[st]) .. "  (" .. #list .. ")",
    { color = { list = "System", name = "secondaryLabelColor" }, font = { name = UI_FONT, size = 12 } })
  items[#items + 1] = { title = t, fn = function()
    folded[st] = (not folded[st]) or nil
    hs.settings.set(FOLD_KEY, folded)
    if reopen then hs.timer.doAfter(0.05, reopen) end
  end }
  if not folded[st] then
    for _, e in ipairs(list) do items[#items + 1] = sessionItem(e, withAccount) end
  end
end

-- One account's sessions, by state.
local function sessionItems(p, reopen)
  local items = {}
  for _, st in ipairs(ORDER) do
    addSection(items, st, sortedEntries(p.view or {}, st), false, reopen)
  end
  if #items == 0 then items[1] = { title = S.noSessions, disabled = true } end
  return items
end

-- All accounts: the sessions waiting for you (oldest first), working, done.
local function queueItems(reopen)
  local items = {}
  local waiting = allEntries("attention")
  if #waiting == 0 then items[1] = { title = S.noneWaiting, disabled = true } end
  addSection(items, "attention", waiting, true, reopen, S.queueTitle)
  addSection(items, "working", allEntries("working"), true, reopen)
  addSection(items, "done", allEntries("done"), true, reopen)
  items[#items + 1] = { title = "-" }
  items[#items + 1] = { title = S.nextWaiting, disabled = #waiting == 0, fn = function() M.nextWaiting() end }
  dismissHint(items, waiting)
  return items
end

-- Pop up the menu build(reopen) returns, at `at` (else under the mouse).
local function popup(build, at)
  local pos = at or hs.mouse.absolutePosition()
  local function open()
    if M.tabPopup then M.tabPopup:delete() end
    M.tabPopup = hs.menubar.new(false)
    M.tabPopup:setMenu(build(open))
    M.tabPopup:popupMenu(pos)
  end
  open()
end

local function sessionsMenu(p, at)
  popup(function(reopen)
    buildView(p)
    local items = sessionItems(p, reopen)
    dismissHint(items, sortedEntries(p.view or {}, "attention"))
    return items
  end, at)
end

-- The sessions panel (panel.lua), all accounts or one; at: its anchor, else
-- under the mouse. The menus stay for checks (M.menuText) and the tab menu.
function M.queueMenu(at)
  if M.panel then M.panel.toggle(at) else popup(function(reopen) buildViews(); return queueItems(reopen) end, at) end
end

function M.sessionsMenu(id, at)
  if not byId[id] then return end
  if M.panel then M.panel.toggle(at, id) else sessionsMenu(byId[id], at) end
end

-- The text of a menu ("queue", or a tab's id), for checks.
function M.menuText(which)
  buildViews()
  local items = which == "queue" and queueItems() or (byId[which] and sessionItems(byId[which])) or {}
  local out = {}
  local function add(list, indent)
    for _, it in ipairs(list) do
      local t = type(it.title) == "string" and it.title or it.title:getString()
      out[#out + 1] = indent .. (it.disabled and "(·) " or "") .. t:gsub("\n", "\n" .. indent)
      if it.menu then add(it.menu, indent .. "    ") end
    end
  end
  add(items, "")
  return table.concat(out, "\n")
end

-- Open a session in its account (or just that account, when it is unknown).
function M.openSession(profileId, sessionId)
  local p = byId[profileId]
  if not p then return end
  if not sessionId then M.switchTo(p.id); return end
  -- A closed account is started first, then the session opened in it.
  whenRunning(p, function()
    M.sendLink("claude://code/continue?session=" .. sessionId, p.id, true)
  end, function() hs.alert.show(S.notRunning) end)
end

-- Take a session off the lists (from another script): a waiting one
-- until its next turn, a finished one as read.
-- Hide a session from the waiting, stopped and done lists until its next turn
-- (it shows under "Seen" meanwhile). A session at work stays.
function M.dismissEntry(profileId, sessionId)
  local p = byId[profileId]
  if not p or not sessionId then return end
  local edge
  for _, e in ipairs(p.view or {}) do
    if e.id == sessionId and e.edge then edge = e.edge end
  end
  for cli, h in pairs(p.sessions) do
    if h.file and h.file:find(sessionId, 1, true) and h.state ~= "working" then
      local k = decodeSession(h.file)
      edge = edge or (k and k.edge)
      p.sessions[cli] = nil
    end
  end
  if not edge then
    for _, c in pairs(fileCache) do
      if c.info and c.info.id == sessionId then edge = c.info.edge end
    end
  end
  saveSessions()
  if edge then M.dismiss(p.id, sessionId, edge) else buildView(p); draw() end
end

-- Hide a seen session from the panel until its next turn.
function M.hideSeen(profileId, sessionId, edge)
  dismissed["seen:" .. sessionId] = edge or 0
  hs.settings.set(DISMISS_KEY, dismissed)
  local p = byId[profileId]
  if p then buildView(p) end
end

-- Drop a waiting session from the lists until its next turn.
function M.dismiss(profileId, sessionId, edge)
  dismissed[sessionId] = edge
  hs.settings.set(DISMISS_KEY, dismissed)
  local p = byId[profileId]
  if p then buildView(p) end
  draw()
end

-- ⌃⌥N: the oldest session waiting for you, then the next one at each press.
local lastJump
function M.nextWaiting()
  buildViews()
  local l = allEntries("attention")
  if #l == 0 then hs.alert.show(S.noneWaiting); return end
  local pick = l[1]
  for i, e in ipairs(l) do
    if e.id ~= nil and e.id == lastJump and l[i + 1] then pick = l[i + 1] end
  end
  lastJump = pick.id
  M.openSession(pick.p.id, pick.id)
end

-- Put every tab's window at the group's place (without changing the front one).
local function applyGroup()
  for _, p in ipairs(profiles) do
    local w = profileWindow(p)
    if w then
      if w:isFullScreen() then
        placeWindow(w)
      else
        w:setFrame(zone().win, 0)
        -- When changing screens, macOS sometimes caps the size on the first try.
        hs.timer.doAfter(0.4, function() placeWindow(w) end)
      end
    end
  end
  drawBar()
end

-- Fill the screen the group is on (or the given one), bar included. Without
-- autoFill, doing it again restores the previous size, like a window's green button.
local beforeFill
function M.fillScreen(screen)
  if not WINDOW_MODE then return end
  screen = screen or groupScreen()
  local target = screen:frame()
  local g = currentGroupFrame()
  local filled = sameRect(g, target)
  if AUTO_FILL then
    if not filled then setGroupFrame(target) end
  elseif filled and beforeFill and onSomeScreen(beforeFill) then
    setGroupFrame(beforeFill)
    beforeFill = nil
  else
    if not filled then beforeFill = hs.geometry.rect(g.x, g.y, g.w, g.h) end
    setGroupFrame(target)
  end
  applyGroup()
end

-- Move the group to the next screen and fill it.
function M.nextScreen()
  if not WINDOW_MODE then return end
  beforeFill = nil
  setGroupFrame(groupScreen():next():frame())
  applyGroup()
end

-- Click on a tab = switch. In window mode, dragging the bar moves the whole
-- group like a title bar, and double-clicking it fills the screen.
local dragTap
local lastDown = { t = 0, x = -100 }
local PLUS_W = cfg.addButton == false and 0 or 32
local tabMenu, tabMenuItems  -- defined with the tab actions below
local function tabWidth() return (zone().bar.w - PLUS_W - queueW) / #profiles end

local function onBarClick(_, msg, _, x, _)
  if msg ~= "mouseDown" then return end
  local buttons = hs.eventtap.checkMouseButtons()
  local flags = hs.eventtap.checkKeyboardModifiers()
  local onPlus = PLUS_W > 0 and x >= zone().bar.w - PLUS_W
  if onPlus then
    hs.timer.doAfter(0, function() M.addProfile() end)
    return
  end
  local bar = zone().bar
  local under = { x = bar.x + x, y = bar.y + bar.h }
  if queueW > 0 and x >= zone().bar.w - PLUS_W - queueW then
    hs.timer.doAfter(0, function() M.queueMenu(under) end)
    return
  end
  -- Right-click (or ctrl-click) on a tab: its menu.
  if buttons.right or flags.ctrl then
    local p = profiles[math.floor(x / tabWidth()) + 1]
    if p then hs.timer.doAfter(0, function() tabMenu(p) end) end
    return
  end
  -- Click on a tab's badges: its sessions.
  local hb = hitBadges[math.floor(x / tabWidth()) + 1]
  if hb and x >= hb[1] and x <= hb[2] then
    local p = profiles[math.floor(x / tabWidth()) + 1]
    hs.timer.doAfter(0, function() M.sessionsMenu(p.id, under) end)
    return
  end
  local now = hs.timer.secondsSinceEpoch()
  if WINDOW_MODE and now - lastDown.t < 0.35 and math.abs(x - lastDown.x) < 6 then
    lastDown.t = 0
    if dragTap then dragTap:stop(); dragTap = nil end
    M.fillScreen()
    return
  end
  lastDown = { t = now, x = x }
  local i = math.floor(x / tabWidth()) + 1
  if not WINDOW_MODE then
    if profiles[i] then M.switchTo(profiles[i].id) end
    return
  end
  local types = hs.eventtap.event.types
  local start = hs.mouse.absolutePosition()
  local g0 = currentGroupFrame()
  local p = activeId and byId[activeId]
  local w = p and profileWindow(p)
  local moved = false
  if dragTap then dragTap:stop() end
  dragTap = hs.eventtap.new({ types.leftMouseDragged, types.leftMouseUp }, function(e)
    local pos = hs.mouse.absolutePosition()
    local dx, dy = pos.x - start.x, pos.y - start.y
    if e:getType() == types.leftMouseUp then
      dragTap:stop(); dragTap = nil
      if moved then
        if AUTO_FILL then
          -- Dropped on a screen: the group fills it.
          local target = hs.mouse.getCurrentScreen() or groupScreen()
          setGroupFrame(target:frame())
          applyGroup()
        else
          setGroupFrame(hs.geometry.rect(g0.x + dx, g0.y + dy, g0.w, g0.h))
          if w then w:setFrame(zone().win, 0) end
          drawBar()
        end
      elseif profiles[i] then
        M.switchTo(profiles[i].id)
      end
      return false
    end
    if not moved and math.abs(dx) + math.abs(dy) < 4 then return false end
    moved = true
    groupFrame = hs.geometry.rect(g0.x + dx, g0.y + dy, g0.w, g0.h)
    canvas:topLeft({ x = groupFrame.x, y = groupFrame.y })
    if w then w:setTopLeft({ x = groupFrame.x, y = groupFrame.y + BAR_H }) end
    return false
  end):start()
end

drawBar = function()
  local z = zone()
  if not canvas then
    canvas = hs.canvas.new(z.bar)
    canvas:level(cfg.alwaysOnTop ~= false and hs.canvas.windowLevels.floating
      or hs.canvas.windowLevels.normal)
    canvas:behavior({ "canJoinAllSpaces", "stationary" })
    canvas:clickActivating(false)
    canvas:canvasMouseEvents(true, false, false, false)
    canvas:mouseCallback(onBarClick)
  else
    canvas:frame(z.bar)
  end

  -- The red "waiting for you" button, before the "+": only when a session
  -- of some account waits for you. "! 2 · 3 h" (the oldest wait).
  local waiting = allEntries("attention")
  local queueText
  if #waiting > 0 then
    queueText = pillText(GLYPHS.attention, #waiting .. "  ·  " .. agoText(waiting[1].at), { white = 1 })
    queueW = math.ceil(hs.drawing.getTextDrawingSize(queueText).w) + 26
  else
    queueW = 0
  end
  local tabW = (z.bar.w - PLUS_W - queueW) / #profiles
  local els = { { type = "rectangle", action = "fill", fillColor = COLORS.bg } }
  if queueText then
    local qx = z.bar.w - PLUS_W - queueW
    els[#els + 1] = {
      type = "rectangle", action = "fill", fillColor = COLORS.attention,
      frame = { x = qx + 4, y = 5, w = queueW - 6, h = BAR_H - 10 },
      roundedRectRadii = { xRadius = (BAR_H - 10) / 2, yRadius = (BAR_H - 10) / 2 },
    }
    els[#els + 1] = {
      type = "text",
      frame = { x = qx + 4, y = BAR_H / 2 - 7, w = queueW - 6, h = 15 },
      text = queueText:setStyle({ paragraphStyle = { alignment = "center" } }),
    }
  end
  if PLUS_W > 0 then  -- "+" button after the last tab: add an account
    els[#els + 1] = {
      type = "text",
      frame = { x = z.bar.w - PLUS_W, y = (BAR_H - 22) / 2, w = PLUS_W, h = 22 },
      text = hs.styledtext.new("+", {
        font = { name = "HelveticaNeue-Light", size = 20 },
        color = { white = 1, alpha = 0.7 },
        paragraphStyle = { alignment = "center" },
      }),
    }
  end
  for i, p in ipairs(profiles) do
    local x0 = (i - 1) * tabW
    local active = (p.id == activeId) and p.pid ~= nil
    local _, nDone, nAtt = counts(p)
    local fill = { hex = p.color, alpha = 0.9 }
    if not active then
      fill = (nDone > 0 or nAtt > 0) and { hex = p.color, alpha = 0.35 } or COLORS.tab
    end
    local badges = badgeList(p)
    local badgesW = 0
    for _, b in ipairs(badges) do badgesW = badgesW + b.w + BADGE_GAP end
    els[#els + 1] = {
      type = "rectangle", action = "fill", fillColor = fill,
      frame = { x = x0 + 3, y = 3, w = tabW - 6, h = BAR_H - 6 },
      roundedRectRadii = { xRadius = 6, yRadius = 6 },
    }
    local week = SHOW_USAGE and p.usage and p.usage.week
    if week then
      -- Usage gauge, in the account's colour (or the pace's): the bar is the
      -- weekly usage, the tick how much of the week has gone by.
      local mx, mw = x0 + 10, tabW - 20
      local paceHex = PACE_COLORS[pace(p)]
      local dim = usageStale(p) and 0.5 or 1
      els[#els + 1] = {
        type = "rectangle", action = "fill",
        fillColor = active and { white = 0, alpha = 0.25 } or { white = 1, alpha = 0.15 },
        frame = { x = mx, y = BAR_H - 7, w = mw, h = 3 },
        roundedRectRadii = { xRadius = 1.5, yRadius = 1.5 },
      }
      els[#els + 1] = {
        type = "rectangle", action = "fill",
        fillColor = { hex = paceHex or (active and "#FFFFFF" or p.color), alpha = dim },
        frame = { x = mx, y = BAR_H - 7, w = math.max(2, mw * math.min(week, 100) / 100), h = 3 },
        roundedRectRadii = { xRadius = 1.5, yRadius = 1.5 },
      }
      local e = weekElapsed(p)
      if e then
        els[#els + 1] = {
          type = "rectangle", action = "fill",
          fillColor = active and { hex = "#1B1B1D", alpha = 0.9 } or { white = 1, alpha = 0.9 },
          frame = { x = mx + mw * e - 1, y = BAR_H - 9, w = 2, h = 7 },
        }
      end
    elseif not active then  -- coloured underline to recognise the account
      els[#els + 1] = {
        type = "rectangle", action = "fill", fillColor = { hex = p.color },
        frame = { x = x0 + 3, y = BAR_H - 5, w = tabW - 6, h = 2 },
      }
    end
    local label = i .. "  " .. p.label
    local st = stateText(p)
    if st ~= "" then label = label .. "  ·  " .. st end
    local function style(color, font)
      return {
        font = font or { name = active and "HelveticaNeue-Medium" or "Helvetica Neue", size = 13 },
        color = color,
        paragraphStyle = { alignment = "center", lineBreak = "truncateTail" },
      }
    end
    local text = hs.styledtext.new(label, style({ white = 1, alpha = p.pid and 1 or 0.45 }))
    local tag = usageTag(p, style)
    if tag then text = text .. tag end
    els[#els + 1] = {
      type = "text",
      frame = { x = x0 + 12, y = (BAR_H - 17) / 2, w = tabW - 24 - badgesW, h = 18 },
      text = text,
    }
    local bx = x0 + tabW - 8 - badgesW + BADGE_GAP
    hitBadges[i] = #badges > 0 and { bx - 4, x0 + tabW - 4 } or nil
    for _, b in ipairs(badges) do
      els[#els + 1] = {
        type = "rectangle", action = "fill", fillColor = b.color,
        frame = { x = bx, y = BAR_H / 2 - BADGE_H / 2, w = b.w, h = BADGE_H },
        roundedRectRadii = { xRadius = BADGE_H / 2, yRadius = BADGE_H / 2 },
      }
      els[#els + 1] = {
        type = "text",
        frame = { x = bx, y = BAR_H / 2 - 7, w = b.w, h = 15 },
        text = b.text:setStyle({ paragraphStyle = { alignment = "center" } }),
      }
      bx = bx + b.w + BADGE_GAP
    end
  end
  canvas:replaceElements(els)
  if barVisible() then canvas:show() else canvas:hide() end
end

local menubarItems  -- below

local function drawMenubar()
  if cfg.menubar == false then return end
  if not menubar then menubar = hs.menubar.new() end
  local work, done, att = 0, 0, 0
  for _, p in ipairs(profiles) do
    local w, d, a = counts(p)
    work, done, att = work + w, done + d, att + a
  end
  local font = { size = 13 }
  local title = hs.styledtext.new("✳︎", { color = { white = 0.6 }, font = { size = 14 } })
  if work > 0 then title = title .. hs.styledtext.new(" " .. work, { color = COLORS.working, font = font }) end
  if done > 0 then title = title .. hs.styledtext.new(" " .. done, { color = COLORS.done, font = font }) end
  if att > 0 then title = title .. hs.styledtext.new(" " .. att, { color = COLORS.attention, font = font }) end
  menubar:setTitle(title)
  -- Click: the sessions panel. ⌥-click (or its "More…"): the menu (accounts, settings).
  local function under()
    local f = menubar:frame()
    return f and { x = f.x + f.w / 2, y = f.y + f.h } or nil
  end
  if M.panel then
    menubar:setMenu(nil)
    menubar:setClickCallback(function(mods)
      if mods and (mods.alt or mods.ctrl) then M.moreMenu(under()) else M.panel.toggle(under()) end
    end)
  else
    menubar:setMenu(function() return menubarItems() end)
  end
end

-- The panel as it opens when the Mac is left alone (if there is anything to show).
function M.showIdlePanel()
  if not M.panel then return false end
  buildViews()
  local any = false
  for _, p in ipairs(profiles) do if p.view and #p.view > 0 then any = true end end
  if not any then return false end
  local bar = zone().bar
  -- Just inside the bar: its right edge is often the screen's, already outside it.
  M.panel.open({ x = bar.x + bar.w - 1, y = bar.y + bar.h - 1 }, nil, { big = true })
  return true
end

-- The menu bar's menu, as a pop-up (from the panel's "More…" or ⌥-click).
function M.moreMenu(at)
  popup(menubarItems, at)
end

menubarItems = function(reopen)
  buildViews()
  -- The sessions themselves are in the panel; without it, in this menu.
  local items = M.panel and {} or queueItems(reopen)
  if #items > 0 then items[#items + 1] = { title = "-" } end
  for i, p in ipairs(profiles) do
    local st = stateText(p)
    if st == "" then st = countsText(p) end
    items[#items + 1] = {
      title = i .. "  " .. p.label .. (st ~= "" and ("  —  " .. st) or ""),
      checked = (p.id == activeId),
      fn = function() M.switchTo(p.id) end,
    }
    local u = SHOW_USAGE and usageDetail(p)
    if u then items[#items + 1] = { title = "      " .. u, disabled = true } end
  end
  items[#items + 1] = { title = "-" }
  local active = activeId and byId[activeId]
  if signInTarget then
    items[#items + 1] = { title = S.menuStopSignIn:format(byId[signInTarget].label),
      fn = function() M.stopSignIn() end }
  else
    items[#items + 1] = {
      title = S.menuSignIn:format(active and active.label or "?"),
      disabled = not active,
      fn = function() M.startSignIn() end,
    }
  end
  items[#items + 1] = { title = "-" }
  if WINDOW_MODE then
    items[#items + 1] = { title = S.menuFill, fn = function() M.fillScreen() end }
    items[#items + 1] = { title = S.menuNextScreen, fn = function() M.nextScreen() end }
    items[#items + 1] = { title = "-" }
  end
  items[#items + 1] = { title = S.menuAdd, fn = function() M.addProfile() end }
  items[#items + 1] = { title = "-" }
  items[#items + 1] = { title = S.menuConfig, fn = function()
    hs.execute("open -t " .. shq(DIR .. "/config.lua")) end }
  items[#items + 1] = { title = S.menuReload, fn = hs.reload }
  return items
end

---------------------------------------------------------------------------
-- Hand-off to another account (`claude-tabs handoff`, src/claude-tabs)
---------------------------------------------------------------------------
-- The command writes the brief to HANDOFF_DIR/<id>.prompt and calls
-- hammerspoon://claude-tabs-handoff?id=…&to=…&folder=…&from=<Claude pid>.
-- Claude Tabs sends claude://code/new?q=<brief>&folder=<folder> to the target
-- account: a new session in that folder with the brief typed in, not sent (you
-- read it and press Enter). The outcome goes to HANDOFF_DIR/<id>.result.
-- ACCOUNTS_FILE lists the accounts for `claude-tabs accounts`.

local HANDOFF_DIR = DIR .. "/handoff"
local ACCOUNTS_FILE = DIR .. "/accounts.tsv"
local PROMPT_MAX = 14000  -- Claude keeps the first 14336 characters of a code/new link's prompt
local HANDOFF_LOG = HANDOFF_DIR .. "/log.txt"

-- Each step of a hand-off, also in handoff/log.txt (`claude-tabs` shows its
-- end when a hand-off fails), cut back when it passes 64 KB.
local function hlog(msg)
  log.i("hand-off: " .. msg)
  local attrs = hs.fs.attributes(HANDOFF_LOG)
  local f = io.open(HANDOFF_LOG, attrs and attrs.size > 65536 and "w" or "a")
  if f then f:write(os.date("%H:%M:%S "), msg, "\n"); f:close() end
end

local function urlencode(str)
  return (str:gsub("[^%w%-%._~]", function(c) return ("%%%02X"):format(c:byte()) end))
end

local function oneLine(str) return (tostring(str or ""):gsub("[\t\r\n]+", " ")) end

-- One line per account, tab-separated, in English (read by agents):
-- id, label, pid or -, weekly %, 5-hour %, weekly reset, minutes since the reading, notes.
local function writeAccounts()
  local lines = {}
  for _, p in ipairs(profiles) do
    local u = p.usage
    local reset = "-"
    local mid, width = resetInfo(p)
    if mid then
      reset = width <= 3 * 3600 and os.date("%a %H:00", math.floor(mid + 1800)) or ("~" .. os.date("%a", math.floor(mid)))
    end
    lines[#lines + 1] = table.concat({
      p.id, oneLine(p.label), p.pid and tostring(math.tointeger(p.pid)) or "-",
      u and u.week and tostring(math.floor(u.week)) or "-",
      u and u.five and tostring(math.floor(u.five)) or "-",
      reset, u and tostring(math.floor((nowS() - u.at) / 60)) or "-",
      p.notes and oneLine(p.notes) or "",
    }, "\t")
  end
  local text = table.concat(lines, "\n") .. "\n"
  if text ~= M.accountsText then
    M.accountsText = text
    writeFile(ACCOUNTS_FILE, text)
  end
end

-- "auto": the account with the most weekly usage left, other than `from`;
-- one near its 5-hour limit comes after the others, one never read comes last.
local function pickAuto(from)
  local best, bestScore
  for _, p in ipairs(profiles) do
    if p ~= from then
      local u = p.usage
      local score = (u and u.week) or 200
      if u and u.five and u.five >= 90 then score = score + 100 end
      if not bestScore or score < bestScore then best, bestScore = p, score end
    end
  end
  return best
end

-- Auto-send (config.handoffAutoSend): press Enter in the new session for you,
-- but only once its message box holds the brief and has the focus, the
-- account is in front, and you have not typed for a moment. Anything else in
-- front (a "trust this folder?" prompt…) and the brief stays typed for you.
local AUTO_SEND_WAIT = 25  -- seconds

local function squash(str) return (str:gsub("%s+", " "):gsub("^ ", "")) end

-- The element that has the focus in the account, when it is a text area
-- holding the brief. One accessibility call, not a walk of the window: with
-- its interface exposed, Claude's tree holds the whole conversation, and
-- walking it would freeze Hammerspoon.
local function focusedBrief(ax, head)
  local f = ax:attributeValue("AXFocusedUIElement")
  if not f then return nil, "nothing" end
  local role = f:attributeValue("AXRole")
  if role ~= "AXTextArea" then return nil, tostring(role) end
  local v = f:attributeValue("AXValue")
  if type(v) ~= "string" or not squash(v):find(head, 1, true) then return nil, "an empty or other text area" end
  return f
end

-- done(sent, why): sent = true when Enter went in and the brief left the box.
local function autoSend(p, prompt, done)
  local app = p.pid and hs.application.applicationForPID(p.pid)
  if not app then return done(false, "account not running") end
  local ax = hs.axuielement.applicationElement(app)
  ax:setTimeout(1)  -- never wait long on a busy Claude
  ax:setAttributeValue("AXManualAccessibility", true)  -- Electron exposes its UI to accessibility on request
  local head = squash(prompt):sub(1, 60)
  local start, why, logged = os.time(), "the brief did not show up", nil
  local timer, searching, seen, gone
  local function waitFor(reason)
    why = reason
    if reason ~= logged then hlog("auto-send waits: " .. reason); logged = reason end
  end
  hlog("auto-send: waiting for the brief in " .. p.label)
  local tick
  timer = hs.timer.doEvery(0.5, function()
    local ok, err = pcall(tick)
    if not ok then
      timer:stop()
      if type(searching) == "userdata" then pcall(function() searching:cancel() end) end
      hlog("auto-send error: " .. tostring(err))
      done(false, "error: " .. tostring(err))
    end
  end)
  tick = function()
    if os.time() - start > AUTO_SEND_WAIT then
      timer:stop()
      if type(searching) == "userdata" then pcall(function() searching:cancel() end) end
      return done(false, why)
    end
    if gone then  -- the brief was in the box, and left it: someone sent it
      timer:stop()
      hlog("auto-send: the brief was sent by someone else")
      return done(true)
    end
    if not isFrontmost(p) then return waitFor(p.label .. " was not in front") end
    local box, other = focusedBrief(ax, head)
    if box then seen = true end
    if not box then
      -- Look for the message box holding the brief and give it the focus.
      -- elementSearch walks the window a bit at a time without blocking.
      if not searching then
        local win = ax:attributeValue("AXFocusedWindow")
        if win then
          hlog("auto-send: searching the window for the message box")
          local token = {}
          searching = token
          local obj = win:elementSearch(function(msg, found)
            searching = nil
            local area = found and found[1]
            hlog("auto-send: search " .. tostring(msg) .. ", " .. (area and "box found, focusing it" or "no box"))
            if area then seen = true; area:setAttributeValue("AXFocused", true)
            elseif seen and msg == "completed" then gone = true end
          end, function(e)
            if e:attributeValue("AXRole") ~= "AXTextArea" then return false end
            local v = e:attributeValue("AXValue")
            return type(v) == "string" and squash(v):find(head, 1, true) ~= nil
          end, { count = 1 })
          if searching == token then searching = obj end  -- (unless the search already ended)
        end
      end
      return waitFor("the focus in " .. p.label .. " was on " .. other .. ", not on the brief")
    end
    if hs.host.idleTime() < 1 then return waitFor("you were using the keyboard or mouse") end
    timer:stop()
    hlog("auto-send: pressing Enter in " .. p.label)
    hs.eventtap.keyStroke({}, "return", 20000, app)
    hs.timer.doAfter(1.5, function()
      local v = box:attributeValue("AXValue")
      local still = type(v) == "string" and squash(v):find(head, 1, true)
      done(not still, still and "Enter did not send it" or nil)
    end)
  end
end

local function findAccount(name)
  name = (name or ""):lower()
  for _, p in ipairs(profiles) do
    if p.id:lower() == name or p.label:lower() == name then return p end
  end
end

local function onHandoff(_, params)
  local id = params.id
  if not id or not id:match("^[%w%-]+$") then return end
  local function result(ok, text)
    hlog(id .. " " .. (ok and "ok: " or "error: ") .. text:gsub("\n", " / "))
    writeFile(HANDOFF_DIR .. "/" .. id .. ".result", (ok and "ok\n" or "error\n") .. text .. "\n")
  end
  hlog(id .. " received: to=" .. tostring(params.to) .. " folder=" .. tostring(params.folder))
  local promptFile = HANDOFF_DIR .. "/" .. id .. ".prompt"
  local prompt = readFile(promptFile)
  os.remove(promptFile)
  if not prompt or not prompt:find("%S") then return result(false, "empty brief") end
  local len = utf8.len(prompt) or #prompt
  if len > PROMPT_MAX then
    return result(false, ("brief too long: %d characters, at most %d"):format(len, PROMPT_MAX))
  end
  local folder = params.folder or ""
  local attrs = folder:sub(1, 1) == "/" and hs.fs.attributes(folder)
  if not attrs or attrs.mode ~= "directory" then return result(false, "not a folder: " .. folder) end
  refresh()
  local from = pidProfile(tonumber(params.from))
  local p
  if (params.to or "auto") == "auto" then p = pickAuto(from) else p = findAccount(params.to) end
  if not p then
    local names = {}
    for _, q in ipairs(profiles) do names[#names + 1] = q.id end
    return result(false, "unknown account \"" .. tostring(params.to) .. "\" (accounts: " .. table.concat(names, ", ") .. ")")
  end
  local url = "claude://code/new?q=" .. urlencode(prompt) .. "&folder=" .. urlencode(folder)
  local function send()
    if M.sendLink(url, p.id, true) then
      hlog("link sent to " .. p.id .. " in " .. folder)
      local who = p.label .. " (" .. p.id .. ")"
      if not cfg.handoffAutoSend then
        hs.alert.show(S.handoffReady:format(p.label), 6)
        return result(true, who .. "\ntyped")
      end
      autoSend(p, prompt, function(sent, why)
        if sent then
          log.i("hand-off sent in " .. p.id)
          hs.alert.show(S.handoffStarted:format(p.label), 4)
          result(true, who .. "\nsent")
        else
          log.w("hand-off not sent in " .. p.id .. ": " .. tostring(why))
          hs.alert.show(S.handoffReady:format(p.label), 6)
          result(true, who .. "\ntyped: " .. tostring(why))
        end
      end)
    else
      result(false, "could not send the link to " .. p.label)
    end
  end
  whenRunning(p, send, function() result(false, p.label .. " did not start") end)
end

-- Other scripts can be told when the sessions' states change: ClaudeTabs.onChange(fn).
M.listeners = {}
function M.onChange(fn) M.listeners[#M.listeners + 1] = fn end

local lastSig
-- A session stopped by the usage limit: say so once, then again when the
-- limit has reset and it can be relaunched. A click opens it.
local notifyLimits
do
local LIMIT_KEY = "claudeTabs.limitNotified"
local limitNotified = hs.settings.get(LIMIT_KEY) or {}

function notifyLimits()
  if cfg.limitNotifications == false then return end
  local changed, keep = false, {}
  for _, p in ipairs(profiles) do
    for _, e in ipairs(p.view or {}) do
      if e.limit and e.id then
        local ready = e.limit.at and e.limit.at <= hs.timer.secondsSinceEpoch()
        local key = e.id .. "@" .. tostring(e.edge) .. (ready and ":ready" or "")
        keep[key] = true
        if not limitNotified[key] then
          limitNotified[key], changed = true, true
          local pid, sid = p.id, e.id
          hs.notify.new(function() M.openSession(pid, sid) end, {
            title = e.title, subTitle = p.label .. " · " .. (ready and S.limitResetTitle or S.secLimit),
            informativeText = e.why, withdrawAfter = 0,
          }):send()
        end
      end
    end
  end
  for k in pairs(limitNotified) do
    local base = k:gsub(":ready$", "")
    if not keep[k] and not keep[base] and not keep[base .. ":ready"] then limitNotified[k], changed = nil, true end
  end
  if changed then hs.settings.set(LIMIT_KEY, limitNotified) end
end
end

local function notifyChange()
  local sig = {}
  for _, p in ipairs(profiles) do
    for _, e in ipairs(p.view or {}) do
      sig[#sig + 1] = table.concat({ e.id or e.title, e.state, e.agents or 0, e.why or "" }, "|")
    end
  end
  table.sort(sig)
  local s = table.concat(sig, "\n")
  if s == lastSig then return end
  lastSig = s
  notifyLimits()
  if M.panel then M.panel.refresh() end
  for _, fn in ipairs(M.listeners) do pcall(fn) end
end

draw = function()
  drawBar()
  drawMenubar()
  writeAccounts()
  notifyChange()
end

---------------------------------------------------------------------------
-- Switching tabs
---------------------------------------------------------------------------

-- An account's window was just brought forward: the session it shows has been
-- seen. Slightly later, to let Claude write its lastFocusedAt.
local seenTimers = {}
local function markSeenSoon(p)
  if seenTimers[p.id] then seenTimers[p.id]:stop() end
  seenTimers[p.id] = hs.timer.doAfter(0.5, function()
    seenTimers[p.id] = nil
    local a = markDisplayedSeen(p)
    local b = rescan(p)
    if a or b then saveSessions() end
    buildView(p)
    draw()
  end)
end

local reopenTimer
function M.switchTo(id)
  local p = byId[id]
  if not p then return end
  refresh()
  local w = profileWindow(p)
  activeId = id
  if not w then
    if not p.pid then launch(p); draw(); return end
    -- Running, window not found: bring it back, then place it once it shows.
    reopen(p)
    local tries = 0
    if reopenTimer then reopenTimer:stop() end
    reopenTimer = hs.timer.doEvery(0.5, function()
      tries = tries + 1
      local w2 = p.pid and profileWindow(p)
      if w2 or tries >= 6 then
        reopenTimer:stop(); reopenTimer = nil
        if w2 and activeId == id then
          if w2:isMinimized() then w2:unminimize() end
          placeWindow(w2); w2:focus(); markSeenSoon(p)
        end
        draw()
      end
    end)
    draw()
    return
  end
  if w:isMinimized() then w:unminimize() end
  placeWindow(w)
  w:focus()
  markSeenSoon(p)
  draw()
end

-- Next (dir = 1) or previous (dir = -1) tab, wrapping around, skipping
-- profiles that are not running.
function M.cycle(dir)
  refresh()
  local n = #profiles
  local start = (activeId and byId[activeId] and byId[activeId].index) or 1
  for step = 1, n - 1 do
    local p = profiles[((start - 1 + dir * step) % n) + 1]
    if p.pid then M.switchTo(p.id); return end
  end
end

---------------------------------------------------------------------------
-- Adding, renaming and removing tabs ("+" button, right-click on a tab)
---------------------------------------------------------------------------

M.hotkeys = {}
local function bindTabHotkey(p)
  if p.index <= 9 then
    M.hotkeys[#M.hotkeys + 1] = hs.hotkey.bind(MODS, tostring(p.index), function() M.switchTo(p.id) end)
  end
end

local function trim(s) return ((s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

local function uniqueId(label)
  local id = label:lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  if id == "" then id = "account" end
  local base, n = id, 2
  while byId[id] do id = base .. "-" .. n; n = n + 1 end
  return id
end

local function ask(title, prompt, default, okButton)
  hs.focus()
  local button, text = hs.dialog.textPrompt(title, prompt, default or "", okButton, S.cancel)
  if button ~= okButton then return nil end
  local t = trim(text)
  return t ~= "" and t or nil
end

-- New account: a new tab with its own data folder. Launches it; you sign in
-- in its window, and the sign-in comes back to it (see watchClaudeLog).
function M.addProfile(label)
  label = label or ask(S.addTitle, S.addPrompt, "", S.addButton)
  if not label then return end
  local used = {}
  for _, p in ipairs(profiles) do used[p.color] = true end
  local color = PALETTE[#profiles % #PALETTE + 1]
  for _, c in ipairs(PALETTE) do if not used[c] then color = c; break end end
  local id = uniqueId(label)
  local p = newProfile({ id = id, label = label, color = color, dataDir = "~/.claude-profiles/" .. id }, #profiles + 1)
  profiles[#profiles + 1] = p
  byId[id] = p
  saveProfileList()
  M.makeLaunchers()
  bindTabHotkey(p)
  hs.alert.show(S.addedHint:format(label), 6)
  M.switchTo(id)
  return id
end

function M.renameProfile(id, label)
  local p = byId[id]
  if not p then return end
  label = label or ask(S.renameTitle, S.renamePrompt, p.label, S.renameButton)
  if not label or label == p.label then return end
  hs.execute("rm -rf " .. shq(LAUNCHER_DIR .. "/Claude " .. p.label .. ".app"))
  p.label = label
  saveProfileList()
  M.makeLaunchers()
  draw()
end

-- Notes for agents (`claude-tabs accounts`): what this account has that the
-- others don't, such as its connectors. notes = "" clears them.
function M.editNotes(id, notes)
  local p = byId[id]
  if not p then return end
  if notes == nil then
    hs.focus()
    local button, text = hs.dialog.textPrompt(S.notesTitle:format(p.label), S.notesPrompt,
      p.notes or "", S.notesButton, S.cancel)
    if button ~= S.notesButton then return end
    notes = text
  end
  notes = trim(notes or "")
  p.notes = notes ~= "" and notes or nil
  saveProfileList()
  draw()
end

-- Removes the tab (and quits its Claude). Its data folder is kept.
function M.removeProfile(id, confirmed)
  local p = byId[id]
  if not p or #profiles <= 1 then return end
  if not confirmed then
    hs.focus()
    local where = p.rawDataDir or "~/Library/Application Support/Claude"
    local answer = hs.dialog.blockAlert(S.removeTitle:format(p.label), S.removeText:format(where),
      S.removeButton, S.cancel, "warning")
    if answer ~= S.removeButton then return end
  end
  if p.pid and p.dataDir then  -- never quit the main Claude
    local app = hs.application.applicationForPID(p.pid)
    if app then app:kill() end
  end
  hs.execute("rm -rf " .. shq(LAUNCHER_DIR .. "/Claude " .. p.label .. ".app"))
  table.remove(profiles, p.index)
  byId[id] = nil
  saveProfileList()
  hs.reload()  -- simplest way to renumber tabs and shortcuts
end

tabMenu = function(p)
  popup(function(reopen) return tabMenuItems(p, reopen) end)
end

tabMenuItems = function(p, reopen)
  buildView(p)
  local items = sessionItems(p, reopen)
  items[#items + 1] = { title = "-" }
  for _, it in ipairs({
    { title = S.menuSignInTab, fn = function() M.startSignIn(p.id) end },
    { title = S.menuRename, fn = function() M.renameProfile(p.id) end },
    { title = S.menuNotes, fn = function() M.editNotes(p.id) end },
    { title = S.menuRemove, disabled = #profiles <= 1, fn = function() M.removeProfile(p.id) end },
    { title = "-" },
  }) do items[#items + 1] = it end
  if SHOW_USAGE then
    local u = usageDetail(p)
    if u then items[#items + 1] = { title = u, disabled = true } end
    items[#items + 1] = { title = S.menuUsageRefresh, disabled = not p.pid,
      fn = function() M.refreshUsage(p.id) end }
    items[#items + 1] = { title = "-" }
  end
  for _, it in ipairs({
    { title = S.menuAdd, fn = function() M.addProfile() end },
  }) do items[#items + 1] = it end
  return items
end

-- Modifier + scroll (mouse or trackpad) while Claude is in front: one notch =
-- one tab. A trackpad sends bursts of small steps: add them up to a threshold,
-- ignore momentum, and wait a little between two switches so one gesture
-- doesn't run through every tab.
local function scrollSwitcher()
  local T = hs.eventtap.event.types
  local P = hs.eventtap.event.properties
  local mod = cfg.scrollModifier or "cmd"
  local others = { cmd = true, alt = true, ctrl = true, shift = true }
  others[mod] = nil
  local acc, lastEvent, cooldownUntil = 0, 0, 0
  return hs.eventtap.new({ T.scrollWheel }, function(e)
    local flags = e:getFlags()
    if not flags[mod] then return false end
    for m in pairs(others) do if flags[m] then return false end end
    local front = hs.application.frontmostApplication()
    if not front or front:bundleID() ~= BUNDLE then return false end

    local now = hs.timer.secondsSinceEpoch()
    if e:getProperty(P.scrollWheelEventMomentumPhase) ~= 0 then return true end
    if now < cooldownUntil then return true end
    local continuous = e:getProperty(P.scrollWheelEventIsContinuous) ~= 0
    local delta = continuous and e:getProperty(P.scrollWheelEventPointDeltaAxis1)
      or e:getProperty(P.scrollWheelEventDeltaAxis1)
    if delta == 0 then return true end
    if now - lastEvent > 0.3 or (acc ~= 0 and (acc > 0) ~= (delta > 0)) then acc = 0 end
    lastEvent = now
    acc = acc + delta
    local threshold = continuous and 30 or 1
    if math.abs(acc) >= threshold then
      local dir = acc > 0 and -1 or 1          -- scroll up = previous tab
      if cfg.scrollInvert then dir = -dir end
      acc = 0
      cooldownUntil = now + 0.35
      hs.timer.doAfter(0, function() M.cycle(dir) end)
    end
    return true   -- ours: Claude does not get this event
  end)
end

---------------------------------------------------------------------------
-- Signing in to another account
--
-- claude:// links (like the "Open Claude" button after a Google sign-in in
-- the browser) always go to the first Claude instance that was started. In
-- sign-in mode, a tiny "Claude Tabs Link Router" app becomes the claude://
-- handler for a while. Claude notices it is no longer the handler and signs in
-- through macOS' own authentication sheet (ASWebAuthenticationSession), which
-- answers the right instance directly. If a claude:// link still arrives, the
-- router hands it over and send-url.js delivers it to the right instance.
-- Either way, Claude becomes the claude:// handler again afterwards.
---------------------------------------------------------------------------

local ROUTER_ID = "local.claudetabs.router"
local PENDING_LINK = DIR .. "/.pending-link"
local CLAUDE_LOG = HOME .. "/Library/Logs/Claude/main.log"
local signInTimer, logWatcher, logOffset

-- Send a claude:// link to one given instance instead of letting macOS pick.
function M.sendLink(url, id, quiet)
  refresh()
  local p = byId[id or activeId]
  if not p or not p.pid then hs.alert.show(S.notRunning); return false end
  local out, ok = hs.execute("/usr/bin/osascript -l JavaScript " .. shq(DIR .. "/send-url.js")
    .. " " .. math.tointeger(p.pid) .. " " .. shq(url) .. " 2>&1")
  if ok then
    log.i("claude:// link sent to " .. p.id .. " (pid " .. math.tointeger(p.pid) .. ")")
    if not quiet then hs.alert.show(S.linkSent:format(p.label)) end
    M.switchTo(p.id)
  else
    hs.alert.show(S.sendFailed:format(out or ""))
    log.e("send-url: " .. tostring(out))
  end
  return ok
end

local function urlHandler(action, bundle)
  local cmd = "/usr/bin/osascript -l JavaScript " .. shq(DIR .. "/url-handler.js") .. " " .. action
  if bundle then cmd = cmd .. " " .. shq(bundle) end
  local out, ok = hs.execute(cmd .. " 2>&1")
  out = (out or ""):gsub("%s+$", "")
  if not ok then log.e("url-handler: " .. out) end
  return ok and out or nil
end

function M.stopSignIn()
  if signInTimer then signInTimer:stop(); signInTimer = nil end
  if signInTarget then log.i("sign-in mode off for " .. signInTarget) end
  signInTarget = nil
  if urlHandler("get") ~= BUNDLE then urlHandler("set", BUNDLE) end
  draw()
end

-- quiet = started automatically from the log (the account is already in front).
function M.startSignIn(id, quiet)
  local p = byId[id or activeId]
  if not p then return end
  if urlHandler("set", ROUTER_ID) ~= ROUTER_ID then
    hs.alert.show(S.signInFailed)
    return
  end
  signInTarget = p.id
  log.i("sign-in mode on for " .. p.id .. (quiet and " (detected in Claude's log)" or ""))
  if signInTimer then signInTimer:stop() end
  signInTimer = hs.timer.doAfter(300, function()
    M.stopSignIn()
    hs.alert.show(S.signInTimeout)
  end)
  if quiet then
    hs.alert.show(S.signInAuto:format(p.label), 4)
  else
    hs.alert.show(S.signInOn:format(p.label), 4)
    M.switchTo(p.id)
  end
  draw()
end

-- Claude's log (shared by all instances). Two lines matter:
--  "[Auth] Using system browser for: /login/…": an account just opened a sign-in
--    in the browser, from the window in front. Route the coming "Open Claude"
--    link to it: start sign-in mode for that account, quietly.
--  "ASWebAuth completed" / "verified sign-in": the sign-in is done.
-- Polled every second: Claude keeps its log open, so macOS file events don't
-- report its writes.
local function watchClaudeLog()
  local attrs = hs.fs.attributes(CLAUDE_LOG)
  logOffset = attrs and attrs.size or 0
  logWatcher = hs.timer.doEvery(1, function()
    local a = hs.fs.attributes(CLAUDE_LOG)
    if not a or a.size == logOffset then return end
    if a.size < logOffset then logOffset = 0 end  -- log rotated
    local f = io.open(CLAUDE_LOG, "r")
    if not f then return end
    f:seek("set", logOffset)
    local chunk = f:read("a") or ""
    logOffset = f:seek()
    f:close()
    if signInTarget and (chunk:find("ASWebAuth completed", 1, true) or chunk:find("verified sign-in", 1, true)) then
      local target = signInTarget
      M.stopSignIn()
      hs.alert.show(S.signInDone)
      if target then hs.timer.doAfter(1.5, function() M.switchTo(target) end) end
    elseif cfg.autoSignIn ~= false and not signInTarget
      and chunk:find("[Auth] Using system browser for:", 1, true) then
      -- The browser has usually come forward by now: then the account that
      -- started the sign-in is the last Claude tab that was in front.
      local front = hs.application.frontmostApplication()
      local p = front and front:bundleID() == BUNDLE and pidProfile(front:pid())
      p = p or (activeId and byId[activeId])
      if p then M.startSignIn(p.id, true) end
    end
  end)
  return logWatcher
end

-- hammerspoon://claude-tabs-link, sent by the router with the link in PENDING_LINK.
local function onRouterLink()
  local url = readFile(PENDING_LINK)
  os.remove(PENDING_LINK)
  local target = signInTarget or activeId
  M.stopSignIn()
  url = (url or ""):gsub("%s+$", "")
  if url:match("^claude://") then
    M.sendLink(url, target)
  else
    log.w("router: empty or invalid link")
  end
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

-- Sent by hook.sh: hammerspoon://claude-tabs?event=…&pid=…&session=…
-- (URL event names must be lowercase: macOS lowercases the host part.)
local function onHookEvent(_, params)
  local pid = tonumber(params.pid)
  local p = pid and pidProfile(pid)
  if not p then refresh(); p = pid and pidProfile(pid) end
  if not p then return end
  if p.pid ~= pid then refresh() end   -- a copy started or quit
  local cli = params.session
  if not cli or cli == "" then return end
  local ev = params.event
  if ev == "prompt" then
    setSession(p, cli, "working")
  elseif ev == "stop" then
    local s = setSession(p, cli, "done")
    -- Finished right in front of you (this account's window in front, on this session): already read.
    if isFrontmost(p) and s.file and s.file == displayedSessionFile(p) then p.sessions[cli] = nil end
  elseif ev == "attention" then
    setSession(p, cli, "attention")
  elseif ev == "answered" then
    local s = p.sessions[cli]
    if s and s.state == "attention" then setSession(p, cli, "working") end
  end
  saveSessions()
  buildView(p)
  draw()
end

-- Window mode without autoFill: if there is no room for the bar above the
-- window (window at the top of the screen, maximised…), move it down a bit.
local roomTimer, autoFillTimer
local function makeRoomForBar(w)
  if roomTimer then roomTimer:stop() end
  roomTimer = hs.timer.doAfter(0.5, function()
    roomTimer = nil
    if not w:isVisible() or w:isFullScreen() then return end
    local f, s = w:frame(), w:screen():frame()
    if f.y - BAR_H < s.y - 1 then
      local top = s.y + BAR_H
      local h = math.max(300, f.h - (top - f.y))
      w:setFrame(hs.geometry.rect(f.x, top, f.w, h), 0)
    end
  end)
end

local function onWindowEvent(w, _, event)
  if not w then return end
  local app = w:application()
  if not app or app:bundleID() ~= BUNDLE then return end
  local p = pidProfile(app:pid())
  if not p then return end
  if p.pid ~= app:pid() then refresh() end
  if not isTabWindow(w) then return end
  local wf = hs.window.filter
  if event == wf.windowMoved then
    -- The front window was moved or resized: the group follows.
    if AUTO_FILL and p.id == activeId and not w:isFullScreen() then
      -- Once the gesture is over: fill the screen the window is on.
      if autoFillTimer then autoFillTimer:stop() end
      autoFillTimer = hs.timer.doAfter(0.6, function()
        autoFillTimer = nil
        if not w:isVisible() or w:isFullScreen() then return end
        local s = w:screen()
        if not s then return end
        local z = s:frame()
        if not sameRect(w:frame(), hs.geometry.rect(z.x, z.y + BAR_H, z.w, z.h - BAR_H)) then
          setGroupFrame(z); applyGroup()
        end
      end)
    elseif WINDOW_MODE and p.id == activeId and not w:isFullScreen() then
      local f = w:frame()
      setGroupFrame(hs.geometry.rect(f.x, f.y - BAR_H, f.w, f.h + BAR_H))
      makeRoomForBar(w)
    end
    drawBar()
    return
  end
  if event == wf.windowMinimized or event == wf.windowUnminimized then
    drawBar()
    return
  end
  if event == wf.windowFocused then
    activeId = p.id
    markSeenSoon(p)
  end
  if cfg.snapOnFocus ~= false then placeWindow(w) end
  draw()
end

---------------------------------------------------------------------------
-- Start
---------------------------------------------------------------------------

function M.start()
  hs.window.animationDuration = 0
  -- A Claude instance that is starting or busy can be slow to answer the
  -- accessibility API: don't let it freeze the bar for long.
  hs.window.timeout(2)
  M.makeLaunchers()
  loadSessions()
  for id, edge in pairs(hs.settings.get(DISMISS_KEY) or {}) do dismissed[id] = tonumber(edge) end
  refresh()

  -- The sessions panel (config.panel = false: the menus instead).
  if cfg.panel ~= false then
    M.panel = dofile(DIR .. "/panel.lua")({
      entries = function(accountId)
        buildViews()
        local out = {}
        for _, p in ipairs(profiles) do
          if not accountId or p.id == accountId then
            for _, e in ipairs(p.view or {}) do if e.id then out[#out + 1] = e end end
            for _, e in ipairs(p.seen or {}) do out[#out + 1] = e end
          end
        end
        return out
      end,
      open = function(e) M.openSession(e.p.id, e.id) end,
      dismiss = function(e)
        if e.state == "seen" then M.hideSeen(e.p.id, e.id, e.edge) else M.dismissEntry(e.p.id, e.id) end
      end,
      nextWaiting = function() M.nextWaiting() end,
      more = function(at) M.moreMenu(at) end,
      S = S, ago = agoText,
    })
    -- Left alone (no key, click or mouse move for panelWhenIdle seconds): the
    -- panel opens by itself, larger, at the top right of the bar's screen, so
    -- the sessions can be followed from a distance. Any key or a click closes
    -- it. It opens once per absence. A 10 s check of the idle time (one
    -- system call), nothing else.
    local after = tonumber(cfg.panelWhenIdle)
    if after and after > 0 then
      local shown = false
      M.idleTimer = hs.timer.doEvery(10, function()
        local idle = hs.host.idleTime()
        if idle < 10 then shown = false; return end
        if shown or idle < after or M.panel.isOpen() then return end
        shown = true
        M.showIdlePanel()
      end)
    end
  end

  local front = hs.application.frontmostApplication()
  if front and front:bundleID() == BUNDLE then
    local p = pidProfile(front:pid()); if p then activeId = p.id end
  end
  if not activeId then
    for _, p in ipairs(profiles) do if p.pid then activeId = p.id; break end end
  end

  M.appWatcher = hs.application.watcher.new(function(name, ev)
    -- Window mode or shared screen: show or hide the bar with the front app.
    if (ev == hs.application.watcher.activated or ev == hs.application.watcher.deactivated)
      and (WINDOW_MODE or not configuredScreen()) then
      drawBar()
    end
    if name ~= "Claude" then return end
    if ev == hs.application.watcher.launched or ev == hs.application.watcher.terminated then
      if ev == hs.application.watcher.terminated then pidCache = {} end
      hs.timer.doAfter(0.5, function() refresh(); draw() end)
    end
  end):start()

  M.windowFilter = hs.window.filter.new({ "Claude" })
  local wf = hs.window.filter
  M.windowFilter:subscribe({ wf.windowFocused, wf.windowCreated, wf.windowMoved,
    wf.windowMinimized, wf.windowUnminimized }, onWindowEvent)

  -- A screen's usable area also changes without any screen change: the Dock
  -- moves to another screen, the menu bar hides… Every 2 s, check that the
  -- group and the front window still match it.
  if AUTO_FILL then
    M.layoutGuard = hs.timer.doEvery(2, function()
      if dragTap or hs.eventtap.checkMouseButtons()["left"] then return end  -- gesture in progress
      local z = groupScreen():frame()
      if not sameRect(currentGroupFrame(), z) then
        setGroupFrame(z); applyGroup(); return
      end
      local p = activeId and byId[activeId]
      local w = p and profileWindow(p)
      if w and w:isVisible() and not w:isFullScreen() and not sameRect(w:frame(), zone().win) then
        placeWindow(w)
      end
    end)
  end

  M.screenWatcher = hs.screen.watcher.new(function()
    if AUTO_FILL then
      -- Screen plugged, unplugged, woken up: fill the one the group is on.
      hs.timer.doAfter(1, function()
        setGroupFrame(groupScreen():frame())
        applyGroup()
      end)
      return
    end
    draw()
    local p = activeId and byId[activeId]
    local w = p and profileWindow(p)
    if w then placeWindow(w) end
  end):start()

  -- Session files: when Claude rewrites one (you open a session, a turn
  -- ends…), re-read the tracked ones.
  M.sessionWatchers = {}
  local scanTimers = {}
  local function watchSessions(p)
    if M.sessionWatchers[p.id] or not hs.fs.attributes(sessionsDir(p)) then return end
    M.sessionWatchers[p.id] = hs.pathwatcher.new(sessionsDir(p), function()
      if scanTimers[p.id] then return end  -- at most one read per 3 s
      scanTimers[p.id] = hs.timer.doAfter(3, function()
        scanTimers[p.id] = nil
        rescan(p)
        buildView(p)
        draw()
      end)
    end):start()
  end

  -- Every minute: safety re-read, and forget "working" / "waiting" sessions
  -- that went silent (session killed, etc.).
  M.staleTimer = hs.timer.doEvery(60, function()
    local limit = nowMs() - (cfg.workingTimeout or 1800) * 1000
    local changed = false
    for _, p in ipairs(profiles) do
      watchSessions(p)
      for id, s in pairs(p.sessions) do
        -- (still alive while its conversation is being written)
        if s.state ~= "done" and math.max(s.at, s.alive or 0) < limit then
          p.sessions[id] = nil; changed = true
        end
      end
      if rescan(p) then changed = true end
    end
    if changed then saveSessions(); buildViews(); draw() end
  end)
  for _, p in ipairs(profiles) do watchSessions(p); rescan(p) end
  buildViews()

  -- Every 30 s: what the sessions are doing (background agents, etc.).
  M.viewTimer = hs.timer.doEvery(30, function() buildViews(); draw() end)

  -- Usage: every minute, re-read the files Claude wrote (a stat each, unless
  -- they changed). When an account's numbers are stale, and you have been
  -- away from the keyboard for a while with the screen on, open its usage
  -- menu (one account per minute, one try per account every 30 min).
  if SHOW_USAGE then
    for id, w in pairs(hs.settings.get(RESET_KEY) or {}) do
      if type(w) == "table" and tonumber(w.lo) and tonumber(w.hi) then
        resetWin[id] = { lo = tonumber(w.lo), hi = tonumber(w.hi) }
      end
    end
    hs.settings.clear("claudeTabs.usageReset")  -- older format
    local screens = { asleep = false, saver = false, locked = false, away = false }
    local W = hs.caffeinate.watcher
    local events = {
      [W.screensDidSleep] = { "asleep", true }, [W.screensDidWake] = { "asleep", false },
      [W.screensaverDidStart] = { "saver", true }, [W.screensaverDidStop] = { "saver", false },
      [W.screensDidLock] = { "locked", true }, [W.screensDidUnlock] = { "locked", false },
      [W.sessionDidResignActive] = { "away", true }, [W.sessionDidBecomeActive] = { "away", false },
      [W.systemWillSleep] = { "asleep", true }, [W.systemDidWake] = { "asleep", false },
    }
    M.screensWatcher = W.new(function(ev)
      local e = events[ev]
      if e then screens[e[1]] = e[2] end
    end):start()
    local function canPoke()
      if not USAGE_REFRESH or hs.host.idleTime() < USAGE_IDLE then return false end
      for _, v in pairs(screens) do if v then return false end end
      local props = hs.caffeinate.sessionProperties() or {}
      if props.CGSSessionScreenIsLocked then return false end
      for _, down in pairs(hs.eventtap.checkMouseButtons()) do if down then return false end end
      return true
    end
    for _, p in ipairs(profiles) do readUsage(p) end
    M.usageTimer = hs.timer.doEvery(60, function()
      local changed = false
      for _, p in ipairs(profiles) do if readUsage(p) then changed = true end end
      if changed then draw() end
      if not canPoke() then return end
      local now = nowS()
      for _, p in ipairs(profiles) do
        if p.pid and usageStale(p) and now - (pokeAt[p.id] or 0) > USAGE_RETRY then
          pokeUsage(p, function() draw() end); return
        end
      end
    end)
  end

  -- Right-click on a tab: its menu. The canvas only reports left clicks, so
  -- catch right clicks that land on the bar here.
  M.rightClickTap = hs.eventtap.new({ hs.eventtap.event.types.rightMouseDown }, function(e)
    if not canvas or not canvas:isShowing() then return false end
    local pt, bar = e:location(), canvas:frame()
    if pt.x < bar.x or pt.x > bar.x + bar.w or pt.y < bar.y or pt.y > bar.y + bar.h then return false end
    local p = profiles[math.floor((pt.x - bar.x) / tabWidth()) + 1]
    if p then hs.timer.doAfter(0, function() tabMenu(p) end) end
    return true
  end):start()

  if cfg.scrollSwitch ~= false then
    M.scrollTap = scrollSwitcher():start()
    -- macOS disables an event tap that was too slow; restart it if needed.
    M.scrollGuard = hs.timer.doEvery(5, function()
      if not M.scrollTap:isEnabled() then M.scrollTap:start() end
    end)
  end

  for _, p in ipairs(profiles) do bindTabHotkey(p) end
  M.hotkeys[#M.hotkeys + 1] = hs.hotkey.bind(MODS, "F", function() M.fillScreen() end)
  M.hotkeys[#M.hotkeys + 1] = hs.hotkey.bind(MODS, "E", function() M.nextScreen() end)
  M.hotkeys[#M.hotkeys + 1] = hs.hotkey.bind(MODS, "N", function() M.nextWaiting() end)
  if cfg.ring ~= false then
    M.ring = dofile(DIR .. "/ring.lua")({
      entries = function() return M.recentSessions(cfg.ringCount or 6) end,
      open = function(e) M.openSession(e.p.id, e.id) end,
      center = function() M.queueMenu() end,
      colors = COLORS, glyphs = GLYPHS, ago = agoText, empty = S.ringEmpty,
    })
    local hk = cfg.ringHotkey or { mods = { "ctrl", "alt", "shift", "cmd" }, key = "R" }
    M.hotkeys[#M.hotkeys + 1] = hs.hotkey.bind(hk.mods, hk.key, function() M.ring.toggle() end)
  end
  M.hotkeys[#M.hotkeys + 1] = hs.hotkey.bind(MODS, "L", function()
    if signInTarget then M.stopSignIn(); hs.alert.show(S.signInStopped)
    else M.startSignIn() end
  end)

  hs.urlevent.bind("claude-tabs", onHookEvent)
  hs.urlevent.bind("claude-tabs-link", onRouterLink)
  hs.urlevent.bind("claude-tabs-handoff", onHandoff)
  hs.fs.mkdir(HANDOFF_DIR)
  M.logWatcher = watchClaudeLog()
  -- If Hammerspoon restarted during sign-in mode, give claude:// links back to Claude.
  if urlHandler("get") == ROUTER_ID then urlHandler("set", BUNDLE) end

  M.configWatcher = hs.pathwatcher.new(DIR, function(files)
    for _, f in ipairs(files) do
      if f:match("%.lua$") then hs.reload(); return end
    end
  end):start()

  draw()
  log.i(S.ready:format(targetScreen():name()))
end

---------------------------------------------------------------------------
-- Debugging and tests (from the Hammerspoon console or `hs -c`)
---------------------------------------------------------------------------

function M.geometry()
  return string.format("group=%s bar=%s showing=%s", tostring(currentGroupFrame()),
    tostring(canvas and canvas:frame()), tostring(canvas and canvas:isShowing()))
end

-- Save a picture of the bar (shown or not) to a PNG file, for checks.
function M.snapshot(path)
  drawBar()
  return canvas and canvas:imageFromCanvas():saveToFile(path) or false
end

function M.resetGroup()
  groupFrame = nil
  hs.settings.clear(GROUP_KEY)
  applyGroup()
end

-- cliId, or a prefix ending with "*".
function M.forgetSession(cliId)
  local prefix = cliId:match("^(.*)%*$")
  for _, p in ipairs(profiles) do
    for id in pairs(p.sessions) do
      if id == cliId or (prefix and id:sub(1, #prefix) == prefix) then p.sessions[id] = nil end
    end
  end
  saveSessions(); buildViews(); draw()
end

function M.state()
  local out = { "signIn=" .. tostring(signInTarget) }
  for _, p in ipairs(profiles) do
    local w, d, a = counts(p)
    out[#out + 1] = string.format("%s pid=%s working=%d done=%d attention=%d active=%s",
      p.id, tostring(p.pid), w, d, a, tostring(p.id == activeId))
    for id, s in pairs(p.sessions) do
      out[#out + 1] = string.format("   %s %s %s", id:sub(1, 8), s.state,
        s.file and s.file:match("local_[%w%-]+") or "(no file)")
    end
  end
  return table.concat(out, "\n")
end

function M.colorOf(id) local p = byId[id]; return p and p.color end

-- The sessions the tabs show, as plain data (for other scripts).
function M.sessionList()
  local out = {}
  for _, p in ipairs(profiles) do
    for _, e in ipairs(p.view or {}) do
      out[#out + 1] = { account = p.id, label = p.label, color = p.color, id = e.id,
        title = e.title, state = e.state, at = e.at, why = e.why, detail = e.detail,
        agents = e.agents or 0, edge = e.edge }
    end
  end
  return out
end

-- What the tabs show, per session: "team attention 3h  Marketing… — choisir…".
function M.sessions()
  buildViews()
  local out = {}
  for _, p in ipairs(profiles) do
    for _, e in ipairs(p.view or {}) do
      out[#out + 1] = string.format("%s %s %dmin agents=%d  %s — %s", p.id, e.state,
        math.floor((nowMs() - e.at) / 60000), e.agents or 0, e.title, e.why or e.detail or "")
    end
  end
  return table.concat(out, "\n")
end

-- Open an account's usage menu now (tab menu > Refresh usage), then re-read.
function M.refreshUsage(id)
  local p = byId[id or activeId]
  if not p or not p.pid then return false end
  pokeUsage(p, function()
    draw()  -- the reset time may have changed
    -- Claude writes the file once its request comes back.
    for _, delay in ipairs({ 1, 3, 8 }) do
      hs.timer.doAfter(delay, function() if readUsage(p) then draw() end end)
    end
  end)
  return true
end

-- Give an account's exact weekly reset (epoch seconds), when you know it from
-- elsewhere (Claude's usage settings page, a session's usage tool). It holds
-- for the following weeks too.
function M.setReset(id, t)
  local p = byId[id]
  if not p or not tonumber(t) then return false end
  resetWin[p.id] = nil
  addResetClue(p, t - 60, t + 60)
  draw()
  return true
end

function M.usage()
  local out = {}
  for _, p in ipairs(profiles) do
    local mid, width = resetInfo(p)
    out[#out + 1] = string.format("%s week=%s five=%s age=%s reset=%s width=%s elapsed=%s pace=%s stale=%s",
      p.id, tostring(p.usage and p.usage.week), tostring(p.usage and p.usage.five),
      p.usage and math.floor(nowS() - p.usage.at) .. "s" or "-",
      mid and os.date("%a %d %H:%M", math.floor(mid)) or "-", width and math.floor(width / 60) .. "min" or "-",
      tostring(weekElapsed(p) and math.floor(weekElapsed(p) * 100) .. "%"),
      p.usage and p.usage.week and pace(p) or "-", tostring(usageStale(p)))
  end
  return table.concat(out, "\n")
end

-- true when the bar and the front tab's window are where they should be.
function M.layoutOk()
  local p = activeId and byId[activeId]
  local w = p and profileWindow(p)
  if AUTO_FILL and not sameRect(currentGroupFrame(), groupScreen():frame()) then return false end
  if w and not w:isFullScreen() and not sameRect(w:frame(), zone().win) then return false end
  return canvas ~= nil and sameRect(canvas:frame(), zone().bar)
end

-- Pure helpers, exposed for tests.
M._test = { profileForCommand = profileForCommand, counts = counts, sameRect = sameRect }

return M
