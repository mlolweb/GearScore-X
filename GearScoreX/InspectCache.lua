-------------------------------------------------------------------------------
-- GearScoreX — InspectCache.lua
-- GUID cache + TTL, FIFO NotifyInspect queue, warm-up, INSPECT_TALENT_READY / poll, live tip refresh.
-------------------------------------------------------------------------------

local GSX = GearScoreX or {}
GearScoreX = GSX

-- Locked knobs
GSX.CACHE_TTL = 5 * 60
-- Warm-up: keep tiny — mouseover/Inspect are the hot paths (resilience tip-scan is costly).
GSX.NEARBY_MAX = 1
GSX.NEARBY_RESCAN = 12
GSX.QUEUE_CAP = 10
GSX.RETRY_BACKOFF_MIN = 5
GSX.RETRY_BACKOFF_MAX = 10
GSX.INSPECT_POLL_TRIES = 8
GSX.INSPECT_TIMEOUT = 2.5
-- Live mouseover tip: rescore / hidden slot sweep / re-NotifyInspect rates (seconds).
GSX.TIP_RESCORE_INTERVAL = 0.25
GSX.TIP_CAPTURE_INTERVAL = 1.0
GSX.REINSPECT_INTERVAL = 1.0
GSX.INSPECT_REPLY_TIMEOUT = 2.0
-- Bump when slot/tooltip item resolution changes (invalidates prior GUID scores).
GSX.SCORING_REVISION = 21

-- Loading placeholder on tooltips / overlays
GSX.LOADING_TEXT = "..."
GSX.OOR_TEXT = "...out of range"

local cache = {}      -- [guid] = { gs, ilvl, time, measuredAt, receivedAt, expiresAt, status, name }
local queue = {}      -- priority-ordered FIFO of { guid, unit, priority, failCount }
local inFlight = nil  -- { guid, unit, started, pollTries, epoch, priority, preemptInspect, restoreUnit, restoreGuid }
local observe = nil   -- { guid, unit, started, pollTries, epoch } — Blizzard Inspect UI, no NotifyInspect
local flightEpoch = 0 -- bumped when abandoning so late READY/poll is ignored
local listeners = {}
local nearbyElapsed = 0
local processElapsed = 0
-- True only while we call NotifyInspect for mouseover preempt (skip Inspect UI hooks).
local suppressInspectNotifyHook = false
-- After mouseover preempt, re-NotifyInspect this unit so Inspect gear comes back.
local pendingInspectRestore = nil -- { unit, guid }

-- While Inspect is open, mouseover of another player is priority 1 (preempt + restore).
local PRIORITY_MOUSEOVER = 100
local PRIORITY_INSPECT = 80
local PRIORITY_GROUP = 40
local PRIORITY_NEARBY = 20

-- Hot-path locals
local GetTime = GetTime
local UnitExists = UnitExists
local UnitGUID = UnitGUID

-- Canonical cache key: 0x + uppercase hex. Mock tokens that are not GUIDs pass through.
function GSX.NormGuid(guid)
	if type(guid) ~= "string" or guid == "" then
		return nil
	end
	local hex = string.match(guid, "^0[xX]([0-9A-Fa-f]+)$")
	if hex then
		if #hex > 16 then
			return nil
		end
		return "0x" .. string.upper(hex)
	end
	return guid
end

local function unitGuid(unit)
	return GSX.NormGuid(UnitGUID(unit))
end
local UnitIsPlayer = UnitIsPlayer
local UnitIsUnit = UnitIsUnit
local UnitName = UnitName
local UnitIsFriend = UnitIsFriend
local UnitFactionGroup = UnitFactionGroup
local GetInventoryItemLink = GetInventoryItemLink
local CanInspect = CanInspect
local CheckInteractDistance = CheckInteractDistance
local NotifyInspect = NotifyInspect
local GetNumRaidMembers = GetNumRaidMembers
local GetNumPartyMembers = GetNumPartyMembers
local InCombatLockdown = InCombatLockdown
local tinsert = tinsert
local tremove = tremove

local RESOLVE_TOKENS = { "mouseover", "target", "focus", "inspect" }

-- Cross-faction / hostile players cannot be inspected; tip shows N/A (not OOR).
function GSX.IsEnemyOrOppositeFaction(unit)
	if not unit or not UnitExists(unit) or not UnitIsPlayer(unit) then
		return false
	end
	if UnitIsUnit(unit, "player") then
		return false
	end
	if not UnitIsFriend("player", unit) then
		return true
	end
	local mine = UnitFactionGroup("player")
	local theirs = UnitFactionGroup(unit)
	if mine and theirs and mine ~= theirs then
		return true
	end
	return false
end

function GSX.GetLoadingDisplay()
	return GSX.LOADING_TEXT
end

-- CharacterUI NotifyInspect hook: ignore our mouseover-preempt notifies.
function GSX.IsOwnNotifyInspect()
	return suppressInspectNotifyHook and true or false
end

local function isInspectUIOpen()
	return InspectFrame and InspectFrame:IsShown()
end

-- 3.3.5a: another player's links are visible-item (transmog) links until the
-- INSPECT_TALENT_READY reply for that GUID lands. Track who owns the inspect buffer.
local notifyGuid, notifyAt, notifyReplied = nil, 0, true
local dataGuid = nil

local function noteNotify(unit)
	local guid = unit and unitGuid(unit)
	notifyGuid = guid
	notifyAt = GetTime()
	notifyReplied = false
	if dataGuid ~= guid then
		dataGuid = nil
	end
end

-- Real (inspect-reply) gear is readable for this unit/GUID.
local function trustedGuid(unit, guid)
	if unit and UnitIsUnit(unit, "player") then
		return true
	end
	return guid ~= nil and guid == dataGuid
end

function GSX.HasInspectData(unit)
	if not unit or not UnitExists(unit) then
		return false
	end
	return trustedGuid(unit, unitGuid(unit))
end

local function callNotifyInspect(unit)
	noteNotify(unit)
	suppressInspectNotifyHook = true
	NotifyInspect(unit)
	suppressInspectNotifyHook = false
end

local function queueInspectRestore(unit, guid)
	if not unit or not guid then
		return
	end
	pendingInspectRestore = { unit = unit, guid = guid }
end

-- Forward locals used by mouseover-preempt restore / inspect swap (assigned below).
local scoreUnitToCache
local beginObserve
local restoreInspectBuffer
local finishFlightCleanup
local yieldBufferToInspectUnit
local inspectSlotTipOpen

local function unitHasGear(unit)
	if not unit or not UnitExists(unit) then
		return false
	end
	for i = 1, 18 do
		if i ~= 4 and GetInventoryItemLink(unit, i) then
			return true
		end
	end
	return false
end

-- True when equipped slots have inventory links present (cheap; no mog resolve per slot).
-- Real-item upgrade happens via GetSlotScoreLink + one deferred tip confirm.
local function inspectCoverageSettled(unit)
	if not GSX.CountInspectSlotCoverage then
		return unitHasGear(unit), 0, 0
	end
	local linked, equipped = GSX.CountInspectSlotCoverage(unit)
	if equipped <= 0 then
		return false, linked, equipped
	end
	-- Require links for all textured slots, or at least a solid majority once gear started.
	if linked >= equipped then
		return true, linked, equipped
	end
	if equipped >= 8 and linked >= (equipped - 1) then
		return true, linked, equipped
	end
	return false, linked, equipped
end

function GSX.RegisterCacheListener(fn)
	tinsert(listeners, fn)
end

local function notifyListeners(guid, entry)
	for i = 1, #listeners do
		pcall(listeners[i], guid, entry)
	end
end

local function now()
	return GetTime()
end

-- GearScore 0 is not a score. Combat NotifyInspect / empty gear often sums to 0.
local function isDisplayedScore(gs)
	return type(gs) == "number" and gs > 0
end

GSX.IsDisplayedScore = isDisplayedScore

local function scoreAge(entry)
	if not entry then
		return GSX.CACHE_TTL
	end
	local t = now()
	if entry.measuredAt then
		local age = t - entry.measuredAt
		if age < 0 then
			age = 0
		end
		return age
	end
	return t - (entry.time or 0)
end

local function isCacheFresh(entry)
	if not entry or entry.status ~= "ready" then
		return false
	end
	if entry.expiresAt then
		return now() < entry.expiresAt
	end
	return (now() - (entry.time or 0)) < GSX.CACHE_TTL
end

local function stampFreshness(entry, age)
	local t = now()
	age = tonumber(age) or 0
	if age < 0 then
		age = 0
	end
	local ttl = GSX.CACHE_TTL or 300
	if age > ttl then
		age = ttl
	end
	entry.measuredAt = t - age
	entry.receivedAt = t
	entry.expiresAt = t + (ttl - age)
	entry.time = t
end

GSX.ScoreAge = scoreAge
GSX.IsCacheFresh = isCacheFresh

-- A ready entry whose GearScore is 0 must not be treated as a cached score.
local function purgeZeroScore(guid)
	local entry = guid and cache[guid]
	if entry and entry.status == "ready" and not isDisplayedScore(entry.gs) then
		cache[guid] = nil
		return true
	end
	return false
end

function GSX.GetCached(guid)
	guid = GSX.NormGuid(guid)
	if not guid then
		return nil
	end
	if purgeZeroScore(guid) then
		return nil
	end
	local entry = cache[guid]
	if entry and entry.status == "ready" and isCacheFresh(entry) then
		-- Drop pre-transmog / inverted-resolution / unknown-origin scores.
		if not entry.scoredRealItems or entry.scoringRevision ~= GSX.SCORING_REVISION then
			cache[guid] = nil
			return nil
		end
		if not isDisplayedScore(entry.gs) then
			cache[guid] = nil
			return nil
		end
		return entry
	end
	return nil
