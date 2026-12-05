-- Sessions panel: one row per session, all accounts (or one), in three groups:
-- waiting for you, working (with its background agents), done and not opened.
-- Opened by the session button of the tab bar, a tab's badges, or the menu bar.
-- Click a row to open that session in its account; ⌥-click to drop it from the
-- lists. It stays open until the same button, its × or a session opened from
-- it closes it. Nothing runs while it is closed.
-- open(at, account, { big = true }): larger, to read from a distance (when the
-- Mac has been left alone); then any key closes it too, and the ages refresh.
--
-- Built by init.lua: dofile(".../panel.lua")(deps), where deps gives
--   entries(accountId?) -> { { id, title, state, at (ms), why, detail, agents, edge, p = profile }, … }
--   open(e), dismiss(e), nextWaiting(), more(at): the menu bar's menu (accounts, settings)
--   S (strings), ago(ms) -> "3 min"

return function(deps)
  local M = {}
  local S = deps.S
  local W, MARGIN = 420, 8
  local OLD_DONE_MS = 24 * 3600 * 1000     -- done more than a day ago: counted, not listed

  local view, tap, anchor, account, lastHTML, big, ticker
  local function width() return big and 560 or W end

  local function esc(s)
    return (tostring(s or ""):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
  end

  local GROUPS = {
    { state = "limit", title = S.secLimit, color = "#FF453A" },
    { state = "attention", title = S.secWaiting, color = "#E8A33C" },
    { state = "working", title = S.secWorking, color = "#5E9BFF" },
    { state = "done", title = S.secDone, color = "#34C759" },
    { state = "seen", title = S.secSeen, color = "#A98BFF" },
  }

  local CSS = [[
:root{color-scheme:light dark;--bg:#fafafa;--fg:#1d1d1f;--sub:#6e6e73;--mute:#8e8e93;--line:rgba(0,0,0,.08);--hover:rgba(0,0,0,.05)}
@media (prefers-color-scheme:dark){:root{--bg:#1e1e20;--fg:#f2f2f2;--sub:#a1a1a6;--mute:#7c7c80;--line:rgba(255,255,255,.08);--hover:rgba(255,255,255,.07)}}
html,body{margin:0;background:transparent;font:13px -apple-system,system-ui;color:var(--fg);-webkit-user-select:none;cursor:default}
.box{background:var(--bg);border:1px solid var(--line);border-radius:12px;overflow:hidden}
.list{overflow-y:auto}
.head{display:flex;justify-content:space-between;padding:9px 14px;border-bottom:1px solid var(--line)}
.head b{font-weight:600}.head span{color:var(--sub)}
#close{color:var(--mute);text-decoration:none;margin-left:12px;font-size:15px;line-height:1}#close:hover{color:var(--fg)}
.g{padding:10px 14px 3px;font-size:12px;font-weight:700;text-transform:uppercase;letter-spacing:.05em}
.r{padding:6px 14px;border-bottom:1px solid var(--line)}
.r:hover{background:var(--hover)}
.t{display:flex;justify-content:space-between;gap:10px}
.t b{font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.m{color:var(--mute);white-space:nowrap;font-size:12px}
.d{color:var(--sub);font-size:12px;margin-top:1px;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}
.seen b{font-weight:400}.seen .d{color:var(--mute)}
.hide{display:inline-block;margin-left:8px;padding:0 6px;border-radius:5px;color:var(--mute);border:1px solid var(--line)}
.hide:hover{color:var(--fg);background:var(--hover)}
.a{color:#5E9BFF}.old{padding:8px 14px;color:var(--mute);font-size:11px}
.foot{padding:8px 14px 9px;color:var(--mute);font-size:11px;display:flex;justify-content:space-between;border-top:1px solid var(--line)}
.foot span{white-space:nowrap}.foot a{color:var(--sub);text-decoration:none;margin-left:12px}.foot a:hover{color:var(--fg)}
.empty{padding:14px;color:var(--sub)}
.big{font-size:16px}.big .head{padding:12px 18px}.big .g{font-size:14px;padding:12px 18px 4px}
.big .r{padding:8px 18px}.big .m{font-size:14px}.big .d{font-size:14px}
.big .old,.big .foot{font-size:13px;padding:10px 18px}
]]

  local SCRIPT = [[
const post = m => { try { webkit.messageHandlers.claudeTabsPanel.postMessage(m); } catch (e) {} };
document.querySelectorAll('.r').forEach(el => el.addEventListener('click', ev =>
  post({action: ev.altKey || ev.target.classList.contains('hide') ? 'dismiss' : 'open', i: +el.dataset.i})));
['next', 'more', 'close'].forEach(id => { const a = document.getElementById(id);
  if (a) a.addEventListener('click', ev => { ev.preventDefault(); post({action: id}); }); });
const box = document.querySelector('.box');
new ResizeObserver(() => post({action: 'height', h: box.scrollHeight})).observe(box);
]]

  local rows = {}   -- the entries shown, by index in the page

  local function html()
    local all = deps.entries(account)
    local now = hs.timer.secondsSinceEpoch() * 1000
    local by, older, counts = { limit = {}, attention = {}, working = {}, done = {}, seen = {} }, 0, {}
    for _, e in ipairs(all) do
      if e.state == "done" and now - (e.at or now) > OLD_DONE_MS then older = older + 1
      elseif e.limit then table.insert(by.limit, e)
      elseif by[e.state] then table.insert(by[e.state], e) end
    end
    -- Waiting: the oldest first (it has waited longest); the others: newest first.
    table.sort(by.attention, function(a, b) return (a.at or 0) < (b.at or 0) end)
    table.sort(by.limit, function(a, b) return (a.at or 0) < (b.at or 0) end)
    table.sort(by.working, function(a, b) return (a.at or 0) > (b.at or 0) end)
    table.sort(by.done, function(a, b) return (a.at or 0) > (b.at or 0) end)
    table.sort(by.seen, function(a, b) return (a.at or 0) > (b.at or 0) end)
    for st, l in pairs(by) do counts[st] = #l end

    rows = {}
    local h = { "<!DOCTYPE html><html><head><meta charset='utf-8'><style>", CSS, "</style></head><body",
      big and " class='big'" or "", "><div class='box'>" }
    local sum = {}
    if counts.limit > 0 then sum[#sum + 1] = "<b style='color:#FF453A'>" .. esc(S.stopped(counts.limit)) .. "</b>" end
    if counts.attention > 0 then sum[#sum + 1] = esc(S.waiting(counts.attention)) end
    if counts.working > 0 then sum[#sum + 1] = esc(S.working(counts.working)) end
    if counts.done > 0 then sum[#sum + 1] = esc(S.done(counts.done)) end
    local title = S.panelTitle .. (account and all[1] and (" · " .. all[1].p.label) or "")
    h[#h + 1] = "<div class='head'><b>" .. esc(title) .. "</b><span>" .. table.concat(sum, " · ") .. "<a href='#' id='close' title='" .. esc(S.panelClose) .. "'>×</a></span></div><div class='list'>"
    if #by.limit + #by.attention + #by.working + #by.done + #by.seen == 0 then
      h[#h + 1] = "<div class='empty'>" .. esc(S.noSessions) .. "</div>"
    end
    for _, g in ipairs(GROUPS) do
      local l = by[g.state]
      if #l > 0 then
        h[#h + 1] = "<div class='g' style='color:" .. g.color .. "'>" .. esc(g.title) .. "</div>"
        for _, e in ipairs(l) do
          rows[#rows + 1] = e
          local line
          if g.state == "working" then
            line = (e.agents or 0) > 0 and ("<span class='a'>" .. esc(S.agentsRunning(e.agents)) .. "</span>") or esc(S.inTurn)
            if e.detail then line = line .. " · " .. esc(S.lastReport) .. " " .. esc(e.detail) end
          else
            local txt = e.why or e.detail
            line = txt and esc(txt) or nil
            if g.state == "limit" and line then line = "<span style='color:#FF453A'>" .. line .. "</span>" end
          end
          h[#h + 1] = string.format(
            "<div class='r%s' data-i='%d'><div class='t'><b>%s</b><span class='m'><span style='color:%s'>%s</span> · %s%s</span></div>%s</div>",
            g.state == "seen" and " seen" or "", #rows, esc(e.title), esc(e.p.color or "#999"), esc(e.p.label), esc(deps.ago(e.at or now)),
            g.state == "working" and ""
              or ("<span class='hide' title='" .. esc(g.state == "seen" and S.panelHideSeen or S.panelHide) .. "'>✓</span>"),
            line and ("<div class='d'>" .. line .. "</div>") or "")
        end
      end
    end
    if older > 0 then h[#h + 1] = "<div class='old'>" .. esc(S.panelOlder(older)) .. "</div>" end
    h[#h + 1] = "</div><div class='foot'><span>" .. esc(S.panelHelp) .. "</span>"
    h[#h + 1] = "<span>"
    if counts.attention > 0 then h[#h + 1] = "<a href='#' id='next'>" .. esc(S.panelNext) .. "</a>" end
    h[#h + 1] = "<a href='#' id='more'>" .. esc(S.panelMore) .. "</a></span>"
    h[#h + 1] = "</div></div><script>" .. SCRIPT .. "</script></body></html>"
    return table.concat(h)
  end

  -- Under the anchor point (the button clicked), inside that screen.
  local function frame(height)
    local scr
    for _, s in ipairs(hs.screen.allScreens()) do
      local f = s:fullFrame()
      if anchor.x >= f.x and anchor.x < f.x + f.w and anchor.y >= f.y and anchor.y < f.y + f.h then
        scr = s:frame(); break
      end
    end
    if not scr then
      -- On no screen (on an edge): the nearest one, not the mouse's.
      local best
      for _, sc in ipairs(hs.screen.allScreens()) do
        local f = sc:fullFrame()
        local dx = math.max(f.x - anchor.x, 0, anchor.x - (f.x + f.w))
        local dy = math.max(f.y - anchor.y, 0, anchor.y - (f.y + f.h))
        if not best or dx + dy < best then best, scr = dx + dy, sc:frame() end
      end
    end
    scr = scr or hs.screen.mainScreen():frame()
    local w = width()
    local x = math.max(scr.x + MARGIN, math.min(anchor.x - w / 2, scr.x + scr.w - w - MARGIN))
    local y = anchor.y + 6
    local hmax = scr.y + scr.h - y - MARGIN
    if hmax < 240 then y = math.max(scr.y + MARGIN, anchor.y - 6 - height); hmax = anchor.y - 6 - y end
    return { x = x, y = y, w = w, h = math.min(height, hmax) }
  end

  function M.close()
    if tap then tap:stop(); tap = nil end
    if ticker then ticker:stop(); ticker = nil end
    if view then view:delete(); view = nil end
    lastHTML = nil
  end

  function M.isOpen() return view ~= nil end
  function M.isBig() return view ~= nil and big end
  function M.frame() return view and view:frame() end

  -- The sessions changed: show them again, if open.
  function M.refresh()
    if not view then return end
    local page = html()
    if page ~= lastHTML then lastHTML = page; view:html(page) end
  end

  local function onMessage(msg)
    local m = msg.body or {}
    if m.action == "height" and view then
      view:frame(frame((tonumber(m.h) or 200) + 2))
    elseif m.action == "open" then
      local e = rows[m.i]
      M.close()
      if e then deps.open(e) end
    elseif m.action == "dismiss" then
      local e = rows[m.i]
      if e then deps.dismiss(e) end
      M.refresh()
    elseif m.action == "close" then
      M.close()
    elseif m.action == "next" then
      M.close()
      deps.nextWaiting()
    elseif m.action == "more" then
      local f = view and view:frame()
      M.close()
      deps.more(f and { x = f.x + f.w - 160, y = f.y + f.h } or anchor)
    end
  end

  -- Open it under `at` (else under the mouse), for one account or all (nil).
  function M.open(at, accountId, opts)
    M.close()
    anchor, account, big = at or hs.mouse.absolutePosition(), accountId, (opts and opts.big) or false
    local uc = hs.webview.usercontent.new("claudeTabsPanel"):setCallback(onMessage)
    view = hs.webview.new(frame(200), {}, uc)
    view:windowStyle({ "borderless", "nonactivating" })
    view:transparent(true)
    view:level(hs.drawing.windowLevels.floating)
    view:behavior(hs.drawing.windowBehaviors.canJoinAllSpaces)
    lastHTML = html()
    view:html(lastHTML)
    view:show()
    view:bringToFront(true)
    -- It stays open while you work (clicks elsewhere go through): the same
    -- button, its × or opening a session closes it. When big, any key too (you
    -- are back).
    if big then
      tap = hs.eventtap.new({ hs.eventtap.event.types.keyDown }, function()
        hs.timer.doAfter(0, M.close); return false
      end):start()
    end
    -- Read from a distance, maybe for hours: "3 min" must not stay "3 min".
    if big then ticker = hs.timer.doEvery(60, M.refresh) end
  end

  -- The same button again closes it.
  function M.toggle(at, accountId)
    if view and account == accountId then M.close() else M.open(at, accountId) end
  end

  -- Checks: the page as it would show now.
  function M.html(accountId) account = accountId; return html() end

  return M
end
