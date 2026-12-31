-- ZoneTrack: keep the default quest tracker showing the quests whose map area
-- (C_QuestLog.GetQuestsOnMap) is in the zone you're standing in, sort it by distance,
-- and point the quest arrow at the nearest one.
local ADDON = ...

local DEFAULTS = {
  enabled          = true,
  keepPins         = true,  -- quests you track by hand stay tracked everywhere
  turnIns          = true,  -- track this zone's finished quests where the map shows them
  finishedAnywhere = true,  -- also track finished quests from every zone, below this zone's
  skipHandOffs     = true,  -- ...except ones with no item/spell reward and no real objectives
  nearestFirst     = false, -- tracker full: false = quest log order, true = nearest first
  autoSort         = true,  -- keep the tracker sorted nearest-first (also while you move)
  autoArrow        = true,  -- point the quest arrow at the nearest tracked quest
  newQuestArrow    = true,  -- a quest you just accepted keeps the arrow until it's turned in
  labels           = true,  -- short "why" words next to quests in the tracker
  hoverInfo        = true,  -- hovering a quest's title in the tracker explains it
  showButton       = true,
  debug            = false, -- chat log of every decision
}

local S, C            -- account settings, per-character state
local expect = {}     -- [questID] = true/false: watch changes we caused
local suppressed = {} -- [questID] = true: you untracked it in this zone; leave it until the zone changes
local autoMark = {}       -- [questID] = true: the game acted on this quest this frame (accept, progress, turn-in)
local pendingWatch = {}   -- [questID] = true: watch changes we didn't make, classified next frame
local pendingSuper        -- arrow target we didn't set, classified next frame
local extras = {}     -- [questID] = true: finished quests from other zones we track
local lastZone
local orderGaveUp = false -- a reorder didn't stick; cleared on zone change / button
local pending = false
local afterCombat = false
local sortWanted = true   -- re-sort by distance on the next pass (arrow moved, zone, accept, turn-in)
local poiSortPending = false -- a quest was just accepted: sort again once its map position arrives

local arrowPaused = false -- you picked an arrow target yourself (see nearestTick for when that ends)
local pausedQuest         -- the quest you picked
local pausedNearest       -- what auto would have picked at that moment
local pausedAccepted      -- the hold is for a quest you just accepted (only turn-in/gone ends it)
local acceptedNow = {}    -- [questID] = true: accepted this frame
local gone = {}           -- [questID] = true: turned in, not yet out of the log
local expectSuper         -- quest we just pointed the arrow at
local reordering = false  -- inside applyOrder: arrow changes there are ours
local moving = false
local moveTimer           -- pending "nearest could change now" check while you move
local lastNearest         -- nearest tracked quest at the last check
local zoneSet = {}        -- [questID] = true: tracked because its area is on this zone's map
local notHandOff = {}     -- [questID] = true: has a reward or real objectives (that never changes)

local openSettings, updateButton, updateTags

local function dbg(...)
  if S and S.debug then print("|cff66ccffZoneTrack|r", ...) end
end

local function title(q)
  return (C_QuestLog.GetTitleForQuestID(q) or "?") .. " (" .. tostring(q) .. ")"
end

local function isWatched(q)
  return C_QuestLog.GetQuestWatchType(q) ~= nil
end

local function isInside(q)
  if not (C_Minimap and C_Minimap.IsInsideQuestBlob) then return false end
  local inside = C_Minimap.IsInsideQuestBlob(q)
  if issecretvalue and issecretvalue(inside) then return false end
  return inside and true or false
end

-- 0 when you stand inside the quest's highlighted area (C_Minimap.IsInsideQuestBlob),
-- otherwise the client's own distance in yards to the middle of its nearest area.
local function dist(q)
  if isInside(q) then return 0 end
  local dsq, onContinent = C_QuestLog.GetDistanceSqToQuest(q)
  if issecretvalue and (issecretvalue(dsq) or issecretvalue(onContinent)) then return nil end
  if dsq and onContinent then return math.sqrt(dsq) end
end