end

-- Ready cache hit by character name (no unit/GUID required). Returns entry, guid.
local function bareName(name)
	if type(name) ~= "string" or name == "" then
		return nil
	end
	local short = string.match(name, "^([^%-]+)")
	if not short or short == "" then
		return nil
	end
	return string.lower(short)
end

function GSX.GetCachedByName(name)
	local needle = bareName(name)
	if not needle then
		return nil, nil
	end
	for guid, entry in pairs(cache) do
		if entry and bareName(entry.name) == needle then
			local fresh = GSX.GetCached(guid)
			if fresh then
				return fresh, guid
			end
			-- Same rules as display cache: ready real-item score even if TTL lapsed.
			-- GearScore 0 is not a score (purged above, checked again for the local ref).
			if entry.status == "ready" and isDisplayedScore(entry.gs) and entry.scoredRealItems
				and entry.scoringRevision == GSX.SCORING_REVISION then
				return entry, guid
			end
		end
	end
	return nil, nil
end

function GSX.InvalidateGuid(guid)
	guid = GSX.NormGuid(guid)
	if guid then
		cache[guid] = nil
		if GSX.ClearSlotTipLinks then
			GSX.ClearSlotTipLinks(guid)
		end
	end
end

function GSX.InvalidatePlayer()
	local guid = unitGuid("player")
	if guid then
		cache[guid] = nil
		if GSX.ClearSlotTipLinks then
			GSX.ClearSlotTipLinks(guid)
		end
	end
end

function GSX.FlushAllCache()
	for guid in pairs(cache) do
		cache[guid] = nil
		if GSX.ClearSlotTipLinks then
			GSX.ClearSlotTipLinks(guid)
		end
	end
end

-- One hidden pass + optional spaced follow-up (not a per-tick loop).
local pendingSlotCapture = nil -- { unit, guid, at, tries, maxTries, prevGs, prevIlvl }
-- First→second tip/GS update (~0.1s).
local CONFIRM_FOLLOWUP = 0.1
local RETRY_SPACING = 0.1
local RETRY_MAX = 3
local INSPECT_FOLLOWUP = 0.1
-- Inspect open: wait for inv-link coverage without SetInventoryItem; poll modestly (FPS).
local INSPECT_LINK_POLL = 0.08
local INSPECT_LINK_WAIT_MAX = 1.25
local INSPECT_STABLE_POLLS = 2
-- After settle, one deferred tip-cache confirm (SetInventoryItem once tips are already live).
local INSPECT_TIP_CONFIRM_DELAY = 0.35
local lastInspectScoreGuid = nil
local lastInspectScoreAt = 0
local observePollElapsed = 0
local pendingInspectTipConfirm = nil -- { unit, guid, at }
local inspectTipConfirmDone = {} -- [guid] = true for this Inspect open
-- Last trusted inspect snapshot. Re-NotifyInspect while the window is open, then
-- repaint / rescore only when this changes (a wiped buffer is not a new snapshot).
local inspectGearBaseline = nil -- { guid, linkSig, texSig, modelSig }
local gearRefreshElapsed = 0
local gearHoverHoldUntil = 0
local linkSigBuf, texSigBuf, modelSigBuf = {}, {}, {}
-- Slots that show on the inspect model. Rings / trinkets / neck do not.
local MODEL_SLOT = {
	[1] = true, [3] = true, [4] = true, [5] = true, [6] = true,
	[7] = true, [8] = true, [9] = true, [10] = true, [15] = true,
	[16] = true, [17] = true, [18] = true, [19] = true,
}

local function refreshOverlaysForGuid(guid)
	if GSX.UpdateInspectOverlay then
		GSX.UpdateInspectOverlay()
	end
	if guid and unitGuid("player") == guid and GSX.UpdateCharacterOverlay then
		GSX.UpdateCharacterOverlay()
	end
end

local function scoreUnitFromSlotTips(unit, guid, forceCapture)
	if forceCapture and GSX.CaptureSlotTipLinks then
		GSX.CaptureSlotTipLinks(unit, true)
	elseif (not (GSX.HasSlotTipLinkCache and GSX.HasSlotTipLinkCache(unit))) and GSX.CaptureSlotTipLinks then
		GSX.CaptureSlotTipLinks(unit, true)
	end
	return scoreUnitToCache(unit, guid)
end

local function scheduleFollowUp(unit, guid, entry, delay, tries, maxTries)
	pendingSlotCapture = {
		unit = unit,
		guid = guid,
		at = now() + (delay or RETRY_SPACING),
		tries = tries or 0,
		maxTries = maxTries or RETRY_MAX,
		prevGs = entry and entry.gs,
		prevIlvl = entry and entry.ilvl,
	}
end

-- ONE hidden slot pass, publish immediately, then one spaced confirmation (not per-tick).
function GSX.ScheduleSlotTipCapture(unit, delay, fresh)
	if GSX.IsRuntimeReady and not GSX.IsRuntimeReady() then
		return
	end
	if not unit or not UnitExists(unit) or not UnitIsPlayer(unit) then
		return
	end
	local guid = unitGuid(unit)
	if not guid then
		return
	end

	if fresh and GSX.CaptureSlotTipLinksFresh then
		GSX.CaptureSlotTipLinksFresh(unit)
	elseif GSX.CaptureSlotTipLinks then
		GSX.CaptureSlotTipLinks(unit, true)
	end

	local entry, zeroRejected = scoreUnitToCache(unit, guid)
	refreshOverlaysForGuid(guid)

	local spacing = delay or CONFIRM_FOLLOWUP
	if spacing < CONFIRM_FOLLOWUP then
		spacing = CONFIRM_FOLLOWUP
	end
	scheduleFollowUp(unit, guid, entry, spacing, 0, RETRY_MAX)
	return entry, zeroRejected
end

-- Background refresh: keep showing current ready cache; replace only if new sum differs.
local function queueCacheRefresh(unit, guid, delay)
	if not guid or not unit then
		return
	end
	if pendingSlotCapture and pendingSlotCapture.guid == guid then
		return
	end
	local entry = cache[guid]
	scheduleFollowUp(unit, guid, entry, delay or INSPECT_FOLLOWUP, 0, 1)
end

local function scheduleInspectTipConfirm(unit, guid)
	if not unit or not guid or not isInspectUIOpen() then
		return
	end
	-- One deferred tip confirm per GUID per Inspect open (avoid reschedule storms / FPS hit).
	if inspectTipConfirmDone[guid] or (pendingInspectTipConfirm and pendingInspectTipConfirm.guid == guid) then
		return
	end
	pendingInspectTipConfirm = {
		unit = unit,
		guid = guid,
		at = now() + INSPECT_TIP_CONFIRM_DELAY,
	}
end

local function pollInspectTipConfirm()
	if not pendingInspectTipConfirm then
		return
	end
	if now() < pendingInspectTipConfirm.at then
		return
	end
	local unit = pendingInspectTipConfirm.unit
	local guid = pendingInspectTipConfirm.guid
	pendingInspectTipConfirm = nil
	if not isInspectUIOpen() then
		return
	end
	if not unit or not UnitExists(unit) or unitGuid(unit) ~= guid then
		return
	end
	inspectTipConfirmDone[guid] = true
	-- Brief deferred capture after links settled — tips already usable; fills tip-cache
	-- with real SetInventoryItem→GetItem links so GS matches hover without manual sweeps.
	if GSX.CaptureSlotTipLinks then
		GSX.CaptureSlotTipLinks(unit, true, true)
	end
	local entry = scoreUnitToCache(unit, guid)
	refreshOverlaysForGuid(guid)
	notifyListeners(guid, entry)
end

local function wipeSigBuf(buf, n)
	for i = n + 1, #buf do
		buf[i] = nil
	end
end

-- linkSig scores GearScore / resilience. texSig is every slot icon. modelSig is the 3D appearance.
-- equipped == 0 means the inspect buffer was cleared and the reply is not in yet.
local function gearFingerprint(unit)
	local linkN, texN, modelN, equipped = 0, 0, 0, 0
	local getTex = rawget(_G, "GetInventoryItemTexture")
	for slot = 1, 19 do
		local link = ""
		if slot <= 18 and slot ~= 4 then
			link = GetInventoryItemLink(unit, slot) or ""
			linkN = linkN + 1
			linkSigBuf[linkN] = link
		end
		local tex = ""
		if type(getTex) == "function" then
			local ok, t = pcall(getTex, unit, slot)
			if ok and t and t ~= "" then
				tex = (type(t) == "string") and t or tostring(t)
			end
		end
		texN = texN + 1
		texSigBuf[texN] = tex
		if MODEL_SLOT[slot] then
			modelN = modelN + 1
			modelSigBuf[modelN] = tex
		end
		if link ~= "" or tex ~= "" then
			equipped = equipped + 1
		end
	end
	wipeSigBuf(linkSigBuf, linkN)
	wipeSigBuf(texSigBuf, texN)
	wipeSigBuf(modelSigBuf, modelN)
	return table.concat(linkSigBuf, "\31"), table.concat(texSigBuf, "\31"), table.concat(modelSigBuf, "\31"), equipped
end

-- Returns linksChanged, texChanged, modelChanged, hadBaseline.
local function gearChangedSinceBaseline(guid, linkSig, texSig, modelSig)
	local baseline = inspectGearBaseline
	if not baseline or baseline.guid ~= guid then
		return true, true, true, false
	end
	return baseline.linkSig ~= linkSig, baseline.texSig ~= texSig, baseline.modelSig ~= modelSig, true
end

local function rememberGearBaseline(guid, linkSig, texSig, modelSig)
	inspectGearBaseline = {
		guid = guid,
		linkSig = linkSig,
		texSig = texSig,
		modelSig = modelSig,
	}
end

local function inspectGearDiffers(unit, guid)
	if not trustedGuid(unit, guid) then
		return false
	end
	local linkSig, texSig, modelSig, equipped = gearFingerprint(unit)
	if equipped <= 0 then
		return false
	end
	local linksChanged, texChanged, modelChanged = gearChangedSinceBaseline(guid, linkSig, texSig, modelSig)
	return linksChanged or texChanged or modelChanged
end

-- Same-gear inspect replies must not drop the tip-cache (resilience / real item links).
-- An empty buffer is the gap after NotifyInspect, not a new snapshot.
local function inspectReplyKeepsTipLinks(guid)
	if not isInspectUIOpen() or not InspectFrame.unit or unitGuid(InspectFrame.unit) ~= guid then
		return false
	end
	local linkSig, _, _, equipped = gearFingerprint(InspectFrame.unit)
	if equipped <= 0 then
		return true
	end
	local baseline = inspectGearBaseline
	if not baseline or baseline.guid ~= guid then
		return false
	end
	return baseline.linkSig == linkSig
end

local function cachedInspectScore(prev)
	return prev and prev.status == "ready" and isDisplayedScore(prev.gs) and prev.scoredRealItems
		and prev.scoringRevision == GSX.SCORING_REVISION
end

local function applyInspectGearVisuals(hadBaseline, linksChanged, texChanged, modelChanged)
	if not hadBaseline or not (linksChanged or texChanged) then
		return
	end
	if GSX.RefreshInspectPaperDoll then
		GSX.RefreshInspectPaperDoll(modelChanged)
	end
end

-- Score via GetSlotScoreLink (tip-cache / non-mog ID+link). No immediate SetInventoryItem.
-- Unchanged gear keeps the cached GearScore and resilience (no second full scan).
local function scoreInspectFromSafeLinks(unit, guid, prev)
	if GSX.PrepareSlotScoreApis then
		GSX.PrepareSlotScoreApis()
	end
	if not trustedGuid(unit, guid) then
		return prev or cache[guid]
	end
	local linkSig, texSig, modelSig, equipped = gearFingerprint(unit)
	-- NotifyInspect clears links until the reply. Keep the previous score and icons.
	if equipped <= 0 then
		return prev or cache[guid]
	end
	local linksChanged, texChanged, modelChanged, hadBaseline = gearChangedSinceBaseline(guid, linkSig, texSig, modelSig)
	if not linksChanged and not texChanged and not modelChanged and cachedInspectScore(prev) then
		-- Reply landed while a slot tip is open: put that tip back (the request clears it).
		-- Icons are unchanged, so the model is left alone.
		if inspectSlotTipOpen and inspectSlotTipOpen() and GSX.RefreshInspectPaperDoll then
			GSX.RefreshInspectPaperDoll(false)
		end
		return prev
	end
	applyInspectGearVisuals(hadBaseline, linksChanged, texChanged, modelChanged)
	-- Icons / appearance only (enchant-free transmog). GearScore and resilience still match.
	if not linksChanged and cachedInspectScore(prev) then
		rememberGearBaseline(guid, linkSig, texSig, modelSig)
		refreshOverlaysForGuid(guid)
		return prev
	end
	-- New items: drop remembered links so the old tip cannot outrank the new inventory link.
	if linksChanged and GSX.ClearSlotTipLinks then
		GSX.ClearSlotTipLinks(guid)
	end
	inspectTipConfirmDone[guid] = nil
	if pendingInspectTipConfirm and pendingInspectTipConfirm.guid == guid then
		pendingInspectTipConfirm = nil
	end
	local scoredAt = now()
	local entry = scoreUnitToCache(unit, guid)
	-- A rejected 0 keeps the previous entry object. Only trust a score written on this pass.
	if cachedInspectScore(entry) and entry.time and entry.time >= scoredAt then
		rememberGearBaseline(guid, linkSig, texSig, modelSig)
	end
	refreshOverlaysForGuid(guid)
	scheduleInspectTipConfirm(unit, guid)
	return entry
end

-- Inspect open / unit swap: never SetInventoryItem (keeps Blizzard slot tips usable).
-- Wait until equipped slots have inv links, then publish; tip confirm upgrades real GS once.
local scoreInspectBusy = false
local function scoreInspectUnitNow(unit)
	if GSX.IsRuntimeReady and not GSX.IsRuntimeReady() then
		return nil
	end
	if not unit or not UnitExists(unit) or not UnitIsPlayer(unit) then
		return nil
	end
	local guid = unitGuid(unit)
	if not guid then
		return nil
	end

	yieldBufferToInspectUnit(unit)

	local prev = cache[guid]
	local settled = inspectCoverageSettled(unit)
	-- Coverage incomplete: leave Blizzard alone; poll until inv links settle (or timeout).
	if not settled then
		beginObserve(unit, guid)
		refreshOverlaysForGuid(guid)
		return prev or cache[guid]
	end

	-- Debounce only after coverage is settled (do not block the link-wait poll).
	-- Must stay unconditional: a failed score never stores a baseline, so a
	-- "gear changed" bypass here calls this function again until the client locks.
	local t = now()
	if lastInspectScoreGuid == guid and (t - lastInspectScoreAt) < 0.08 then
		return cache[guid]
	end
	lastInspectScoreGuid = guid
	lastInspectScoreAt = t

	observe = nil
	return scoreInspectFromSafeLinks(unit, guid, prev)
end

function GSX.ScoreInspectUnit(unit)
	-- UpdateInspectOverlay -> RefreshFromInspectUI calls back in while a score is
	-- still on the stack. A second entry that also fails to publish never returns.
	if scoreInspectBusy then
		local guid = unit and unitGuid(unit)
		return guid and cache[guid] or nil
	end
	scoreInspectBusy = true
	local ok, result = pcall(scoreInspectUnitNow, unit)
	scoreInspectBusy = false
	if not ok then
		error(result, 0)
	end
	return result
end

local function pollPendingSlotCapture()
	if not pendingSlotCapture then
		return
	end
	if now() < pendingSlotCapture.at then
		return
	end
	local unit = pendingSlotCapture.unit
	local guid = pendingSlotCapture.guid
	local tries = pendingSlotCapture.tries or 0
	local maxTries = pendingSlotCapture.maxTries or RETRY_MAX
	local prevGs = pendingSlotCapture.prevGs
	local prevIlvl = pendingSlotCapture.prevIlvl
	pendingSlotCapture = nil

	if not unit or not UnitExists(unit) or unitGuid(unit) ~= guid then
		return
	end

	-- While Inspect is open, never SetInventoryItem (CaptureSlotTipLinks is also gated).
	-- Inv-link rescore only so Blizzard slot tips stay usable.
	if not isInspectUIOpen() and GSX.CaptureSlotTipLinks then
		GSX.CaptureSlotTipLinks(unit, true)
	end
	local entry = scoreUnitToCache(unit, guid)
	local gs = entry and entry.gs
	local ilvl = entry and entry.ilvl
	local changed = entry and entry.status == "ready"
		and ((gs or 0) ~= (prevGs or 0) or (ilvl or 0) ~= (prevIlvl or 0))

	if changed then
		refreshOverlaysForGuid(guid)
		notifyListeners(guid, entry)
	else
		refreshOverlaysForGuid(guid)
	end

	-- Inspect path uses maxTries=1 (one follow-up only). General path may confirm once more if still moving.
	if (not changed) or (tries + 1 >= maxTries) then
		return
	end
	scheduleFollowUp(unit, guid, entry, RETRY_SPACING, tries + 1, maxTries)
end

local function rescoreIfAggregateMismatch(unit, guid, entry)
	if not entry or entry.status ~= "ready" or not unit or not UnitExists(unit) then
		return entry
	end
	if not trustedGuid(unit, guid) then
		return entry
	end
	if not (GSX.HasSlotTipLinkCache and GSX.HasSlotTipLinkCache(unit)) then
		return entry
	end
	local freshGs, freshIlvl = GSX.GetScore(UnitName(unit) or entry.name, unit)
	if freshGs == nil then
		return entry
	end
	-- Empty combat inspect sums to 0. Keep a real cached score; do not wipe it.
	if not isDisplayedScore(freshGs) then
		if isDisplayedScore(entry.gs) then
			return entry
		end
		if entry.status == "ready" then
			cache[guid] = nil
		end
		return nil
	end
	if freshGs == entry.gs and (freshIlvl or 0) == (entry.ilvl or 0) then
		return entry
	end
	cache[guid] = nil
	return scoreUnitToCache(unit, guid)
end

function GSX.RescoreIfAggregateMismatch(unit)
	local guid = unit and unitGuid(unit)
	if not guid then
		return nil
	end
	local entry = rescoreIfAggregateMismatch(unit, guid, cache[guid])
	if entry then
		refreshOverlaysForGuid(guid)
	end
	return entry
end

-- Re-score from tip-cache / safe links. Captures tips when Inspect is not open.
-- Used by the 2s mouseover tip refresh (transmog-safe second pass).
function GSX.RescoreUnitFromLinks(unit)
	if GSX.IsRuntimeReady and not GSX.IsRuntimeReady() then
		return nil
	end
	if not unit or not UnitExists(unit) or not UnitIsPlayer(unit) then
		return nil
	end
	local guid = unitGuid(unit)
	if not guid then
		return nil
	end
	if GSX.PrepareSlotScoreApis then
		GSX.PrepareSlotScoreApis()
	end
	if not isInspectUIOpen() and GSX.CaptureSlotTipLinks then
		GSX.CaptureSlotTipLinks(unit, true, false)
	end
	local entry = scoreUnitToCache(unit, guid)
	refreshOverlaysForGuid(guid)
	return entry