local function watchList()
  local t = {}
  for i = 1, C_QuestLog.GetNumQuestWatches() do
    local q = C_QuestLog.GetQuestIDForQuestWatchIndex(i)
    if q then t[#t + 1] = q end
  end
  return t
end

-- A hand-off is a quest with nothing to show for it: no item, no item choice, no spell,
-- and no objectives other than "log" text (talk to / deliver to the next person).
-- A quest's rewards and objectives never change, so a "not a hand-off" answer is kept.
-- A "hand-off" answer is checked again next time: reward data can arrive after login.
local function isHandOff(q)
  if notHandOff[q] then return false end
  local has = (GetNumQuestLogRewards(q) or 0) + (GetNumQuestLogChoices(q) or 0) > 0
  if not has then
    local sp = C_QuestInfoSystem and C_QuestInfoSystem.GetQuestRewardSpells and C_QuestInfoSystem.GetQuestRewardSpells(q)
    has = type(sp) == "table" and #sp > 0
  end
  if not has then
    for _, o in ipairs(C_QuestLog.GetQuestObjectives(q) or {}) do
      if o.type ~= "log" then has = true break end
    end
  end
  if has then notHandOff[q] = true end
  return not has
end

-- Zone-level map (mapType 3) the player is in; walks up from caves/micro-dungeons.
-- Returns nil while the client only knows the continent (right after login).
local function zoneMap()
  local m = C_Map.GetBestMapForUnit("player")
  local guard = 0
  while m and guard < 10 do
    guard = guard + 1
    local info = C_Map.GetMapInfo(m)
    if not info then return nil end
    if info.mapType == 3 then return m end
    if info.mapType < 3 then return nil end
    m = info.parentMapID
  end
end

-- ---------------------------------------------------------------- arrow

local schedule, classifyPending, sortList
local function pointArrow(q)
  if C_SuperTrack.GetSuperTrackedQuestID() == q then return end
  expectSuper = q
  C_SuperTrack.SetSuperTrackedQuestID(q)
  dbg("arrow ->", title(q))
end

-- The nearest tracked quest gets the arrow (setting), and when it changes the tracker is
-- re-sorted (setting). While you move, check again at the earliest moment a different
-- quest could become the nearest: each distance changes by at most the distance you
-- move, so the runner-up can't overtake before you've covered half the gap.
-- justSorted: the caller just sorted the tracker, don't do it again.
local function nearestTick(force, justSorted)
  if moveTimer then moveTimer:Cancel(); moveTimer = nil end
  if not S.enabled then return end
  if UnitOnTaxi("player") then return end
  local arrowOn = force or S.autoArrow

  local cur = C_SuperTrack.GetSuperTrackedQuestID()
  -- One pass over the watch list: nearest, and runner-up = nearest that is actually
  -- farther (quests at exactly the same distance, same area, can never overtake).
  local best, dBest, dNext, curD = nil, math.huge, math.huge, nil
  for i = 1, C_QuestLog.GetNumQuestWatches() do
    local q = C_QuestLog.GetQuestIDForQuestWatchIndex(i)
    -- a quest being turned in is still in the tracker for a moment; never aim at it
    local d = q and not gone[q] and C_QuestLog.GetLogIndexForQuestID(q) and dist(q)
    if d then
      if q == cur then curD = d end
      if d < dBest then
        dNext = dBest
        best, dBest = q, d
      elseif d > dBest and d < dNext then
        dNext = d
      end
    end
  end
  -- On a tie (e.g. standing inside two overlapping areas) keep the current target.
  if curD and curD == dBest then best = cur end

  -- A held arrow (your pick, or a quest you just accepted) lets go when it no longer makes sense.
  if arrowOn and arrowPaused and not force then
    local why
    if cur ~= pausedQuest then why = "the arrow moved off it"
    elseif gone[pausedQuest] or not C_QuestLog.GetLogIndexForQuestID(pausedQuest) then why = "it's gone"
    elseif not pausedAccepted then
      if C_QuestLog.IsComplete(pausedQuest) and pausedNearest ~= pausedQuest then why = "it's finished"
      elseif best and pausedNearest and best ~= pausedNearest then why = "a different quest is nearest now"
      end
    end
    if why then
      arrowPaused, pausedQuest, pausedNearest, pausedAccepted = false, nil, nil, nil
      dbg("auto arrow back on:", why)
      if updateButton then updateButton() end
    end
  end

  local nearestChanged = best ~= nil and best ~= lastNearest
  lastNearest = best
  -- Sort before moving the arrow: re-tracking the arrow's own quest would clear the arrow.
  if nearestChanged and not justSorted then sortList() end
  if arrowOn and best and (force or not arrowPaused) then pointArrow(best) end

  if not (arrowOn or S.autoSort) or not moving then return end
  -- Inside an area the nearest only changes when you leave it, which fires
  -- PLAYER_INSIDE_QUEST_BLOB_STATE_CHANGED.
  if dBest == 0 or dNext == math.huge then
    if S.debug then dbg("move check: none needed -", dBest == 0 and "you're in a quest area" or "nothing to overtake") end
    return
  end
  -- GetUnitSpeed is a secret value while unit stats are restricted (combat); no timer
  -- then. PLAYER_REGEN_ENABLED re-runs this.
  local speed = GetUnitSpeed("player")
  if issecretvalue and issecretvalue(speed) then
    if S.debug then dbg("move check: none - your speed is hidden until the fight ends") end
    return
  end
  if not speed or speed <= 0 then
    if S.debug then dbg("move check: none - the game reports speed 0") end
    return
  end
  local wait = (dNext - dBest) / 2 / speed
  if S.debug then
    dbg(string.format("move check in %.1fs (nearest %s at %d yd, next at %d yd, speed %.1f yd/s)",
      wait, title(best), math.floor(dBest + 0.5), math.floor(dNext + 0.5), speed))
  end
  moveTimer = C_Timer.NewTimer(wait, function()
    moveTimer = nil
    nearestTick()
  end)
end

-- what auto would pick right now (for remembering it when you pick by hand)
local function nearestNow()
  local best, dBest = nil, math.huge
  for _, q in ipairs(watchList()) do
    local d = not gone[q] and dist(q)
    if d and d < dBest then best, dBest = q, d end
  end
  return best
end

-- ---------------------------------------------------------------- tracker order

-- The tracker draws the watch list in order, and the client inserts every new watch at
-- position 1. Untracking a quest leaves the others in their order, so: find the longest
-- tail of the wanted order that the current list already has in the same relative order
-- (gaps allowed), leave those quests alone, and re-track only the ones above it,
-- bottom-to-top. Moving one quest to the top re-tracks just that quest.
local function applyOrder(want)
  local cur = watchList()
  if #cur ~= #want then return true end
  local j, k = #cur, #want + 1
  for i = #want, 1, -1 do
    while j >= 1 and cur[j] ~= want[i] do j = j - 1 end
    if j < 1 then break end
    j, k = j - 1, i
  end
  if k == 1 then return true end
  if S.debug then dbg("reorder: re-tracking", k - 1, "of", #want) end
  -- Untracking the quest the arrow points at clears the arrow; put it back afterwards.
  local arrow = C_SuperTrack.GetSuperTrackedQuestID()
  reordering = true
  for i = 1, k - 1 do
    local q = want[i]
    expect[q] = false
    C_QuestLog.RemoveQuestWatch(q)
  end
  for i = k - 1, 1, -1 do
    local q = want[i]
    expect[q] = true
    C_QuestLog.AddQuestWatch(q)
    if not isWatched(q) then expect[q] = nil end
  end
  reordering = false
  if arrow and arrow > 0 and isWatched(arrow) and C_SuperTrack.GetSuperTrackedQuestID() ~= arrow then
    expectSuper = arrow
    C_SuperTrack.SetSuperTrackedQuestID(arrow)
    dbg("re-tracking cleared the arrow; put it back on", title(arrow))
  end
  cur = watchList()
  for i = 1, #want do
    if cur[i] ~= want[i] then return false end
  end
  return true
end

-- This zone's quests on top (nearest first when sorting), finished ones from elsewhere below.
local function fixOrder(sortByDistance)
  if orderGaveUp then return end
  local main, fin = {}, {}
  for i, q in ipairs(watchList()) do
    if extras[q] then fin[#fin + 1] = q else main[#main + 1] = { q = q, i = i, d = sortByDistance and dist(q) } end
  end
  if sortByDistance then
    local arrow = C_SuperTrack.GetSuperTrackedQuestID()
    table.sort(main, function(a, b)
      if a.d and b.d and a.d == b.d and (a.q == arrow or b.q == arrow) then return a.q == arrow end
      if a.d and b.d then return a.d < b.d end
      if a.d or b.d then return a.d ~= nil end
      return a.i < b.i
    end)
    if S.debug then
      local parts = {}
      for _, it in ipairs(main) do
        parts[#parts + 1] = (C_QuestLog.GetTitleForQuestID and C_QuestLog.GetTitleForQuestID(it.q) or tostring(it.q))
          .. " " .. (it.d and string.format("%dyd", it.d) or "no distance")
      end
      dbg("sort:", #parts > 0 and table.concat(parts, ", ") or "nothing to sort")
    end
  end
  local want = {}
  for _, it in ipairs(main) do want[#want + 1] = it.q end
  for _, q in ipairs(fin) do want[#want + 1] = q end
  if not applyOrder(want) then
    orderGaveUp = true
    dbg("couldn't reorder the tracker - not trying again until you change zones or click the button")
  end
end

-- Distance sort outside a full pass: when you stop moving, or the nearest quest changes.
-- In combat it waits for the fight to end (PLAYER_REGEN_ENABLED runs a pass that sorts).
function sortList()
  if not S.enabled or not S.autoSort then return end
  if InCombatLockdown() then
    sortWanted, afterCombat = true, true
    return
  end
  if UnitOnTaxi("player") then return end
  fixOrder(true)
end

-- ---------------------------------------------------------------- main pass

local function refresh(forceSort)
  if not S.enabled then return end
  if InCombatLockdown() then afterCombat = true return end
  -- On a flight path, wait for landing (PLAYER_CONTROL_GAINED) instead of re-tracking
  -- at every zone border you fly over.
  if UnitOnTaxi("player") then return end
  -- Where you are: a zone map, or an instance. Instances have no map of their own here
  -- (the client reports the continent), so inside one the instance is matched to the
  -- quest-log header the game files its quests under.
  local place, placeName, instanceName
  if IsInInstance() then
    instanceName = GetInstanceInfo()
    if not instanceName or instanceName == "" then return end
    place, placeName = "instance:" .. instanceName, instanceName
  else
    local zone = zoneMap()
    if not zone then return end
    local info = C_Map.GetMapInfo(zone)
    place, placeName = zone, (info and info.name or "?") .. " " .. zone
  end
  local entered = place ~= lastZone
  if entered then
    wipe(suppressed)
    lastZone = place
    orderGaveUp = false
    arrowPaused = false
    sortWanted = true
    dbg(instanceName and "instance:" or "zone:", placeName)
  end

  local wanted, list = {}, {}
  local function want(q, idx)
    if q and q > 0 and idx and not wanted[q] and not suppressed[q]
        and (S.turnIns or not C_QuestLog.IsComplete(q)) then
      wanted[q] = true
      -- distance only matters for "when the tracker is full, track the nearest first"
      list[#list + 1] = { q = q, idx = idx, d = S.nearestFirst and dist(q) or nil }
    end
  end
  if instanceName then
    -- Quests under the quest-log header named after this instance.
    local header, headers = nil, {}
    for i = 1, (C_QuestLog.GetNumQuestLogEntries() or 0) do
      local info = C_QuestLog.GetInfo(i)
      if info and info.isHeader then
        header = info.title
        headers[#headers + 1] = tostring(header)
      elseif info and header == instanceName then
        want(info.questID, i)
      end
    end
    if entered then
      dbg("quests under the", instanceName, "header:", #list,
          #list == 0 and ("| headers in your log: " .. table.concat(headers, ", ")) or "")
    end
  else
    -- Quests with a map area in this zone.
    for _, e in ipairs(C_QuestLog.GetQuestsOnMap(place) or {}) do
      want(e.questID, e.questID and C_QuestLog.GetLogIndexForQuestID(e.questID))
    end
  end

  wipe(zoneSet)
  for q in pairs(wanted) do zoneSet[q] = true end

  -- Who gets in first when the tracker is full.
  if S.nearestFirst then
    table.sort(list, function(a, b)
      if a.d and b.d then return a.d < b.d end
      if a.d or b.d then return a.d ~= nil end
      return a.idx < b.idx
    end)
  else
    table.sort(list, function(a, b) return a.idx < b.idx end)
  end

  -- A quest you just accepted stays tracked until you reach the zone where its area is
  -- (it shows up in this zone's list above): "go to Ironforge" stays visible all the way there.
  for q in pairs(C.fresh) do
    local idx = C_QuestLog.GetLogIndexForQuestID(q)
    if not idx then
      C.fresh[q] = nil
    elseif wanted[q] then
      C.fresh[q] = nil
      dbg("reached the area of", title(q), "- handled like any other quest from now on")
    elseif not suppressed[q] then
      wanted[q] = true
      list[#list + 1] = { q = q, idx = idx, d = S.nearestFirst and dist(q) or nil }
    end
  end

  -- Finished quests from anywhere, quest log order, after this zone's quests.
  local extraList = {}
  if S.finishedAnywhere then
    local n = C_QuestLog.GetNumQuestLogEntries() or 0
    for i = 1, n do
      local info = C_QuestLog.GetInfo(i)
      local q = info and not info.isHeader and info.questID
      if q and q > 0 and not wanted[q] and not C.dismissed[q] and C_QuestLog.IsComplete(q)
          and not (S.skipHandOffs and isHandOff(q)) then
        wanted[q] = true
        extraList[#extraList + 1] = q
      end
    end
  end

  -- Untrack first so the slots are free.
  for _, q in ipairs(watchList()) do
    if not wanted[q] and not (S.keepPins and C.pins[q]) then
      expect[q] = false
      C_QuestLog.RemoveQuestWatch(q)
      dbg("untrack", title(q))
    end
  end

  -- This zone's quests get free slots before finished ones.
  local max = Constants and Constants.QuestWatchConsts and Constants.QuestWatchConsts.MAX_QUEST_WATCHES
  local free = max and (max - C_QuestLog.GetNumQuestWatches()) or math.huge
  local addZone, addExtra, skipped = {}, {}, 0
  for _, it in ipairs(list) do
    if not isWatched(it.q) then
      if free > 0 then addZone[#addZone + 1] = it.q; free = free - 1 else skipped = skipped + 1 end
    end
  end
  for _, q in ipairs(extraList) do
    if not isWatched(q) then
      if free > 0 then addExtra[#addExtra + 1] = q; free = free - 1 else skipped = skipped + 1 end
    end
  end
  if skipped > 0 then dbg("tracker full (" .. tostring(max) .. "),", skipped, "quests left untracked") end

  local function watch(q, what)
    expect[q] = true
    C_QuestLog.AddQuestWatch(q)
    if isWatched(q) then
      dbg(what, title(q))
    else
      expect[q] = nil
      dbg("tracker refused", title(q), "- watched:", C_QuestLog.GetNumQuestWatches())
    end
  end
  -- New watches go in at the top, so add bottom-to-top.
  for i = #addExtra, 1, -1 do watch(addExtra[i], "track finished") end
  for i = #addZone, 1, -1 do watch(addZone[i], "track") end

  wipe(extras)
  for _, q in ipairs(extraList) do extras[q] = true end

  -- Distance sort only at the moments that call for it; any other pass just keeps
  -- finished quests at the bottom, so the list doesn't reshuffle with every kill/loot.
  local sorted = forceSort or (S.autoSort and sortWanted)
  fixOrder(sorted)
  sortWanted = false
  nearestTick(false, sorted)
  if updateTags then updateTags() end
end

function schedule()
  if pending then return end
  pending = true
  C_Timer.After(0, function()
    pending = false
    classifyPending()
    refresh()
  end)
end

-- Returns true when the change was our own, so it doesn't trigger another refresh.
-- Anything else is classified a frame later (classifyPending): the game's own tracking
-- (auto-track on accept or on progress, untrack on turn-in) arrives around the matching
-- QUEST_ACCEPTED / QUEST_WATCH_UPDATE / QUEST_REMOVED in either order.
local function onWatchChanged(q)
  if not q then return end
  local added = isWatched(q)
  if expect[q] ~= nil and expect[q] == added then
    expect[q] = nil
    return true
  end
  expect[q] = nil
  pendingWatch[q] = true
end

function classifyPending()
  for q in pairs(pendingWatch) do
    if autoMark[q] or not C_QuestLog.GetLogIndexForQuestID(q) then
      -- the game did it (or the quest is gone); ZoneTrack manages it like any other
    elseif isWatched(q) then
      C.pins[q] = true
      suppressed[q] = nil
      dbg("you tracked", title(q), "- kept in every zone")
    elseif extras[q] then
      C.pins[q] = nil
      C.dismissed[q] = true
      dbg("you untracked finished", title(q), "- won't track it again")
    else
      C.pins[q] = nil
      if C.fresh[q] then
        C.fresh[q] = nil
        dbg("you untracked new quest", title(q), "- handled like any other quest from now on")
      else
        suppressed[q] = true
        dbg("you untracked", title(q), "- left alone until you change zones")
      end
    end
  end
  if pendingSuper then
    -- The game points the arrow at a quest you just accepted; that isn't your pick, but
    -- (setting) it keeps the arrow until it's turned in: finish with that quest giver first.
    if acceptedNow[pendingSuper] and S.newQuestArrow and S.autoArrow
        and C_SuperTrack.GetSuperTrackedQuestID() == pendingSuper then
      arrowPaused, pausedQuest, pausedNearest, pausedAccepted = true, pendingSuper, nil, true
      dbg("new quest", title(pendingSuper), "keeps the arrow until it's turned in")
    elseif not autoMark[pendingSuper] and C_SuperTrack.GetSuperTrackedQuestID() == pendingSuper and S.autoArrow then
      arrowPaused = true
      pausedQuest = pendingSuper
      pausedNearest = nearestNow()
      pausedAccepted = nil
      dbg("you pointed the arrow at", title(pendingSuper), "- auto arrow waits until it's done, or you move on")
    end
    pendingSuper = nil
    if updateButton then updateButton() end
    if updateTags then updateTags() end
  end
  wipe(pendingWatch)
  wipe(autoMark)
  wipe(acceptedNow)
end

local function onSuperTrackChanged()
  local cur = C_SuperTrack.GetSuperTrackedQuestID()
  if reordering then return end
  if expectSuper and cur == expectSuper then
    expectSuper = nil
    return
  end
  expectSuper = nil
  if not cur or cur == 0 then
    -- Arrow target gone (quest untracked/turned in, or cleared outside a reorder):
    -- your pick no longer exists, so auto takes over again.
    -- Re-pick next frame, once a turned-in quest has left the tracker.
    dbg("arrow cleared")
    arrowPaused = false
    schedule()
    if updateButton then updateButton() end
    return
  end
  pendingSuper = cur
  schedule()
end

-- Button / manual: sort the tracker by distance and point the arrow at the nearest quest now.
local function sortNow()
  orderGaveUp = false
  arrowPaused = false
  if InCombatLockdown() then
    nearestTick(true)
    afterCombat = true
    return
  end
  refresh(true)
  nearestTick(true)
end

-- ---------------------------------------------------------------- button

local button
local function buildButton()
  button = CreateFrame("Button", "ZoneTrackButton", UIParent)
  button:SetSize(32, 32)
  button:SetFrameStrata("MEDIUM")
  button:SetMovable(true)
  button:SetClampedToScreen(true)
  button:RegisterForDrag("LeftButton")
  button:RegisterForClicks("LeftButtonUp", "RightButtonUp")
  local icon = button:CreateTexture(nil, "ARTWORK")
  icon:SetAllPoints()
  icon:SetTexture("Interface\\Icons\\INV_Misc_Spyglass_03")
  button:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")

  if S.buttonPos then
    local p = S.buttonPos
    button:SetPoint(p[1], UIParent, p[2], p[3], p[4])
  elseif ObjectiveTrackerFrame then
    button:SetPoint("BOTTOMRIGHT", ObjectiveTrackerFrame, "TOPLEFT")
  else
    button:SetPoint("CENTER")
  end

  button:SetScript("OnDragStart", button.StartMoving)
  button:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    local p, _, rp, x, y = self:GetPoint()
    S.buttonPos = { p, rp, x, y }
  end)
  button:SetScript("OnClick", function(self, b)
    if b == "RightButton" then
      if openSettings then openSettings() end
    else
      sortNow()
    end
  end)
  button:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_LEFT")
    GameTooltip:AddLine("ZoneTrack")
    GameTooltip:AddLine("Left-click: sort the tracker now and point the arrow at the nearest quest (ends a held arrow)", 1, 1, 1, true)
    GameTooltip:AddLine("Right-click: settings", 1, 1, 1)
    GameTooltip:AddLine("Drag: move this button", 1, 1, 1)
    if not S.enabled then
      GameTooltip:AddLine("ZoneTrack is turned off", 1, 0.3, 0.3)
    elseif not S.autoArrow then
      GameTooltip:AddLine("Auto arrow: off", 0.7, 0.7, 0.7)
    elseif arrowPaused and pausedQuest then
      GameTooltip:AddLine("Auto arrow: held on " .. (C_QuestLog.GetTitleForQuestID(pausedQuest) or "?") ..
        (pausedAccepted and " (new quest, until it's turned in)" or " (your pick)"), 1, 0.8, 0.2, true)
    else
      GameTooltip:AddLine("Auto arrow: on", 0.3, 1, 0.3)
    end
    GameTooltip:Show()
  end)
  button:SetScript("OnLeave", function() GameTooltip:Hide() end)

  updateButton = function()
    button:SetShown(S.showButton)
    icon:SetDesaturated(not S.enabled)
  end
  updateButton()
end

-- ---------------------------------------------------------------- why: labels and hover

-- Why ZoneTrack has a quest tracked; nil when it isn't ZoneTrack's doing.
local function trackReason(q)
  if not S.enabled or not isWatched(q) then return nil end
  if S.keepPins and C.pins[q] then return "pinned" end
  if C.fresh[q] then return "new" end
  if extras[q] then return "turn-in" end
  if zoneSet[q] then return "zone" end
end

-- Why the arrow is on this quest; nil when it isn't.
local function arrowReason(q)
  if not S.enabled or C_SuperTrack.GetSuperTrackedQuestID() ~= q then return nil end
  if not S.autoArrow then return "auto off" end
  if arrowPaused and pausedQuest == q then return pausedAccepted and "new quest" or "your pick" end
  return "nearest"
end

-- Labels sit left of each quest's map button, outside the tracker: text the tracker
-- doesn't know about can't take space in its layout. Each label is our own FontString
-- on the quest's block, kept in our table; nothing is written into Blizzard's tables.
local trackerModules = {}
local labelOf = setmetatable({}, { __mode = "k" })
local poiWidth

local function setLabel(block, q)
  local fs = labelOf[block]
  local text
  if S.labels and S.enabled then
    local r, a = trackReason(q), arrowReason(q)
    if r == "zone" then r = nil end
    if a == "nearest" then a = nil end
    a = a and ("arrow: " .. a)
    text = r and a and (r .. ", " .. a) or r or a
  end
  if not text then
    if fs then fs:Hide() end
    return
  end
  local header = block.HeaderText
  if not header then return end
  if not fs then
    fs = block:CreateFontString(nil, "ARTWORK")
    fs:SetFontObject(header:GetFontObject() or GameFontNormalSmall)
    fs:SetJustifyH("RIGHT")
    fs:SetTextColor(0.4, 0.8, 1)
    labelOf[block] = fs
  end
  -- Blizzard anchors the map button's right edge 7px left of the title; all map
  -- buttons share one template, so any one gives the width.
  if block.poiButton then poiWidth = block.poiButton:GetWidth() end
  fs:ClearAllPoints()
  fs:SetPoint("TOPRIGHT", header, "TOPLEFT", -(7 + (poiWidth or 0) + 4), 0)
  fs:SetText(text)
  fs:Show()
end

function updateTags()
  for _, m in ipairs(trackerModules) do
    for i = 1, C_QuestLog.GetNumQuestWatches() do
      local q = C_QuestLog.GetQuestIDForQuestWatchIndex(i)
      local block = q and m:GetExistingBlock(q)
      if block then setLabel(block, q) end
    end
  end
end

local function whyLines(q)
  local t = {}
  local r = trackReason(q)
  if r == "pinned" then
    t[#t + 1] = "Pinned: you tracked it yourself, so it stays tracked in every zone. Untrack it to undo that."
  elseif r == "new" then
    t[#t + 1] = "New: you just accepted it. It stays tracked until you reach the zone with its area; from then on it's handled like the rest."
  elseif r == "turn-in" then
    t[#t + 1] = "Turn-in: finished, and handed in somewhere else. If you untrack it, it stays untracked."
  elseif r == "zone" then
    t[#t + 1] = C_QuestLog.IsComplete(q) and "Finished; you hand it in in this zone." or "Its area is on this zone's map."
  else
    t[#t + 1] = "ZoneTrack didn't track this one (you or the game just did)."
  end
  local d = dist(q)
  if d == 0 then
    t[#t + 1] = "You're in its area."
  elseif d then
    t[#t + 1] = math.floor(d + 0.5) .. " yd to the middle of its nearest area."
  end
  local a = arrowReason(q)
  if a == "auto off" then
    t[#t + 1] = "Arrow: the auto arrow is off in the settings, so the arrow stays where you or the game put it."
  elseif a == "your pick" then
    t[#t + 1] = "Arrow: you picked this quest. The auto arrow takes over again when it's finished or a different quest becomes the nearest."
  elseif a == "new quest" then
    t[#t + 1] = "Arrow: you just accepted this quest, so it keeps the arrow until you turn it in."
  elseif a == "nearest" then
    t[#t + 1] = "Arrow: it's the nearest tracked quest."
  end
  return t
end

-- Blizzard announces hovers on a quest's title in the tracker. In a group it shows a
-- party-progress tooltip first and ZoneTrack adds to it; otherwise it shows none, so
-- ZoneTrack's lines are the tooltip. Blizzard hides GameTooltip when the mouse leaves.
local function explain(block, q, inGroup)
  if not S.hoverInfo or not S.enabled or not q then return end
  if inGroup then
    GameTooltip:AddLine(" ")
  else
    GameTooltip:ClearAllPoints()
    GameTooltip:SetPoint("TOPRIGHT", block, "TOPLEFT", 0, 0)
    GameTooltip:SetOwner(block, "ANCHOR_PRESERVE")
  end
  GameTooltip:AddLine("ZoneTrack", 0.4, 0.8, 1)
  for _, line in ipairs(whyLines(q)) do GameTooltip:AddLine(line, 1, 1, 1, true) end
  GameTooltip:Show()
end

local hoverOwner = {}
local function hookTracker()
  if #trackerModules > 0 then return true end
  for _, m in ipairs({ _G.QuestObjectiveTracker, _G.CampaignQuestObjectiveTracker }) do
    if type(m) == "table" and m.UpdateSingle and m.GetExistingBlock then
      trackerModules[#trackerModules + 1] = m
      -- Runs after Blizzard lays out each quest (blocks are reused, so set it every time).
      hooksecurefunc(m, "UpdateSingle", function(self, quest)
        local q = quest and quest.GetID and quest:GetID()
        local block = q and self:GetExistingBlock(q)
        if block then setLabel(block, q) end
      end)
    end
  end
  if #trackerModules == 0 then return false end
  if EventRegistry and EventRegistry.RegisterCallback then
    EventRegistry:RegisterCallback("OnQuestBlockHeader.OnEnter", function(_, block, q, inGroup)
      explain(block, q, inGroup)
    end, hoverOwner)
  end
  dbg("hooked the quest tracker (" .. #trackerModules .. " quest sections)")
  return true
end

-- ---------------------------------------------------------------- options

local panel
local function buildPanel()
  panel = CreateFrame("Frame")
  panel.name = "ZoneTrack"
  local controls = {}

  -- The options window gives the page a fixed area, so the content scrolls, and every
  -- row is laid out from measured text: widths follow the page, heights follow the wrap.
  local MARGIN, GAP = 16, 10
  local scroll = CreateFrame("ScrollFrame", nil, panel, "UIPanelScrollFrameTemplate")
  local barWidth = type(scroll.ScrollBar) == "table" and scroll.ScrollBar:GetWidth() or 0
  scroll:SetPoint("TOPLEFT", 0, -4)
  -- The template hangs its scrollbar 6px outside the frame's right edge.
  scroll:SetPoint("BOTTOMRIGHT", -(barWidth + 6 + 4), 4)
  local content = CreateFrame("Frame", nil, scroll)
  content:SetSize(1, 1)
  scroll:SetScrollChild(content)

  -- Scroll cues on an overlay above the rows (the scroll child draws above the scroll
  -- frame's own textures). Not mouse-enabled, so clicks and the wheel reach the rows.
  local edges = CreateFrame("Frame", nil, panel)
  edges:SetAllPoints(scroll)
  edges:SetFrameLevel(scroll:GetFrameLevel() + 10)
  local more = edges:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  more:SetPoint("BOTTOM", edges, "BOTTOM", 0, 2)
  more:SetText("Scroll for more")
  local _, fontSize = more:GetFont()
  local function fade(edge, bottomAlpha, topAlpha)
    local t = edges:CreateTexture(nil, "ARTWORK")
    t:SetPoint(edge .. "LEFT")
    t:SetPoint(edge .. "RIGHT")
    t:SetHeight(math.ceil(fontSize) * 3)
    t:SetColorTexture(1, 1, 1, 1)
    -- VERTICAL: first color = bottom, second = top
    t:SetGradient("VERTICAL", CreateColor(0, 0, 0, bottomAlpha), CreateColor(0, 0, 0, topAlpha))
    return t
  end
  local bottomFade = fade("BOTTOM", 0.9, 0)
  local topFade = fade("TOP", 0, 0.9)
  local function updateEdges()
    local range, at = scroll:GetVerticalScrollRange() or 0, scroll:GetVerticalScroll() or 0
    local below = at < range - 1
    bottomFade:SetShown(below)
    more:SetShown(below)
    topFade:SetShown(at > 1)
    if type(scroll.ScrollBar) == "table" then scroll.ScrollBar:SetShown(range > 1) end
  end
  -- HookScript keeps the template's own handlers.
  scroll:HookScript("OnScrollRangeChanged", updateEdges)
  scroll:HookScript("OnVerticalScroll", updateEdges)

  local rows, prev = {}, nil
  local function newRow(gap)
    local row = CreateFrame("Frame", nil, content)
    if prev then
      row:SetPoint("TOPLEFT", prev, "BOTTOMLEFT", 0, -(gap or GAP))
    else
      row:SetPoint("TOPLEFT", content, "TOPLEFT", 0, -MARGIN)
    end
    row:SetPoint("RIGHT", content, "RIGHT")
    row:SetHeight(1)
    prev = row
    rows[#rows + 1] = row
    return row
  end

  local function layout()
    local total = MARGIN
    for i, row in ipairs(rows) do
      row:SetHeight(math.max(1, row.measure()))
      total = total + row:GetHeight() + (i > 1 and (row.gap or GAP) or 0)
    end
    content:SetHeight(total + MARGIN)
  end
  scroll:SetScript("OnSizeChanged", function(self, w)
    content:SetWidth(w)
    layout()
  end)

  do
    local row = newRow()
    local head = row:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
    head:SetPoint("TOPLEFT", MARGIN, 0)
    head:SetText("ZoneTrack")
    row.measure = function() return head:GetStringHeight() end
  end

  local function heading(text)
    local row = newRow(GAP * 2)
    row.gap = GAP * 2
    local h = row:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    h:SetPoint("TOPLEFT", MARGIN, 0)
    h:SetPoint("RIGHT", row, "RIGHT", -MARGIN, 0)
    h:SetJustifyH("LEFT")
    h:SetText(text)
    row.measure = function() return h:GetStringHeight() end
  end

  local function syncControls()
    for _, c in ipairs(controls) do c.sync() end
  end

  -- parent: a setting this one only applies under; the row is indented one checkbox
  -- width and greyed out while the parent is off.
  local function check(label, desc, get, set, parent)
    local row = newRow()
    local cb = CreateFrame("CheckButton", nil, row, "UICheckButtonTemplate")
    cb:SetPoint("TOPLEFT", MARGIN + (parent and cb:GetWidth() or 0), 0)
    local l = row:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    l:SetPoint("LEFT", cb, "RIGHT", 4, 1)
    l:SetPoint("RIGHT", row, "RIGHT", -MARGIN, 0)
    l:SetJustifyH("LEFT")
    l:SetText(label)
    local d = row:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
    d:SetPoint("TOPLEFT", l, "BOTTOMLEFT", 0, -3)
    d:SetPoint("RIGHT", row, "RIGHT", -MARGIN, 0)
    d:SetJustifyH("LEFT")
    d:SetText(desc)
    row.measure = function()
      local cbH = cb:GetHeight()
      return math.max(cbH, cbH / 2 + l:GetStringHeight() / 2 + 3 + d:GetStringHeight())
    end
    cb:SetScript("OnClick", function(self)
      set(self:GetChecked() and true or false)
      syncControls()
      if updateButton then updateButton() end
      if updateTags then updateTags() end
      schedule()
    end)
    cb.sync = function()
      cb:SetChecked(get())
      local on = not parent or S[parent]
      cb:SetEnabled(on and true or false)
      l:SetFontObject(on and GameFontHighlight or GameFontDisable)
    end
    controls[#controls + 1] = cb
  end
  local function setting(key) return function() return S[key] end, function(v) S[key] = v end end

  check("Enabled",
    "Track the quests with a highlighted area on this zone's map and untrack the rest. " ..
    "Off: ZoneTrack stops changing the tracker and the arrow, and leaves them as they are.",
    setting("enabled"))

  heading("Which quests are tracked")
  check("Keep quests I track by hand",
    "A quest you track yourself stays tracked in every zone (labeled \"pinned\"). " ..
    "Off: it's untracked like the rest once its area isn't on this zone's map.",
    setting("keepPins"))
  check("Track finished quests where you turn them in",
    "A finished quest's area moves to where you hand it in, so it's tracked in that zone like the others. " ..
    "Off: a quest leaves the tracker once it's finished (unless the next setting keeps it).",
    setting("turnIns"))
  check("Track finished quests from every zone",
    "Listed at the bottom (labeled \"turn-in\") so you can see what's waiting to be handed in. " ..
    "Untrack one and it stays untracked.",
    setting("finishedAnywhere"))
  do
    -- (a call in the middle of an argument list only passes its first value)
    local get, set = setting("skipHandOffs")
    check("Skip hand-off quests",
      "Leave out finished quests that are only \"go talk to someone\": no item or spell reward " ..
      "and no objectives besides the talking.",
      get, set, "finishedAnywhere")
  end

  do
    local max = Constants and Constants.QuestWatchConsts and Constants.QuestWatchConsts.MAX_QUEST_WATCHES
    local row = newRow()
    local oh = row:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    oh:SetPoint("TOPLEFT", MARGIN + 4, 0)
    oh:SetPoint("RIGHT", row, "RIGHT", -MARGIN, 0)
    oh:SetJustifyH("LEFT")
    oh:SetText(max and ("When there are more than " .. max .. " quests to track (the tracker's limit), track first:")
      or "When the tracker is full, track first:")
    row.measure = function() return oh:GetStringHeight() end
  end
  local function radio(label, val)
    local row = newRow(2)
    row.gap = 2
    local rb = CreateFrame("CheckButton", nil, row, "UIRadioButtonTemplate")
    rb:SetPoint("TOPLEFT", MARGIN + 8, 0)
    local l = row:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    l:SetPoint("LEFT", rb, "RIGHT", 4, 0)
    l:SetPoint("RIGHT", row, "RIGHT", -MARGIN, 0)
    l:SetJustifyH("LEFT")
    l:SetText(label)
    row.measure = function() return math.max(rb:GetHeight(), l:GetStringHeight()) end
    rb:SetScript("OnClick", function()
      S.nearestFirst = val
      syncControls()
      schedule()
    end)
    rb.sync = function() rb:SetChecked(S.nearestFirst == val) end
    controls[#controls + 1] = rb
  end
  radio("Quests in quest log order", false)
  radio("The nearest quests", true)

  heading("Order and arrow")
  check("Sort the tracker nearest-first",
    "Sorted when you stop moving, when a different quest becomes the nearest, and when you change zones " ..
    "or accept or turn in a quest, so it holds still while you run. In a fight it waits until the fight ends. " ..
    "Finished quests from other zones stay at the bottom.",
    setting("autoSort"))
  check("Point the quest arrow at the nearest quest",
    "Moves as you do. If you point the arrow at a quest yourself, it stays there (labeled \"your pick\") " ..
    "until that quest is finished or a different quest becomes the nearest.",
    function() return S.autoArrow end,
    function(v) S.autoArrow = v; arrowPaused = false; nearestTick() end)
  do
    local get, set = setting("newQuestArrow")
    check("A quest you just accepted keeps the arrow",
      "The game points the arrow at a quest when you accept it. On: it stays there (labeled \"new quest\") " ..
      "until you turn that quest in, so you finish with that quest giver first. Off: the arrow goes to the nearest quest right away.",
      get, set, "autoArrow")
  end

  heading("Showing why")
  check("Label quests in the tracker",
    "A short word left of a quest that isn't there just because its area is on this zone's map: " ..
    "pinned, new or turn-in. The arrow's quest also says why it has the arrow when that isn't simply " ..
    "\"it's the nearest\": your pick, new quest, or auto off.",
    setting("labels"))
  check("Explain quests when you hover them",
    "Hovering a quest's title in the tracker shows why it's tracked, why it has the arrow, and how far away it is.",
    setting("hoverInfo"))

  heading("Other")
  check("Game setting: track quests automatically",
    "Blizzard's own auto-tracking (autoQuestWatch): it tracks a quest when you accept it or make progress on it. " ..
    "ZoneTrack tracks new quests itself, so with ZoneTrack on this only adds back-and-forth: a quest you make " ..
    "progress on in another zone gets tracked by the game, then untracked by ZoneTrack.",
    function() return GetCVar("autoQuestWatch") == "1" end,
    function(v) SetCVar("autoQuestWatch", v and "1" or "0") end)
  check("Show the ZoneTrack button",
    "The spyglass. Left-click: sort the tracker now and point the arrow at the nearest quest (ends a held arrow). " ..
    "Right-click: these settings. Drag: move it.",
    setting("showButton"))
  check("Debug messages in chat",
    "Prints every track, untrack, sort and arrow decision.",
    setting("debug"))

  local function syncAll(how)
    for _, c in ipairs(controls) do c.sync() end
    dbg("options page synced", #controls, "controls (" .. how .. ")")
  end
  panel:SetScript("OnShow", function()
    syncAll("OnShow")
    layout()
    -- Wrapped text reports its final height once it has been drawn at its width.
    C_Timer.After(0, layout)
    updateEdges()
  end)
  -- The Settings window calls this on canvas pages when it shows or refreshes them.
  panel.OnRefresh = function() syncAll("OnRefresh") end

  if Settings and Settings.RegisterCanvasLayoutCategory then
    local cat = Settings.RegisterCanvasLayoutCategory(panel, panel.name)
    Settings.RegisterAddOnCategory(cat)
    openSettings = function() Settings.OpenToCategory(cat:GetID()) end
  elseif InterfaceOptions_AddCategory then
    InterfaceOptions_AddCategory(panel)
    openSettings = function()
      InterfaceOptionsFrame_OpenToCategory(panel)
      InterfaceOptionsFrame_OpenToCategory(panel)
    end
  end
  SLASH_ZONETRACK1 = "/zonetrack"
  SlashCmdList.ZONETRACK = function(msg)
    if openSettings then openSettings() else print("ZoneTrack: no options window API on this client") end
  end
end

-- ---------------------------------------------------------------- events

local f = CreateFrame("Frame")
f:RegisterEvent("ADDON_LOADED")
f:SetScript("OnEvent", function(self, ev, a1, a2)
  if ev == "ADDON_LOADED" then
    if a1 == "Blizzard_ObjectiveTracker" and S then
      if hookTracker() then self:UnregisterEvent("ADDON_LOADED") end
      return
    end
    if a1 ~= ADDON then return end
    local firstRun = ZoneTrackSettings == nil
    ZoneTrackSettings = ZoneTrackSettings or {}
    for k, v in pairs(DEFAULTS) do
      if ZoneTrackSettings[k] == nil then ZoneTrackSettings[k] = v end
    end
    S = ZoneTrackSettings
    ZoneTrackChar = ZoneTrackChar or {}
    ZoneTrackChar.pins = ZoneTrackChar.pins or {}
    ZoneTrackChar.dismissed = ZoneTrackChar.dismissed or {}
    ZoneTrackChar.fresh = ZoneTrackChar.fresh or {}
    C = ZoneTrackChar
    for _, e in ipairs({ "PLAYER_ENTERING_WORLD", "ZONE_CHANGED_NEW_AREA", "ZONE_CHANGED",
        "ZONE_CHANGED_INDOORS", "QUEST_ACCEPTED", "QUEST_REMOVED", "QUEST_LOG_UPDATE",
        "QUEST_POI_UPDATE", "QUEST_WATCH_LIST_CHANGED", "SUPER_TRACKING_CHANGED",
        "PLAYER_STARTED_MOVING", "PLAYER_STOPPED_MOVING", "PLAYER_REGEN_ENABLED",
        "PLAYER_INSIDE_QUEST_BLOB_STATE_CHANGED", "PLAYER_MOUNT_DISPLAY_CHANGED",
        "QUEST_WATCH_UPDATE", "PLAYER_CONTROL_GAINED", "QUEST_TURNED_IN", "UPDATE_SHAPESHIFT_FORM" }) do
      self:RegisterEvent(e)
    end
    buildPanel()
    buildButton()
    if hookTracker() then self:UnregisterEvent("ADDON_LOADED") end
    if firstRun then
      print("|cff66ccffZoneTrack|r tracks the quests with a highlighted area on your current zone's map, " ..
        "plus finished quests waiting to be turned in, and untracks the rest. Quests you track by hand " ..
        "from now on stay tracked everywhere. Settings: /zonetrack or right-click the spyglass button.")
    end
    -- Blizzard's tracker re-sorts the watch list on zone/map changes; put our order back.
    hooksecurefunc(C_QuestLog, "SortQuestWatches", function()
      if S.enabled then
        sortWanted = true
        schedule()
      end
    end)
    return
  end

  if ev == "QUEST_WATCH_LIST_CHANGED" then
    if onWatchChanged(a1) then return end
  elseif ev == "SUPER_TRACKING_CHANGED" then
    onSuperTrackChanged()
    return
  elseif ev == "QUEST_WATCH_UPDATE" then
    -- Objective progress; Blizzard may auto-track the quest because of it.
    if a1 then autoMark[a1] = true end
  elseif ev == "PLAYER_CONTROL_GAINED" then
    -- Landed from a flight path (refresh skips while on one).
  elseif ev == "PLAYER_INSIDE_QUEST_BLOB_STATE_CHANGED" then
    if S.debug then
      local insideNow = {}
      for _, q in ipairs(watchList()) do
        if isInside(q) then insideNow[#insideNow + 1] = tostring(q) end
      end
      dbg((a2 and "entered" or "left") .. " area of", title(a1),
          "| watched:", tostring(isWatched(a1)),
          "| IsInsideQuestBlob now true for:", #insideNow > 0 and table.concat(insideNow, ",") or "none")
    end
    nearestTick()
    if moving then return end
  elseif ev == "PLAYER_STARTED_MOVING" then
    moving = true
    dbg("started moving")
    nearestTick()
    return
  elseif ev == "PLAYER_MOUNT_DISPLAY_CHANGED" or ev == "UPDATE_SHAPESHIFT_FORM" then
    -- Speed changed (mount, travel form) without a new "started moving"; re-time the next check.
    nearestTick()
    return
  elseif ev == "PLAYER_STOPPED_MOVING" then
    -- Stopped: the list holds still now, so this is when it gets sorted. Sort first, then
    -- the arrow, so the arrow's quest is already in place (re-tracking it clears the arrow).
    moving = false
    dbg("stopped moving")
    sortList()
    nearestTick(false, true)
    return
  elseif ev == "PLAYER_REGEN_ENABLED" then
    nearestTick()
    if not afterCombat then return end
    afterCombat = false
  elseif ev == "QUEST_ACCEPTED" then
    sortWanted = true
    poiSortPending = true
    local q = a2 or a1
    if q then
      autoMark[q] = true
      acceptedNow[q] = true
      C.fresh[q] = true
    end
  elseif ev == "QUEST_POI_UPDATE" then
    -- A new quest's map position may arrive after the accept; sort once more when it does.
    if poiSortPending then
      poiSortPending = false
      sortWanted = true
    end
  elseif ev == "QUEST_TURNED_IN" then
    if a1 then
      gone[a1] = true
      autoMark[a1] = true
    end
  elseif ev == "QUEST_REMOVED" then
    sortWanted = true
    if a1 then
      gone[a1] = nil
      autoMark[a1] = true
      C.pins[a1] = nil
      C.fresh[a1] = nil
      C.dismissed[a1] = nil
      suppressed[a1] = nil
      notHandOff[a1] = nil
    end
  end
  schedule()
end)