end

local function findQueueIndex(guid)
	for i = 1, #queue do
		if queue[i].guid == guid then
			return i
		end
	end
	return nil
end

local function isActivelyPending(guid)
	if inFlight and inFlight.guid == guid then
		return true
	end
	if observe and observe.guid == guid then
		return true
	end
	if findQueueIndex(guid) then
		return true
	end
	return false
end

local function trimQueue()
	while #queue > GSX.QUEUE_CAP do
		-- drop lowest priority from the back half
		local dropIndex = #queue
		local lowest = queue[dropIndex].priority or 0
		for i = 2, #queue do
			if (queue[i].priority or 0) < lowest and (queue[i].priority or 0) < PRIORITY_MOUSEOVER then
				lowest = queue[i].priority or 0
				dropIndex = i
			end
		end
		tremove(queue, dropIndex)
	end
end

function GSX.EnqueueInspect(unit, priority)
	if not unit or not UnitExists(unit) or not UnitIsPlayer(unit) then
		return false
	end
	if UnitIsUnit(unit, "player") then
		return false
	end
	if GSX.IsEnemyOrOppositeFaction(unit) then
		return false
	end
	local guid = unitGuid(unit)
	if not guid then
		return false
	end
	if GSX.GetCached(guid) then
		return false
	end
	local entry = cache[guid]
	if entry and entry.status == "loading" and inFlight and inFlight.guid == guid then
		return false
	end
	if entry and entry.nextRetry and entry.nextRetry > now() then
		return false
	end

	priority = priority or PRIORITY_NEARBY
	local idx = findQueueIndex(guid)
	if idx then
		if priority > (queue[idx].priority or 0) then
			queue[idx].priority = priority
			queue[idx].unit = unit
			local item = tremove(queue, idx)
			-- higher priority → closer to front (after any higher items)
			local insertAt = 1
			for i = 1, #queue do
				if (queue[i].priority or 0) >= priority then
					insertAt = i + 1
				else
					break
				end
			end
			tinsert(queue, insertAt, item)
		else
			queue[idx].unit = unit
		end
		return true
	end

	local item = {
		guid = guid,
		unit = unit,
		priority = priority,
		failCount = 0,
		name = UnitName(unit),
	}
	local insertAt = 1
	for i = 1, #queue do
		if (queue[i].priority or 0) >= priority then
			insertAt = i + 1
		else
			break
		end
	end
	tinsert(queue, insertAt, item)
	trimQueue()

	if not cache[guid] or cache[guid].status ~= "ready" then
		cache[guid] = cache[guid] or {}
		cache[guid].status = "loading"
		cache[guid].name = item.name
	end
	return true
end

local function resolveUnitToken(guid, preferred)
	if preferred and UnitExists(preferred) and unitGuid(preferred) == guid then
		return preferred
	end
	for i = 1, #RESOLVE_TOKENS do
		local token = RESOLVE_TOKENS[i]
		if UnitExists(token) and unitGuid(token) == guid then
			return token
		end
	end
	local nRaid = GetNumRaidMembers and GetNumRaidMembers() or 0
	if nRaid > 0 then
		for i = 1, nRaid do
			local u = "raid" .. i
			if UnitExists(u) and unitGuid(u) == guid then
				return u
			end
		end
	else
		local nParty = GetNumPartyMembers and GetNumPartyMembers() or 0
		for i = 1, nParty do
			local u = "party" .. i
			if UnitExists(u) and unitGuid(u) == guid then
				return u
			end
		end
	end
	return nil
end

local function canInspectUnit(unit)
	if not unit or not UnitExists(unit) or not UnitIsPlayer(unit) then
		return false
	end
	if UnitIsUnit(unit, "player") then
		return true
	end
	if not CanInspect(unit) then
		return false
	end
	-- Inspect distance (~28y). CheckInteractDistance index 1 = inspect.
	if CheckInteractDistance and not CheckInteractDistance(unit, 1) then
		return false
	end
	return true
end

-- Ready score for tooltip display (TTL GetCached, else still-ready GUID entry).
local function getDisplayCache(guid)
	guid = GSX.NormGuid(guid)
	local cached = GSX.GetCached(guid)
	if cached then
		return cached
	end
	if purgeZeroScore(guid) then
		return nil
	end
	local entry = guid and cache[guid]
	if entry and entry.status == "ready" and isDisplayedScore(entry.gs) and entry.scoredRealItems
		and entry.scoringRevision == GSX.SCORING_REVISION then
		return entry
	end
	return nil
end

local function unixNow()
	if type(time) ~= "function" then
		return nil
	end
	return time()
end

local function clocksComparable(stamp)
	local nowStamp = unixNow()
	if not nowStamp or not stamp then
		return false
	end
	local delta = nowStamp - stamp
	if delta < 0 then
		delta = -delta
	end
	return delta <= 86400
end

-- Channel scores merge by remaining measurement age. Wall-clock stamps are kept
-- only when the two clocks look comparable, and never override a fresher local row.
function GSX.MergeRemoteScore(guid, name, gs, ilvl, resilience, unixTime, zoneKey, age)
	guid = GSX.NormGuid(guid)
	if type(guid) ~= "string" or not string.match(guid, "^0x[0-9A-Fa-f]+$") then
		return false
	end
	if type(name) ~= "string" or name == "" then
		return false
	end
	if not isDisplayedScore(gs) then
		return false
	end
	gs = math.floor(gs)
	ilvl = math.floor(tonumber(ilvl) or -1)
	resilience = math.floor(tonumber(resilience) or -1)
	unixTime = tonumber(unixTime)
	if ilvl < 0 or resilience < 0 then
		return false
	end
	local ttl = GSX.CACHE_TTL or 300
	age = tonumber(age)
	if not age then
		if unixTime and clocksComparable(unixTime) then
			age = (unixNow() or unixTime) - unixTime
		else
			age = 0
		end
	end
	if age < 0 then
		age = 0
	end
	if age > ttl then
		return false
	end
	local entry = cache[guid]
	if entry and entry.status == "ready" and isDisplayedScore(entry.gs) and entry.scoredRealItems
		and entry.scoringRevision == GSX.SCORING_REVISION and isCacheFresh(entry) then
		local localAge = scoreAge(entry)
		if age > localAge then
			return false
		end
		if age == localAge then
			if not (unixTime and clocksComparable(unixTime) and unixTime > (tonumber(entry.unix) or 0)) then
				return false
			end
		end
	end
	if not entry then
		entry = {}
		cache[guid] = entry
	end
	entry.gs = gs
	entry.ilvl = ilvl
	entry.resilience = resilience
	stampFreshness(entry, age)
	if unixTime and unixTime > 0 then
		entry.unix = unixTime
	elseif unixNow() then
		entry.unix = unixNow() - age
	end
	entry.status = "ready"
	entry.name = name
	entry.reason = nil
	entry.nextRetry = nil
	entry.scoredRealItems = true
	entry.scoringRevision = GSX.SCORING_REVISION
	entry.origin = "channel"
	if type(zoneKey) == "string" and zoneKey ~= "" then
		entry.zone = zoneKey
	end
	notifyListeners(guid, entry)
	if GSX.CancelRemoteScoreRequest then
		GSX.CancelRemoteScoreRequest(guid)
	end
	return true
end

-- Local scores written before the zone key existed get this zone once it is known.
-- A row that already has a zone is left alone.
function GSX.TagUntaggedLocalScores(zoneKey)
	if type(zoneKey) ~= "string" or zoneKey == "" then
		return
	end
	for _, entry in pairs(cache) do
		if entry and entry.origin == "local" and (type(entry.zone) ~= "string" or entry.zone == "") then
			entry.zone = zoneKey
		end
	end
end

-- Fresh ready scores tagged with this zone. Used for the 15s pulse and zone replies.
-- localOnly: only scores this client measured. Zone replies pass false so a score
-- whose measurer left can still be answered from a channel row.
function GSX.CollectZoneScores(zoneKey, localOnly)
	if type(zoneKey) ~= "string" or zoneKey == "" then
		return nil
	end
	local list = {}
	local ttl = GSX.CACHE_TTL or 300
	local t = now()
	for guid, entry in pairs(cache) do
		local unix = entry and tonumber(entry.unix)
		if (not unix or unix <= 0) and unixNow() then
			unix = unixNow() - math.floor(scoreAge(entry))
		end
		if unix and unix > 0 and entry.zone == zoneKey and entry.status == "ready"
			and isDisplayedScore(entry.gs) and entry.scoredRealItems
			and entry.scoringRevision == GSX.SCORING_REVISION
			and type(entry.name) == "string" and entry.name ~= "?"
			and type(guid) == "string" and string.match(guid, "^0x[0-9A-Fa-f]+$")
			and isCacheFresh(entry)
			and (not localOnly or entry.origin == "local") then
			list[#list + 1] = {
				guid = guid,
				name = entry.name,
				gs = math.floor(entry.gs),
				ilvl = math.floor(entry.ilvl or 0),
				res = math.floor(entry.resilience or 0),
				unix = unix,
				age = math.floor(scoreAge(entry)),
				seen = entry.receivedAt or entry.time or 0,
			}
		end
	end
	return list
end

-- Returns entry, zeroRejected.
-- zeroRejected: computed GearScore was 0 (or less). Nothing was written.
-- A previous non-zero ready score is kept and returned instead.
scoreUnitToCache = function(unit, guid)
	-- No inspect reply for this GUID yet: links are transmog/visible items. Never cache them.
	if not trustedGuid(unit, guid) then
		local prev = cache[guid]
		if prev and prev.status == "ready" and isDisplayedScore(prev.gs) and prev.scoredRealItems
			and prev.scoringRevision == GSX.SCORING_REVISION then
			return prev
		end
		return nil
	end
	guid = GSX.NormGuid(guid) or guid
	local name = UnitName(unit) or (cache[guid] and cache[guid].name) or "?"
	local gs, ilvl, resilience = GSX.GetScore(name, unit)
	if gs == nil then
		return nil
	end
	if not isDisplayedScore(gs) then
		local prev = cache[guid]
		-- startInspect flips status to loading but leaves the previous gs in place.
		if prev and isDisplayedScore(prev.gs) and prev.scoredRealItems
			and prev.scoringRevision == GSX.SCORING_REVISION then
			if prev.status ~= "ready" then
				prev.status = "ready"
				prev.reason = nil
				prev.nextRetry = nil
				notifyListeners(guid, prev)
			end
			return prev
		end
		-- Drop a stored 0. Keep a loading / oor placeholder so the tip stays on "..." / OOR.
		if prev then
			prev.gs = nil
			prev.ilvl = nil
			prev.scoredRealItems = nil
			prev.scoringRevision = nil
			if prev.status == "ready" then
				prev.status = nil
				prev.reason = nil
			end
		end
		return nil, true
	end
	local entry = cache[guid]
	local prevGs = entry and entry.gs
	local prevRes = entry and entry.resilience
	local prevOrigin = entry and entry.origin
	if not entry then
		entry = {}
		cache[guid] = entry
	end
	entry.gs = gs
	entry.ilvl = ilvl or 0
	entry.resilience = resilience or 0
	stampFreshness(entry, 0)
	entry.status = "ready"
	entry.name = name
	entry.reason = nil
	entry.nextRetry = nil
	entry.scoredRealItems = true
	entry.scoringRevision = GSX.SCORING_REVISION
	entry.origin = "local"
	if GSX.GetSyncZoneKey then
		local zoneKey = GSX.GetSyncZoneKey()
		if zoneKey then
			entry.zone = zoneKey
		end
	end
	local stamp = unixNow()
	local prevUnix = tonumber(entry.unix)
	if stamp and prevUnix and prevUnix >= stamp and clocksComparable(prevUnix) then
		stamp = prevUnix + 1
	end
	entry.unix = stamp
	notifyListeners(guid, entry)
	if GSX.NoteLocalScore then
		local changed = prevOrigin ~= "local" or prevGs ~= entry.gs or (prevRes or 0) ~= (entry.resilience or 0)
		GSX.NoteLocalScore(guid, changed)
	end
	return entry
end

local function failInspect(guid, reason)
	local entry = cache[guid] or {}
	entry.status = "failed"
	entry.reason = reason
	entry.time = now()
	local backoff = GSX.RETRY_BACKOFF_MIN + (math.random() * (GSX.RETRY_BACKOFF_MAX - GSX.RETRY_BACKOFF_MIN))
	entry.nextRetry = now() + backoff
	cache[guid] = entry
	notifyListeners(guid, entry)
end

local function clearInFlight()
	inFlight = nil
end

local function insertByPriority(item)
	local priority = item.priority or PRIORITY_NEARBY
	local insertAt = 1
	for i = 1, #queue do
		if (queue[i].priority or 0) >= priority then
			insertAt = i + 1
		else
			break
		end
	end
	tinsert(queue, insertAt, item)
end

-- Best-effort cancel: 3.3.5 has no reliable CancelInspect. Clear our slot and
-- ignore late READY/poll for this epoch; optionally requeue the abandoned unit.
local function abandonInFlight(requeue)
	if not inFlight then
		return nil
	end
	local abandoned = inFlight
	flightEpoch = flightEpoch + 1
	inFlight = nil
	if requeue and abandoned.guid then
		local idx = findQueueIndex(abandoned.guid)
		if not idx and not GSX.GetCached(abandoned.guid) then
			-- Keep mouseover priority so the tip can resume after Inspect UI closes.
			local prio = abandoned.priority or PRIORITY_NEARBY
			insertByPriority({
				guid = abandoned.guid,
				unit = abandoned.unit,
				priority = prio,
				failCount = abandoned.failCount or 0,
				name = abandoned.name,
			})
		end
	end
	-- If we stole the Inspect buffer, schedule restore so the frame is not left empty.
	if abandoned.preemptInspect then
		finishFlightCleanup(true, abandoned.restoreUnit, abandoned.restoreGuid)
	end
	return abandoned
end

finishFlightCleanup = function(preemptInspect, restoreUnit, restoreGuid)
	if not preemptInspect then
		return
	end
	if not isInspectUIOpen() then
		return
	end
	local unit = InspectFrame.unit or restoreUnit
	local guid = (unit and unitGuid(unit)) or restoreGuid
	if unit and guid then
		queueInspectRestore(unit, guid)
	end
end

local function finishInFlightSuccess(unit, guid, epoch)
	if not inFlight or inFlight.guid ~= guid or inFlight.epoch ~= epoch then
		return
	end
	local preempt = inFlight.preemptInspect
	local restoreUnit = inFlight.restoreUnit
	local restoreGuid = inFlight.restoreGuid
	local entry, zeroRejected
	if preempt then
		-- Mouseover during Inspect: score from inv links only (no SetInventoryItem), then restore.
		entry, zeroRejected = scoreUnitToCache(unit, guid)
	elseif GSX.ScheduleSlotTipCapture then
		local scored, rejected = GSX.ScheduleSlotTipCapture(unit, CONFIRM_FOLLOWUP, true)
		zeroRejected = rejected
		if scored and scored.status == "ready" and isDisplayedScore(scored.gs) then
			entry = scored
		else
			local cached = cache[guid]
			local placeholder = cached and (cached.status == "loading" or cached.status == "oor")
			if cached and cached.status == "ready" and isDisplayedScore(cached.gs) then
				entry = cached
			elseif zeroRejected or placeholder then
				-- 0 is not a score, and a loading/oor tip must not become "N/A".
				entry = nil
				zeroRejected = true
			end
		end
	else
		entry, zeroRejected = scoreUnitFromSlotTips(unit, guid, true)
	end
	clearInFlight()
	-- A 0 sum is not cached. Leave loading / empty so the tip stays on "..." / OOR, not "N/A".
	if not entry and not zeroRejected then
		failInspect(guid, "score")
	end
	-- Restore Inspect unit after mouseover preempt (slot tips come back with buffer).
	finishFlightCleanup(preempt, restoreUnit, restoreGuid)
end

local function endInFlightFailed(guid, reason, epoch)
	if not inFlight or inFlight.epoch ~= epoch then
		return
	end
	local preempt = inFlight.preemptInspect
	local restoreUnit = inFlight.restoreUnit
	local restoreGuid = inFlight.restoreGuid
	failInspect(guid, reason)
	clearInFlight()
	finishFlightCleanup(preempt, restoreUnit, restoreGuid)
end

local function pollInFlight()
	if not inFlight then
		return
	end
	local epoch = inFlight.epoch
	local guid = inFlight.guid
	local unit = resolveUnitToken(guid, inFlight.unit)
	-- Done only once the inspect reply landed (real items), not on first visible/transmog links.
	if unit and trustedGuid(unit, guid) and (unitHasGear(unit) or UnitIsUnit(unit, "player")) then
		finishInFlightSuccess(unit, guid, epoch)
		return
	end
	if (now() - inFlight.started) < GSX.INSPECT_TIMEOUT then
		return
	end
	if not unit then
		endInFlightFailed(guid, "lost", epoch)
		return
	end
	-- No reply: mouseover retries (tip stays on "..." / cached score); warm-up backs off.
	if (inFlight.priority or 0) >= PRIORITY_MOUSEOVER then
		local preempt, restoreUnit, restoreGuid = inFlight.preemptInspect, inFlight.restoreUnit, inFlight.restoreGuid
		clearInFlight()
		finishFlightCleanup(preempt, restoreUnit, restoreGuid)
	else
		endInFlightFailed(guid, "noreply", epoch)
	end
end

beginObserve = function(unit, guid)
	cache[guid] = cache[guid] or {}
	if cache[guid].status ~= "ready" then
		cache[guid].status = "loading"
		cache[guid].name = UnitName(unit)
		notifyListeners(guid, cache[guid])
	end
	if not observe then
		observe = {}
	end
	observe.guid = guid
	observe.unit = unit
	observe.started = now()
	observe.pollTries = 0
	observe.stablePolls = 0
	observe.epoch = flightEpoch
end

-- Re-fill Inspect UI buffer after mouseover NotifyInspect stole it.
-- NotifyInspect only — never SetInventoryItem — so slot tips recover cleanly.
restoreInspectBuffer = function()
	local pending = pendingInspectRestore
	pendingInspectRestore = nil
	if not isInspectUIOpen() then
		return
	end
	local unit = InspectFrame.unit or (pending and pending.unit)
	if not unit or not UnitExists(unit) or not UnitIsPlayer(unit) then
		return
	end
	local guid = unitGuid(unit) or (pending and pending.guid)
	if not guid then
		return
	end
	noteNotify(unit)
	NotifyInspect(unit)
	-- ScoreInspectUnit waits for readable links / observes; no tip-capture follow-up.
	GSX.ScoreInspectUnit(unit)
	if GSX.UpdateInspectOverlay then
		GSX.UpdateInspectOverlay()
	end
end

-- Tight brief wait: score when equipped slots all have non-mog score links (stable).
local function pollObserve()
	if not observe then
		return
	end
	local epoch = observe.epoch
	local guid = observe.guid
	local unit = resolveUnitToken(guid, observe.unit)
	if not unit then
		if isInspectUIOpen() and InspectFrame.unit then
			unit = InspectFrame.unit
			if unitGuid(unit) ~= guid then
				observe = nil
				return
			end
		elseif (now() - observe.started) >= INSPECT_LINK_WAIT_MAX then
			observe = nil
		end
		return
	end
	observe.pollTries = (observe.pollTries or 0) + 1
	local settled = inspectCoverageSettled(unit)
	if settled then
		observe.stablePolls = (observe.stablePolls or 0) + 1
		if observe.stablePolls >= INSPECT_STABLE_POLLS then
			if observe and observe.epoch == epoch then
				observe = nil
				-- Safe links only (tip-cache / ID rewrite) — no SetInventoryItem.
				GSX.ScoreInspectUnit(unit)
			end
		end
		return
	end
	observe.stablePolls = 0
	if (now() - observe.started) >= INSPECT_LINK_WAIT_MAX then
		if observe and observe.epoch == epoch then
			observe = nil
			-- Timeout: publish best-effort safe links rather than leave Inspect on "...".
			if unitHasGear(unit) then
				lastInspectScoreGuid = nil
				scoreInspectFromSafeLinks(unit, guid, cache[guid])
			end
		end
	end
end

-- Abort foreign GS work and free the inspect buffer for Blizzard's Inspect unit.
yieldBufferToInspectUnit = function(unit)
	local guid = unit and unitGuid(unit)
	if inFlight then
		if guid and inFlight.guid == guid then
			-- Same unit: drop our flight ownership; Blizzard Inspect owns NotifyInspect.
			flightEpoch = flightEpoch + 1
			inFlight = nil
		else
			-- Drop our NotifyInspect without requeue-steal; Blizzard Inspect owns the buffer.
			abandonInFlight(false)
		end
	end
	-- Drop generic tip follow-ups while Inspect owns the buffer; keep deferred inspect confirm.
	pendingSlotCapture = nil
	pendingInspectRestore = nil
	if pendingInspectTipConfirm and guid and pendingInspectTipConfirm.guid ~= guid then
		pendingInspectTipConfirm = nil
	end
	if guid then
		-- Allow a fresh tip-confirm for the Inspect unit; drop other GUID flags.
		for g in pairs(inspectTipConfirmDone) do
			if g ~= guid then
				inspectTipConfirmDone[g] = nil
			end
		end
	end
	if observe and (not guid or observe.guid ~= guid) then
		observe = nil
	end
end

function GSX.ClearInspectTipConfirmState()
	pendingInspectTipConfirm = nil
	for g in pairs(inspectTipConfirmDone) do
		inspectTipConfirmDone[g] = nil
	end
end

local function startInspect(item)
	local priority = item.priority or PRIORITY_NEARBY
	local preemptInspect = false
	-- Mouseover may NotifyInspect while Inspect is open; restore Inspect after.
	if isInspectUIOpen() then
		if priority < PRIORITY_MOUSEOVER then
			return false
		end
		preemptInspect = true
	end

	local unit = resolveUnitToken(item.guid, item.unit)
	if not unit or not canInspectUnit(unit) then
		local entry = cache[item.guid] or {}
		entry.failCount = (item.failCount or 0) + 1
		local backoff = GSX.RETRY_BACKOFF_MIN + (math.random() * (GSX.RETRY_BACKOFF_MAX - GSX.RETRY_BACKOFF_MIN))
		entry.nextRetry = now() + backoff
		entry.status = entry.status == "ready" and "ready" or "failed"
		entry.reason = "oor"
		cache[item.guid] = entry
		if entry.status == "failed" then
			notifyListeners(item.guid, entry)
		end
		if entry.failCount < 5 then
			item.failCount = entry.failCount
			item.priority = math.min(priority, PRIORITY_GROUP)
		end
		return false
	end

	if preemptInspect then
		observe = nil
		if GSX.ClearSlotTipLinks then
			GSX.ClearSlotTipLinks(item.guid)
		end
	end

	local cur = cache[item.guid] or {}
	cache[item.guid] = cur
	cur.name = UnitName(unit) or item.name
	-- Keep showing a real cached score while the fresh inspect reply is pending.
	if not (cur.status == "ready" and isDisplayedScore(cur.gs)) then
		cur.status = "loading"
		notifyListeners(item.guid, cur)
	end

	local restoreUnit, restoreGuid = nil, nil
	if preemptInspect and InspectFrame and InspectFrame.unit then
		restoreUnit = InspectFrame.unit
		restoreGuid = unitGuid(restoreUnit)
	end

	inFlight = {
		guid = item.guid,
		unit = unit,
		started = now(),
		pollTries = 0,
		epoch = flightEpoch,
		priority = priority,
		failCount = item.failCount or 0,
		name = item.name,
		preemptInspect = preemptInspect,
		restoreUnit = restoreUnit,
		restoreGuid = restoreGuid,
	}
	callNotifyInspect(unit)
	return true
end

function GSX.ProcessQueue()
	if GSX.IsRuntimeReady and not GSX.IsRuntimeReady() then
		return
	end

	local mouseoverWaiting = #queue > 0 and (queue[1].priority or 0) >= PRIORITY_MOUSEOVER

	-- Inspect open: mouseover is priority 1 — preempt, score tip, then restore Inspect buffer.
	-- Never SetInventoryItem while Inspect is open (CaptureSlotTipLinks gated).
	if isInspectUIOpen() then
		if inFlight then
			if inFlight.preemptInspect then
				pollInFlight()
				return
			end
			-- Pause non-mouseover flight; resume Inspect after mouseover via restore if needed.
			abandonInFlight(true)
		end
		if pendingInspectRestore and not mouseoverWaiting then
			restoreInspectBuffer()
			return
		end
		if observe and not mouseoverWaiting then
			pollObserve()
		end
		if not mouseoverWaiting then
			return
		end
		if InCombatLockdown and InCombatLockdown() then
			return
		end
		-- Fall through to start mouseover preempt.
	else
		if pendingInspectRestore and not inFlight then
			restoreInspectBuffer()
		end
		if observe then
			pollObserve()
		end
		if inFlight then
			pollInFlight()
			return
		end
		if #queue == 0 then
			return
		end
		if InCombatLockdown and InCombatLockdown() then
			return
		end
	end

	if #queue == 0 then
		return
	end
	if isInspectUIOpen() and (queue[1].priority or 0) < PRIORITY_MOUSEOVER then
		return
	end

	local item = tremove(queue, 1)
	if not item then
		return
	end
	if GSX.GetCached(item.guid) then
		return
	end
	local entry = cache[item.guid]
	if entry and entry.nextRetry and entry.nextRetry > now() then
		tinsert(queue, item)
		return
	end
	if not startInspect(item) then
		-- try next on following tick
	end
end

-- Blizzard already called NotifyInspect (Inspect UI). Score inspect unit unless mouseover preempt owns the buffer.
function GSX.OnBlizzardNotifyInspect(unit)
	if suppressInspectNotifyHook then
		return
	end
	if not unit or not UnitExists(unit) or not UnitIsPlayer(unit) then
		return
	end
	local guid = unitGuid(unit)
	if not guid then
		return
	end
	-- Mouseover temporarily owns NotifyInspect; restore path will re-score Inspect.
	if inFlight and inFlight.preemptInspect then
		return
	end
	if unitHasGear(unit) then
		GSX.ScoreInspectUnit(unit)
		observe = nil
		return
	end
	yieldBufferToInspectUnit(unit)
	beginObserve(unit, guid)
end

-- Score Inspect UI unit from current buffer (no NotifyInspect).
function GSX.RefreshFromInspectUI(unit)
	if not unit or not UnitExists(unit) or not UnitIsPlayer(unit) then
		return nil, "invalid"
	end
	local guid = unitGuid(unit)
	if not guid then
		return nil, "invalid"
	end
	local cached = GSX.GetCached(guid) or getDisplayCache(guid)
	local settled = inspectCoverageSettled(unit)
	if settled then
		if cached and cached.status == "ready" then
			-- Show cache now; one background pass will replace if sum differs.
			queueCacheRefresh(unit, guid, INSPECT_FOLLOWUP)
			return cached, "ready"
		end
		if pendingSlotCapture and pendingSlotCapture.guid == guid then
			local entry = cache[guid]
			return entry, (entry and entry.status == "ready") and "ready" or "loading"
		end
		local entry = GSX.ScoreInspectUnit(unit)
		return entry, (entry and entry.status == "ready") and "ready" or "loading"
	end
	if unitHasGear(unit) then
		-- Partial links: keep observing; show prior ready cache if any.
		beginObserve(unit, guid)
		if cached and cached.status == "ready" then
			return cached, "ready"
		end
		return cache[guid], "loading"
	end
	if cached and cached.status == "ready" then
		return cached, "ready"
	end
	beginObserve(unit, guid)
	return cache[guid], "loading"
end

-- Mouseover / high-priority: abandon other in-flight work, front of queue, start ASAP.
-- keepReady: do not flip a ready cache to loading (tip/overlay keep showing cache).
local function requestWithPreempt(unit, guid, priority, keepReady)
	if inFlight and inFlight.guid == guid then
		cache[guid] = cache[guid] or { status = "loading", name = UnitName(unit) }
		if cache[guid].status ~= "ready" then
			cache[guid].status = "loading"
		end
		return cache[guid], (cache[guid].status == "ready") and "ready" or "loading"
	end

	if inFlight and inFlight.guid ~= guid and priority >= PRIORITY_INSPECT then
		abandonInFlight(true)
	end

	local idx = findQueueIndex(guid)
	if idx then
		local item = tremove(queue, idx)
		item.unit = unit
		item.priority = priority
		tinsert(queue, 1, item)
	else
		tinsert(queue, 1, {
			guid = guid,
			unit = unit,
			priority = priority,
			failCount = 0,
			name = UnitName(unit),
		})
		trimQueue()
	end

	cache[guid] = cache[guid] or {}
	cache[guid].name = UnitName(unit)
	if not (keepReady and cache[guid].status == "ready") then
		cache[guid].status = "loading"
		notifyListeners(guid, cache[guid])
	end

	if not inFlight then
		GSX.ProcessQueue()
	end
	return cache[guid], (cache[guid].status == "ready") and "ready" or "loading"
end

function GSX.RequestUnitScore(unit, priority)
	if GSX.IsRuntimeReady and not GSX.IsRuntimeReady() then
		return nil, "starting"
	end
	if not unit or not UnitExists(unit) or not UnitIsPlayer(unit) then
		return nil, "invalid"
	end
	local guid = unitGuid(unit)
	if not guid then
		return nil, "invalid"
	end
	priority = priority or PRIORITY_MOUSEOVER

	if UnitIsUnit(unit, "player") then
		local cachedPlayer = GSX.GetCached(guid) or getDisplayCache(guid)
		if cachedPlayer and cachedPlayer.status == "ready" then
			queueCacheRefresh("player", guid, INSPECT_FOLLOWUP)
			return cachedPlayer, "ready"
		end
		local entry = GSX.ScheduleSlotTipCapture and GSX.ScheduleSlotTipCapture("player", RETRY_SPACING, false)
		if entry and entry.status == "ready" then
			return entry, "ready"
		end
		entry = cache[guid]
		return entry, entry and entry.status == "ready" and "ready" or "loading"
	end

	local displayCache = getDisplayCache(guid)

	-- Enemy / opposite faction: not inspectable. Cached score may still show; else N/A (not OOR).
	if GSX.IsEnemyOrOppositeFaction(unit) then
		if displayCache then
			return displayCache, "ready"
		end
		local entry = cache[guid]
		if entry and entry.status == "failed" and entry.reason == "faction" then
			entry.name = UnitName(unit) or entry.name
			return entry, "failed"
		end
		entry = entry or {}
		entry.status = "failed"
		entry.reason = "faction"
		entry.name = UnitName(unit) or entry.name
		entry.time = now()
		entry.nextRetry = nil
		entry.gs = nil
		entry.ilvl = nil
		cache[guid] = entry
		notifyListeners(guid, entry)
		return entry, "failed"
	end

	local inRange = canInspectUnit(unit)

	-- Out of range: a score already in the cache (ours or from the zone channel) still shows.
	if not inRange then
		if displayCache then
			return displayCache, "ready"
		end
		local named = UnitName(unit)
		if named and GSX.GetCachedByName then
			local byName = GSX.GetCachedByName(named)
			if byName and byName.status == "ready" and isDisplayedScore(byName.gs) then
				return byName, "ready"
			end
		end
		local entry = cache[guid] or {}
		if entry.status == "ready" and isDisplayedScore(entry.gs) and entry.scoredRealItems then
			return entry, "ready"
		end
		entry.status = "oor"
		entry.reason = "oor"
		entry.name = UnitName(unit) or entry.name
		entry.time = now()
		entry.nextRetry = nil
		cache[guid] = entry
		notifyListeners(guid, entry)
		if GSX.RequestRemoteScore then
			GSX.RequestRemoteScore(guid)
		end
		return entry, "oor"
	end

	-- Inspect UI open: Inspect unit observes only; other-unit mouseover is priority 1 preempt.
	if isInspectUIOpen() then
		local inspUnit = InspectFrame.unit
		if inspUnit and unitGuid(inspUnit) == guid then
			return GSX.RefreshFromInspectUI(inspUnit)
		end
		local ready = getDisplayCache(guid)
		if ready and ready.status == "ready" then
			-- Cache hit: show tip now — do not NotifyInspect (keeps Inspect slot tips intact).
			return ready, "ready"
		end
		if priority >= PRIORITY_MOUSEOVER then
			local busy = cache[guid]
			if busy then
				busy.nextRetry = nil
				if busy.reason == "inspect_ui_busy" then
					busy.reason = nil
				end
			end
			-- Pause Inspect work, NotifyInspect mouseover, score tip, then restore buffer.
			return requestWithPreempt(unit, guid, priority, false)
		end
		local waiting = cache[guid] or {}
		waiting.status = "loading"
		waiting.reason = "inspect_ui_busy"
		waiting.name = UnitName(unit) or waiting.name
		waiting.time = now()
		waiting.nextRetry = nil
		cache[guid] = waiting
		GSX.EnqueueInspect(unit, priority)
		notifyListeners(guid, waiting)
		return waiting, "loading"
	end

	-- Cache first: show immediately, then refresh in background and replace if sum differs.
	local cached = GSX.GetCached(guid) or displayCache
	if cached and cached.status == "ready" then
		if unitHasGear(unit) then
			queueCacheRefresh(unit, guid, INSPECT_FOLLOWUP)
		else
			requestWithPreempt(unit, guid, priority, true)
		end
		return cached, "ready"
	end

	local entry = cache[guid]
	if entry and (entry.status == "failed" or entry.status == "oor") then
		if entry.reason == "inspect_ui_busy" or entry.reason == "oor" or priority >= PRIORITY_MOUSEOVER then
			entry.status = nil
			entry.nextRetry = nil
			entry.reason = nil
		elseif entry.nextRetry and entry.nextRetry > now() then
			return entry, "failed"
		else
			entry.status = nil
			entry.nextRetry = nil
		end
	end

	if entry and entry.status == "loading" and not isActivelyPending(guid) then
		entry.status = nil
	end

	if priority >= PRIORITY_INSPECT then
		return requestWithPreempt(unit, guid, priority, false)
	end

	GSX.EnqueueInspect(unit, priority)
	cache[guid] = cache[guid] or { status = "loading", name = UnitName(unit) }
	if cache[guid].status ~= "ready" then
		cache[guid].status = "loading"
	end
	return cache[guid], "loading"
end

-- While unit tip shows loading / N/A / OOR, keep retrying at top priority.
-- While Inspect is open, mouseover is still priority 1 (preempt + restore).
function GSX.WatchMouseoverLoading()
	local guid = GSX.GetTooltipUnitGuid and GSX.GetTooltipUnitGuid() or nil
	if not guid then
		return
	end
	if not UnitExists("mouseover") or unitGuid("mouseover") ~= guid then
		return
	end

	local displayCache = getDisplayCache(guid)
	if displayCache and displayCache.status == "ready" then
		notifyListeners(guid, displayCache)
		return
	end
	-- Enemy / opposite faction: do not retry NotifyInspect.
	if GSX.IsEnemyOrOppositeFaction("mouseover") then
		GSX.RequestUnitScore("mouseover", PRIORITY_MOUSEOVER)
		return
	end
	if displayCache and not canInspectUnit("mouseover") then
		notifyListeners(guid, displayCache)
		return
	end

	local entry = cache[guid]
	if entry and entry.status == "loading" and isActivelyPending(guid) then
		return
	end
	if pendingSlotCapture and pendingSlotCapture.guid == guid then
		return
	end
	-- Already preempting this mouseover while Inspect is open.
	if inFlight and inFlight.preemptInspect and inFlight.guid == guid then
		return
	end

	-- Clear backoff and retry at top priority while tip shows ... / N/A / OOR.
	if entry then
		entry.nextRetry = nil
		if entry.reason == "faction" then
			-- Keep faction N/A; RequestUnitScore short-circuits.
		elseif entry.status == "failed" or entry.status == "oor" or entry.reason == "inspect_ui_busy" then
			entry.status = nil
			entry.reason = nil
		elseif entry.status == "loading" and not isActivelyPending(guid) then
			entry.status = nil
		end
	end
	GSX.RequestUnitScore("mouseover", PRIORITY_MOUSEOVER)
end

function GSX.OnInspectReady(guid)
	guid = GSX.NormGuid(guid)
	if not guid then
		return
	end
	-- Our NotifyInspect flight.
	if inFlight and inFlight.guid == guid then
		local epoch = inFlight.epoch
		local unit = resolveUnitToken(guid, inFlight.unit)
		if unit then
			finishInFlightSuccess(unit, guid, epoch)
		else
			endInFlightFailed(guid, "ready_no_unit", epoch)
		end
		return
	end
	-- Restore path after mouseover preempt.
	if pendingInspectRestore and pendingInspectRestore.guid == guid then
		pendingInspectRestore = nil
		if isInspectUIOpen() and InspectFrame.unit and unitGuid(InspectFrame.unit) == guid then
			GSX.ScoreInspectUnit(InspectFrame.unit)
			if GSX.UpdateInspectOverlay then
				GSX.UpdateInspectOverlay()
			end
		end
		return
	end
	-- Blizzard Inspect UI: links just became ready — score without SetInventoryItem race.
	if observe and observe.guid == guid then
		local unit = resolveUnitToken(guid, observe.unit)
		if (not unit) and isInspectUIOpen() and InspectFrame.unit and unitGuid(InspectFrame.unit) == guid then
			unit = InspectFrame.unit
		end
		observe = nil
		if unit then
			GSX.ScoreInspectUnit(unit)
		end
		return
	end
	if isInspectUIOpen() and InspectFrame.unit and unitGuid(InspectFrame.unit) == guid then
		GSX.ScoreInspectUnit(InspectFrame.unit)
	end
end

local function enqueueGroup()
	local nRaid = GetNumRaidMembers and GetNumRaidMembers() or 0
	if nRaid > 0 then
		for i = 1, nRaid do
			local u = "raid" .. i
			if UnitExists(u) and not UnitIsUnit(u, "player") and UnitIsPlayer(u) then
				local g = unitGuid(u)
				if g and not GSX.GetCached(g) then
					GSX.EnqueueInspect(u, PRIORITY_GROUP)
				end
			end
		end
		return
	end
	local nParty = GetNumPartyMembers and GetNumPartyMembers() or 0
	for i = 1, nParty do
		local u = "party" .. i
		if UnitExists(u) and UnitIsPlayer(u) then
			local g = unitGuid(u)
			if g and not GSX.GetCached(g) then
				GSX.EnqueueInspect(u, PRIORITY_GROUP)
			end
		end
	end
end

-- Hoisted: avoid allocating a new closure every 2s warm-up tick.
local nearbyAdded = 0
local function considerNearby(unit, prio)
	if nearbyAdded >= GSX.NEARBY_MAX then
		return
	end
	if not unit or not UnitExists(unit) or not UnitIsPlayer(unit) then
		return
	end
	if UnitIsUnit(unit, "player") then
		return
	end
	if not UnitIsFriend("player", unit) then
		return
	end
	local g = unitGuid(unit)
	if not g or GSX.GetCached(g) then
		return
	end
	if findQueueIndex(g) then
		return
	end
	if not canInspectUnit(unit) then
		return
	end
	if GSX.EnqueueInspect(unit, prio or PRIORITY_NEARBY) then
		nearbyAdded = nearbyAdded + 1
	end
end

local function enqueueNearby()
	if GSX.NEARBY_MAX <= 0 then
		return
	end
	if #queue >= GSX.QUEUE_CAP and inFlight then
		return
	end
	nearbyAdded = 0
	-- Only explicit interest units — no nameplate sweep (was a major warm-up cost).
	considerNearby("mouseover", PRIORITY_MOUSEOVER)
	considerNearby("target", PRIORITY_NEARBY)
	considerNearby("focus", PRIORITY_NEARBY)
	-- Group members already covered by enqueueGroup in the same tick.
end

inspectSlotTipOpen = function()
	if not GameTooltip or not GameTooltip:IsShown() or not GameTooltip.GetOwner then
		return false
	end
	local owner = GameTooltip:GetOwner()
	if not owner or not owner.GetName then
		return false
	end
	local name = owner:GetName()
	if type(name) ~= "string" then
		return false
	end
	-- InspectHeadSlot, InspectMainHandSlot, ...
	return string.sub(name, 1, 7) == "Inspect" and string.find(name, "Slot", 1, true) ~= nil
end

-- While Inspect is open, ask for a fresh snapshot about once a second.
-- Slot icons stay as they are until the reply; hovering a slot waits so the tip is not wiped.
local function watchInspectGear(elapsed)
	if not isInspectUIOpen() then
		gearRefreshElapsed = 0
		gearHoverHoldUntil = 0
		return
	end
	if observe or inFlight or pendingInspectRestore then
		return
	end
	local unit = InspectFrame.unit
	if not unit or not UnitExists(unit) or not UnitIsPlayer(unit) or UnitIsUnit(unit, "player") then
		return
	end
	if GSX.IsEnemyOrOppositeFaction(unit) then
		return
	end
	if inspectSlotTipOpen() then
		gearHoverHoldUntil = now() + 0.4
		return
	end
	if now() < gearHoverHoldUntil then
		return
	end
	gearRefreshElapsed = gearRefreshElapsed + (elapsed or 0)
	local interval = GSX.REINSPECT_INTERVAL or 1
	if gearRefreshElapsed < interval then
		return
	end
	local t = now()
	if not notifyReplied and (t - notifyAt) < (GSX.INSPECT_REPLY_TIMEOUT or 2) then
		return
	end
	if not canInspectUnit(unit) then
		gearRefreshElapsed = 0
		return
	end
	gearRefreshElapsed = 0
	callNotifyInspect(unit)
end

-- UNIT_INVENTORY_CHANGED for the open inspect unit. Apply immediately when the
-- client already has new links; otherwise the timed re-inspect picks it up.
function GSX.NoteInspectGearMaybeChanged(unit)
	if not isInspectUIOpen() or not unit or not UnitExists(unit) or UnitIsUnit(unit, "player") then
		return
	end
	if not InspectFrame.unit or not UnitIsUnit(unit, InspectFrame.unit) then
		return
	end
	local guid = unitGuid(unit)
	if not guid or not inspectGearDiffers(unit, guid) then
		return
	end
	lastInspectScoreGuid = nil
	GSX.ScoreInspectUnit(unit)
end

function GSX.OnCacheUpdate(elapsed)
	if GSX.IsRuntimeReady and not GSX.IsRuntimeReady() then
		return
	end

	-- Inspect link-wait / mouseover preempt: poll tightly for first real links.
	if observe or (inFlight and inFlight.preemptInspect) then
		observePollElapsed = observePollElapsed + elapsed
		if observePollElapsed >= INSPECT_LINK_POLL then
			observePollElapsed = 0
			if inFlight and inFlight.preemptInspect then
				pollInFlight()
			elseif observe then
				pollObserve()
			end
		end
	else
		observePollElapsed = 0
	end

	-- Second GS/tip pass: poll every frame once scheduled (due at ~0.1s).
	if pendingSlotCapture then
		pollPendingSlotCapture()
	end
	if pendingInspectTipConfirm then
		pollInspectTipConfirm()
	end

	-- Mouseover tip 2s re-score (transmog-safe) — own accumulator, not gated by 0.1s queue tick.
	if GSX.WatchMouseoverTipRefresh then
		GSX.WatchMouseoverTipRefresh(elapsed)
	end

	processElapsed = processElapsed + elapsed
	if processElapsed >= 0.1 then
		processElapsed = 0
		if observe or inFlight or #queue > 0 or pendingInspectRestore then
			GSX.ProcessQueue()
		end
		GSX.WatchMouseoverLoading()
	end

	-- Inspect GUID watch folded here (was a second per-frame call).
	if GSX.WatchInspectUnit then
		GSX.WatchInspectUnit(elapsed)
	end
	watchInspectGear(elapsed)

	nearbyElapsed = nearbyElapsed + elapsed
	if nearbyElapsed >= GSX.NEARBY_RESCAN then
		nearbyElapsed = 0
		-- Pause warm-up while Inspect UI owns NotifyInspect.
		if isInspectUIOpen() then
			return
		end
		if not (InCombatLockdown and InCombatLockdown()) then
			enqueueGroup()
			enqueueNearby()
		end
	end
end

-- INSPECT_TALENT_READY (no GUID arg in 3.3.5a): the last NotifyInspect target now owns real data.
local tipCaptureGuid, tipCaptureAt = nil, 0
function GSX.OnInspectTalentReady()
	if not notifyGuid or (now() - notifyAt) > 10 then
		return nil
	end
	dataGuid = notifyGuid
	notifyReplied = true
	lastInspectScoreGuid = nil
	tipCaptureGuid = nil
	-- Drop tip links captured from visible (transmog) items before the reply.
	-- A repeat inspect of the same gear keeps them so resilience is not recalculated from a thinner link.
	if GSX.ClearSlotTipLinks and not inspectReplyKeepsTipLinks(dataGuid) then
		GSX.ClearSlotTipLinks(dataGuid)
	end
	return dataGuid
end

-- Live tooltip pass (every TIP_RESCORE_INTERVAL while a player tip is shown):
-- re-NotifyInspect at a safe rate, rescore + cache from real links once the reply is in.
function GSX.TipRefreshTick(unit, guid)
	if not unit or not guid or not UnitExists(unit) or unitGuid(unit) ~= guid then
		return nil
	end
	if GSX.IsEnemyOrOppositeFaction(unit) then
		return nil
	end
	local t = now()
	-- One request at a time; never over Blizzard Inspect / our queue / in combat / out of range.
	if not UnitIsUnit(unit, "player") and not inFlight and not observe and not pendingInspectRestore
		and not isInspectUIOpen() and not (InCombatLockdown and InCombatLockdown())
		and (t - notifyAt) >= GSX.REINSPECT_INTERVAL
		and (notifyReplied or (t - notifyAt) >= GSX.INSPECT_REPLY_TIMEOUT)
		and canInspectUnit(unit) then
		callNotifyInspect(unit)
	end
	if not trustedGuid(unit, guid) then
		return getDisplayCache(guid)
	end
	-- Hidden slot sweep pulls uncached real items into the client item cache (throttled).
	if GSX.CaptureSlotTipLinks and (tipCaptureGuid ~= guid or (t - tipCaptureAt) >= GSX.TIP_CAPTURE_INTERVAL) then
		tipCaptureGuid = guid
		tipCaptureAt = t
		GSX.CaptureSlotTipLinks(unit, true, false)
	end
	-- First trusted pass often still sums transmog. Broadcast only from the second pass on.
	if GSX.NoteTooltipScorePass then
		GSX.NoteTooltipScorePass(guid)
	end
	return scoreUnitToCache(unit, guid) or getDisplayCache(guid)
end

-- Track NotifyInspect / ClearInspectPlayer from Blizzard Inspect and other addons.
hooksecurefunc("NotifyInspect", function(unit)
	if not suppressInspectNotifyHook then
		noteNotify(unit)
	end
end)
if ClearInspectPlayer then
	hooksecurefunc("ClearInspectPlayer", function()
		dataGuid = nil
		notifyReplied = true
	end)
end

-- Expose priorities for other modules
GSX.PRIORITY_MOUSEOVER = PRIORITY_MOUSEOVER
GSX.PRIORITY_INSPECT = PRIORITY_INSPECT
GSX.PRIORITY_GROUP = PRIORITY_GROUP
GSX.PRIORITY_NEARBY = PRIORITY_NEARBY
