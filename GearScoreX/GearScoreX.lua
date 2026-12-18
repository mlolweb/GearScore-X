-------------------------------------------------------------------------------
-- GearScoreX — bootstrap
-- Unique globals vs GearScoreLite. No Ace3.
-- No inspect/scan/tooltip/warm-up until login + loading screen gone + settle delay.
-------------------------------------------------------------------------------

local GSX = GearScoreX or {}
GearScoreX = GSX

GSX.VERSION = "1.0.0"
GSX.BOOT_SETTLE_SECONDS = 2

-- Account-wide SavedVariables (declared in TOC).
function GSX.EnsureDB()
	if type(GearScoreXDB) ~= "table" then
		GearScoreXDB = {}
	end
	if type(GearScoreXDB.duels) ~= "table" then
		GearScoreXDB.duels = {}
	end
	GSX.db = GearScoreXDB
	return GearScoreXDB
end

local function duelKey(name)
	if not name or name == "" then
		return nil
	end
	return string.lower(name)
end

function GSX.GetDuelRecord(name)
	GSX.EnsureDB()
	local key = duelKey(name)
	if not key then
		return nil
	end
	return GearScoreXDB.duels[key]
end

function GSX.HasDuelRecord(name)
	local rec = GSX.GetDuelRecord(name)
	return rec and ((rec.wins or 0) > 0 or (rec.losses or 0) > 0)
end

function GSX.FormatDuelRecord(name)
	local rec = GSX.GetDuelRecord(name)
	local wins = rec and (rec.wins or 0) or 0
	local losses = rec and (rec.losses or 0) or 0
	return string.format("%d wins, %d losses", wins, losses)
end

-- won=true → win for player; won=false → loss. Returns display name used as key.
function GSX.RecordDuelResult(opponentName, won)
	GSX.EnsureDB()
	local key = duelKey(opponentName)
	if not key then
		return nil
	end
	local rec = GearScoreXDB.duels[key]
	if not rec then
		rec = { wins = 0, losses = 0, name = opponentName }
		GearScoreXDB.duels[key] = rec
	end
	-- Keep last-seen casing for chat/popup.
	rec.name = opponentName
	if won then
		rec.wins = (rec.wins or 0) + 1
	else
		rec.losses = (rec.losses or 0) + 1
	end
	return rec
end

local loadPrinted = false
local loggedIn = false
local sawEnteringWorld = false
local settleDeadline = nil
local runtimeReady = false
local uiInited = false
local inspectUiPending = false

local function PrintLoadBanner()
	if loadPrinted then
		return
	end
	loadPrinted = true
	local chat = DEFAULT_CHAT_FRAME
	if not chat then
		return
	end
	chat:AddMessage("|cff66ccffGearScore X|r|cffffffff loaded.|r |cff808080- by Sorcher@Icecrown|r")
end

local function loadingScreenVisible()
	if LoadingScreenFrame and LoadingScreenFrame.IsShown and LoadingScreenFrame:IsShown() then
		return true
	end
	-- Some private servers expose alternate loading frames.
	if AwesomeLoadingScreen and AwesomeLoadingScreen.IsShown and AwesomeLoadingScreen:IsShown() then
		return true
	end
	return false
end

function GSX.IsRuntimeReady()
	return runtimeReady and true or false
end

local frame = CreateFrame("Frame", "GearScoreXFrame", UIParent)
GSX.frame = frame

local function initUiOnce()
	if uiInited then
		return
	end
	uiInited = true
	GSX.InitTooltips()
	GSX.InitCharacterUI()
	if inspectUiPending or IsAddOnLoaded("Blizzard_InspectUI") then
		inspectUiPending = false
		GSX.OnInspectUILoaded()
	end
end

local function becomeRuntimeReady()
	if runtimeReady then
		return
	end
	runtimeReady = true
	PrintLoadBanner()
	GSX.FlushAllCache()
	initUiOnce()
	if GSX.InitExtraFuncs then
		GSX.InitExtraFuncs()
	end
	if GSX.StartChannelSync then
		GSX.StartChannelSync()
	end
	GSX.ScheduleSlotTipCapture("player", 0.25, true)
	GSX.UpdateCharacterOverlay()
end

local function tryArmRuntimeReady()
	if runtimeReady then
		return
	end
	if not loggedIn or not sawEnteringWorld then
		return
	end
	if loadingScreenVisible() then
		settleDeadline = nil
		return
	end
	if not settleDeadline then
		settleDeadline = GetTime() + (GSX.BOOT_SETTLE_SECONDS or 2)
	end
	if GetTime() < settleDeadline then
		return
	end
	becomeRuntimeReady()
end

-- Inspect reply for guid: score whichever unit token currently points at it.
local function handleInspectReply(guid)
	if GSX.NormGuid then
		guid = GSX.NormGuid(guid) or guid
	end
	local unit = nil
	local isInspectUnit = false
	local function sameGuid(token)
		local got = UnitGUID(token)
		if GSX.NormGuid then
			got = GSX.NormGuid(got)
		end
		return got == guid
	end
	if InspectFrame and InspectFrame:IsShown() and InspectFrame.unit and sameGuid(InspectFrame.unit) then
		unit = InspectFrame.unit
		isInspectUnit = true
	elseif UnitExists("mouseover") and sameGuid("mouseover") then
		unit = "mouseover"
	elseif UnitExists("target") and sameGuid("target") then
		unit = "target"
	elseif GameTooltip and GameTooltip:IsShown() then
		local _, tipUnit = GameTooltip:GetUnit()
		if tipUnit and UnitExists(tipUnit) and sameGuid(tipUnit) then
			unit = tipUnit
		end
	end
	-- Inspect UI: ScoreInspectUnit waits for readable links (no SetInventoryItem).
	if isInspectUnit then
		GSX.ScoreInspectUnit(unit)
	elseif unit then
		GSX.ScheduleSlotTipCapture(unit, 0.15, true)
	end
	GSX.OnInspectReady(guid)
	GSX.UpdateInspectOverlay()
end

frame:SetScript("OnEvent", function(self, event, ...)
	if event == "ADDON_LOADED" then
		local name = ...
		if name == "GearScoreX" then
			GSX.EnsureDB()
			-- ExtraFuncs is embedded below (client FrameXML-errors new TOC .lua files).
			if GSX.InitExtraFuncs then
				GSX.InitExtraFuncs()
			end
		elseif name == "Blizzard_InspectUI" then
			if runtimeReady then
				GSX.OnInspectUILoaded()
			else
				inspectUiPending = true
			end
		end
		-- Defer InitTooltips / InitCharacterUI until runtime ready.
		return
	end

	if event == "PLAYER_LOGIN" then
		loggedIn = true
		tryArmRuntimeReady()
		return
	end

	if event == "PLAYER_ENTERING_WORLD" then
		sawEnteringWorld = true
		loggedIn = true
		-- Loading screen may still be up briefly after PEW; settle clock starts when it clears.
		settleDeadline = nil
		tryArmRuntimeReady()
		if not runtimeReady then
			return
		end
		GSX.ScheduleSlotTipCapture("player", 0.25, true)
		GSX.UpdateCharacterOverlay()
		return
	end

	-- Everything below requires post-load settle.
	if not runtimeReady then
		return
	end

	if event == "PLAYER_EQUIPMENT_CHANGED" then
		GSX.InvalidatePlayer()
		GSX.ScheduleSlotTipCapture("player", 0.15, true)
		GSX.UpdateCharacterOverlay()
	elseif event == "INSPECT_TALENT_READY" or event == "INSPECT_READY" then
		-- 3.3.5a fires INSPECT_TALENT_READY (no GUID) when the real-gear reply lands.
		local guid = GSX.OnInspectTalentReady and GSX.OnInspectTalentReady()
		if guid then
			handleInspectReply(guid)
		end
	elseif event == "UNIT_INVENTORY_CHANGED" then
		local unit = ...
		if unit == "player" then
			GSX.InvalidatePlayer()
			GSX.ScheduleSlotTipCapture("player", 0.15, true)
			GSX.UpdateCharacterOverlay()
		elseif InspectFrame and InspectFrame:IsShown() and InspectFrame.unit and UnitIsUnit(unit, InspectFrame.unit) then
			-- Links may already be the new items. Rescore when they differ.
			-- Do not wipe the cache here: a stale snapshot must keep showing until the refresh lands.
			if GSX.NoteInspectGearMaybeChanged then
				GSX.NoteInspectGearMaybeChanged(unit)
			end
		end
	elseif event == "PLAYER_TARGET_CHANGED" then
		if InspectFrame and InspectFrame:IsShown() then
			GSX.UpdateInspectOverlay()
		end
		GSX.OnTargetChanged()
	elseif event == "PARTY_MEMBERS_CHANGED" or event == "RAID_ROSTER_UPDATE" then
		-- warm-up tick will enqueue group members
	end
end)

frame:RegisterEvent("ADDON_LOADED")
frame:RegisterEvent("PLAYER_LOGIN")
frame:RegisterEvent("PLAYER_EQUIPMENT_CHANGED")
frame:RegisterEvent("PLAYER_ENTERING_WORLD")
frame:RegisterEvent("UNIT_INVENTORY_CHANGED")
frame:RegisterEvent("PLAYER_TARGET_CHANGED")
frame:RegisterEvent("PARTY_MEMBERS_CHANGED")
frame:RegisterEvent("RAID_ROSTER_UPDATE")
frame:RegisterEvent("INSPECT_TALENT_READY")

pcall(function()
	frame:RegisterEvent("INSPECT_READY")
end)

-- Boot OnUpdate only arms readiness; real work starts after settle.
frame:SetScript("OnUpdate", function(self, elapsed)
	if not runtimeReady then
		tryArmRuntimeReady()
		return
	end
	GSX.OnCacheUpdate(elapsed)
end)

-- GSX_EXTRAFUNCS_BEGIN
-------------------------------------------------------------------------------
-- GearScoreX ExtraFuncs.lua (source; embedded into GearScoreX.lua on deploy)
-- DUEL_REQUESTED StaticPopup: GS, Resilience, icons 13/14/16
-------------------------------------------------------------------------------

local GSX = GearScoreX or {}
GearScoreX = GSX

local ICON_SLOTS = { 13, 14, 16 }
local ICON_SIZE = 26
local ICON_GAP = 6
-- Extra dialog height: GS/icons under buttons + a clear band for W/L above them.
local EXTRA_HEIGHT = 96
local BTN_BOTTOM_Y = 16
-- Lift Accept/Decline (+ W/L just above) enough to trim empty space under challenge text,
-- but not so high that W/L overlaps it (76 was too much; 54 left a large gap).
local BTN_LIFT = 64
local WL_ABOVE_BTN = 4
local PANEL_NAME = "GSXExtraFuncsDuelPanel"
local ICON_ROW_WIDTH = ICON_SIZE * 3 + ICON_GAP * 2

local activePopup = nil
local activeName = nil
local activeGuid = nil
local activeUnit = nil
local resolveElapsed = 0
local cacheListenerBound = false
local hooksInstalled = false
local dialogOnShowWrapped = false
local inited = false
local framesBuilt = false

local panel, gsFS, resFS, icons
local ticker, eventFrame

local function findDuelPopup()
	local n = STATICPOPUP_NUMDIALOGS or 4
	for i = 1, n do
		local frame = _G["StaticPopup" .. i]
		if frame and frame:IsShown() and frame.which == "DUEL_REQUESTED" then
			return frame, i
		end
	end
	return nil, nil
end

local function namesMatch(a, b)
	if not a or not b then
		return false
	end
	return string.lower(a) == string.lower(b)
end

local function ensureWinLossLabel(popup)
	if not popup then
		return nil, nil
	end
	local holder = popup.gsxWlHolder
	if not holder then
		holder = CreateFrame("Frame", nil, popup)
		holder:SetHeight(18)
		holder:SetFrameStrata(popup:GetFrameStrata() or "DIALOG")
		holder:SetFrameLevel((popup:GetFrameLevel() or 1) + 50)
		holder:Hide()
		popup.gsxWlHolder = holder
		local wl = holder:CreateFontString(nil, "OVERLAY", "GameFontNormal")
		wl:SetAllPoints(holder)
		wl:SetJustifyH("CENTER")
		wl:SetJustifyV("MIDDLE")
		popup.gsxWlFS = wl
	end
	return popup.gsxWlFS, holder
end

local function paintWinLoss(popup, name)
	if not popup then
		return
	end
	local wl, holder = ensureWinLossLabel(popup)
	if not wl or not holder then
		return
	end
	if name and GSX.HasDuelRecord and GSX.HasDuelRecord(name) and GSX.FormatDuelRecord then
		wl:SetText(GSX.FormatDuelRecord(name))
		wl:SetTextColor(1, 0.82, 0)
		holder:Show()
		wl:Show()
	else
		wl:SetText("")
		wl:Hide()
		holder:Hide()
	end
end

local function resolveUnitByName(name)
	if not name then
		return nil
	end
	local checks = { "target", "mouseover", "focus" }
	for _, u in ipairs(checks) do
		if UnitExists(u) and UnitIsPlayer(u) and namesMatch(UnitName(u), name) then
			return u
		end
	end
	local nRaid = GetNumRaidMembers and GetNumRaidMembers() or 0
	if nRaid > 0 then
		for i = 1, nRaid do
			local u = "raid" .. i
			if UnitExists(u) and UnitIsPlayer(u) and namesMatch(UnitName(u), name) then
				return u
			end
		end
	else
		local nParty = GetNumPartyMembers and GetNumPartyMembers() or 0
		for i = 1, nParty do
			local u = "party" .. i
			if UnitExists(u) and UnitIsPlayer(u) and namesMatch(UnitName(u), name) then
				return u
			end
		end
	end
	return nil
end

local function ensurePanel()
	if panel then
		return panel
	end

	panel = CreateFrame("Frame", PANEL_NAME, UIParent)
	panel:SetWidth(280)
	panel:SetHeight(EXTRA_HEIGHT - 8)
	panel:Hide()

	gsFS = panel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
	gsFS:SetPoint("TOP", panel, "TOP", 0, -2)
	gsFS:SetJustifyH("CENTER")
	gsFS:SetText("GearScore: ...")

	resFS = panel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
	resFS:SetPoint("TOP", gsFS, "BOTTOM", 0, -2)
	resFS:SetJustifyH("CENTER")
	resFS:SetText("Resilience: ...")

	icons = {}
	local row = CreateFrame("Frame", nil, panel)
	row:SetWidth(ICON_ROW_WIDTH)
	row:SetHeight(ICON_SIZE)
	row:SetPoint("TOP", resFS, "BOTTOM", 0, -4)
	panel.iconRow = row

	local prev
	for i, slot in ipairs(ICON_SLOTS) do
		local btn = CreateFrame("Button", PANEL_NAME .. "Icon" .. slot, row)
		btn:SetWidth(ICON_SIZE)
		btn:SetHeight(ICON_SIZE)
		if i == 1 then
			btn:SetPoint("LEFT", row, "LEFT", 0, 0)
		else
			btn:SetPoint("LEFT", prev, "RIGHT", ICON_GAP, 0)
		end
		btn.slot = slot
		btn.tex = btn:CreateTexture(nil, "ARTWORK")
		btn.tex:SetAllPoints(btn)
		btn.tex:Hide()
		btn:EnableMouse(true)
		btn:RegisterForClicks("LeftButtonUp", "RightButtonUp")
		btn:SetScript("OnEnter", function(self)
			if not self.link and not (activeUnit and UnitExists(activeUnit)) then
				return
			end
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
			local inspectOpen = InspectFrame and InspectFrame:IsShown()
			if self.link then
				GameTooltip:SetHyperlink(self.link)
			elseif activeUnit and not inspectOpen then
				GameTooltip:SetInventoryItem(activeUnit, self.slot)
			elseif activeUnit then
				local link = GetInventoryItemLink(activeUnit, self.slot)
				if GSX.GetRememberedSlotTipLink then
					link = GSX.GetRememberedSlotTipLink(activeUnit, self.slot) or link
				end
				if link then
					GameTooltip:SetHyperlink(link)
				end
			end
			GameTooltip:Show()
		end)
		btn:SetScript("OnLeave", function()
			GameTooltip:Hide()
		end)
		btn:Hide()
		icons[i] = btn
		prev = btn
	end
	return panel
end

local function clearIcons()
	if not icons then
		return
	end
	for _, btn in ipairs(icons) do
		btn.link = nil
		if btn.tex then
			btn.tex:Hide()
		end
		btn:Hide()
	end
end

local function paintIcons(unit)
	ensurePanel()
	for i, slot in ipairs(ICON_SLOTS) do
		local btn = icons[i]
		local tex = unit and GetInventoryItemTexture(unit, slot) or nil
		local link = unit and GetInventoryItemLink(unit, slot) or nil
		if (not link or not tex) and GSX.GetRememberedSlotTipLink and unit then
			local tipLink = GSX.GetRememberedSlotTipLink(unit, slot)
			if tipLink then
				link = tipLink
				if not tex then
					tex = select(10, GetItemInfo(tipLink))
				end
			end
		end
		btn.link = link
		if tex then
			btn.tex:SetTexture(tex)
			btn.tex:Show()
			btn:Show()
		else
			btn.tex:Hide()
			btn:Hide()
		end
	end
end

local function hasPlayerScore(entry)
	if not entry then
		return false
	end
	if GSX.IsDisplayedScore then
		return GSX.IsDisplayedScore(entry.gs)
	end
	return type(entry.gs) == "number" and entry.gs > 0
end

local function paintLabels(entry, status)
	ensurePanel()
	local st = status or (entry and entry.status)
	-- GearScore 0 is not a score. Do not paint "GearScore: 0".
	if entry and entry.status == "ready" and hasPlayerScore(entry) then
		st = "ready"
	elseif st == "ready" then
		st = "loading"
	end

	if st == "ready" and hasPlayerScore(entry) then
		local gs = entry.gs
		local r, g, b = 1, 0.82, 0
		if GSX.GetQualityRGB then
			r, g, b = GSX.GetQualityRGB(gs)
		end
		gsFS:SetText("GearScore: " .. gs)
		gsFS:SetTextColor(r, g, b)
		resFS:SetText("Resilience: " .. tostring(entry.resilience or 0))
		resFS:SetTextColor(1, 1, 1)
	elseif st == "oor" then
		gsFS:SetText("GearScore: " .. (GSX.OOR_TEXT or "...out of range"))
		gsFS:SetTextColor(0.5, 0.5, 0.5)
		resFS:SetText("Resilience: N/A")
		resFS:SetTextColor(0.5, 0.5, 0.5)
	else
		gsFS:SetText("GearScore: " .. (GSX.LOADING_TEXT or "..."))
		gsFS:SetTextColor(0.5, 0.5, 0.5)
		resFS:SetText("Resilience: ...")
		resFS:SetTextColor(0.5, 0.5, 0.5)
	end
end

local function restorePopupLayout(popup)
	popup = popup or activePopup
	if not popup then
		return
	end
	local name = popup:GetName()
	local btn1 = _G[name .. "Button1"]
	local btn2 = _G[name .. "Button2"]
	local textFS = _G[name .. "Text"]
	-- Stock 3.3.5 two-button placement.
	if btn1 then
		btn1:ClearAllPoints()
		btn1:SetPoint("BOTTOMRIGHT", popup, "BOTTOM", -6, BTN_BOTTOM_Y)
	end
	if btn2 and btn1 then
		btn2:ClearAllPoints()
		btn2:SetPoint("LEFT", btn1, "RIGHT", 13, 0)
	elseif btn2 then
		btn2:ClearAllPoints()
		btn2:SetPoint("BOTTOMLEFT", popup, "BOTTOM", 6, BTN_BOTTOM_Y)
	end
	if textFS and popup.gsxTextSaved then
		textFS:ClearAllPoints()
		textFS:SetPoint("TOP", popup, "TOP", 0, -16)
		textFS:SetWidth(popup.gsxTextWidth or 290)
		popup.gsxTextSaved = nil
		popup.gsxTextWidth = nil
	end
	if popup.efBaseHeight then
		popup:SetHeight(popup.efBaseHeight)
		popup.efBaseHeight = nil
	end
	popup.efDecorated = nil
end

local function detachPanel()
	local popup = activePopup
	if panel then
		panel:Hide()
		panel:SetParent(UIParent)
		panel:ClearAllPoints()
	end
	clearIcons()
	if popup then
		if popup.gsxWlFS then
			popup.gsxWlFS:Hide()
			popup.gsxWlFS:SetText("")
		end
		if popup.gsxWlHolder then
			popup.gsxWlHolder:Hide()
		end
		restorePopupLayout(popup)
	end
	activePopup = nil
	activeName = nil
	activeGuid = nil
	activeUnit = nil
	resolveElapsed = 0
end

local function attachPanel(popup)
	if not popup then
		return false
	end
	ensurePanel()

	local name = popup:GetName() or "?"
	local btn1 = _G[name .. "Button1"]
	local btn2 = _G[name .. "Button2"]
	local h = popup:GetHeight() or 85

	-- If Blizzard reset the height after an earlier attach, re-capture base.
	if not popup.efBaseHeight or h < (popup.efBaseHeight + (EXTRA_HEIGHT * 0.5)) then
		popup.efBaseHeight = h
	end
	popup:SetHeight(popup.efBaseHeight + EXTRA_HEIGHT)

	-- Match 3.3.5 StaticPopup 2-button layout (Accept, then Decline to its RIGHT), lifted for room.
	if btn1 then
		btn1:ClearAllPoints()
		btn1:SetPoint("BOTTOMRIGHT", popup, "BOTTOM", -6, BTN_BOTTOM_Y + BTN_LIFT)
	end
	if btn2 and btn1 then
		btn2:ClearAllPoints()
		btn2:SetPoint("LEFT", btn1, "RIGHT", 13, 0)
	elseif btn2 then
		btn2:ClearAllPoints()
		btn2:SetPoint("BOTTOMLEFT", popup, "BOTTOM", 6, BTN_BOTTOM_Y + BTN_LIFT)
	end

	-- Keep challenge text pinned to the top so it never sits on the W/L band.
	local textFS = _G[name .. "Text"]
	if textFS then
		if not popup.gsxTextSaved then
			popup.gsxTextSaved = true
			popup.gsxTextWidth = textFS:GetWidth() or 290
		end
		textFS:ClearAllPoints()
		textFS:SetPoint("TOP", popup, "TOP", 0, -18)
		textFS:SetPoint("LEFT", popup, "LEFT", 60, 0)
		textFS:SetPoint("RIGHT", popup, "RIGHT", -16, 0)
		textFS:SetWidth(popup.gsxTextWidth or 290)
		textFS:SetJustifyV("TOP")
	end

	local _, holder = ensureWinLossLabel(popup)
	if holder then
		holder:ClearAllPoints()
		holder:SetHeight(16)
		holder:SetFrameStrata(popup:GetFrameStrata() or "DIALOG")
		holder:SetFrameLevel((popup:GetFrameLevel() or 1) + 50)
		-- Tightly above Accept/Decline (not up in the challenge-text band).
		if btn1 and btn2 then
			holder:SetPoint("BOTTOMLEFT", btn1, "TOPLEFT", 0, WL_ABOVE_BTN)
			holder:SetPoint("BOTTOMRIGHT", btn2, "TOPRIGHT", 0, WL_ABOVE_BTN)
		elseif btn1 then
			holder:SetPoint("BOTTOM", btn1, "TOP", 0, WL_ABOVE_BTN)
			holder:SetWidth(math.max(200, (btn1:GetWidth() or 120) * 2))
		else
			holder:SetPoint("BOTTOM", popup, "BOTTOM", 0, BTN_BOTTOM_Y + BTN_LIFT + 24)
			holder:SetPoint("LEFT", popup, "LEFT", 24, 0)
			holder:SetPoint("RIGHT", popup, "RIGHT", -24, 0)
		end
	end
	paintWinLoss(popup, activeName)

	panel:SetParent(popup)
	panel:SetFrameStrata(popup:GetFrameStrata() or "DIALOG")
	panel:SetFrameLevel((popup:GetFrameLevel() or 1) + 10)
	panel:SetHeight(EXTRA_HEIGHT - 36)
	panel:ClearAllPoints()
	-- Anchor under the buttons (not popup bottom) so layout can't drift into the challenge text.
	if btn1 then
		panel:SetPoint("TOP", btn1, "BOTTOM", 0, -4)
	else
		panel:SetPoint("BOTTOM", popup, "BOTTOM", 0, 8)
	end
	panel:SetPoint("LEFT", popup, "LEFT", 16, 0)
	panel:SetPoint("RIGHT", popup, "RIGHT", -16, 0)
	panel:Show()

	activePopup = popup
	popup.efDecorated = true
	return true
end

local function requestScore(unit)
	if not unit then
		paintLabels(nil, "loading")
		return
	end
	if GSX.IsRuntimeReady and not GSX.IsRuntimeReady() then
		paintLabels(nil, "starting")
		paintIcons(unit)
		return
	end
	if not GSX.RequestUnitScore then
		paintLabels(nil, "loading")
		return
	end
	local entry, status = GSX.RequestUnitScore(unit, GSX.PRIORITY_MOUSEOVER or 100)
	paintLabels(entry, status or "loading")
	paintIcons(unit)
end

local function paintCachedByName(name)
	if not name or not GSX.GetCachedByName then
		return false
	end
	local entry, guid = GSX.GetCachedByName(name)
	if not entry or entry.status ~= "ready" then
		return false
	end
	if guid then
		activeGuid = guid
	end
	paintLabels(entry, "ready")
	return true
end

local function bindChallenger(name)
	if name and name ~= "" then
		activeName = name
	end
	if activePopup then
		paintWinLoss(activePopup, activeName)
	end
	local unit = resolveUnitByName(activeName)
	activeUnit = unit
	activeGuid = unit and UnitGUID(unit) or nil
	if unit then
		requestScore(unit)
		return
	end
	-- No unit yet: still show GS/Res from name cache (e.g. prior mouseover of challenger).
	if paintCachedByName(activeName) then
		clearIcons()
		return
	end
	paintLabels(nil, "loading")
	clearIcons()
end

local function activateDuelPopup(name)
	if name and name ~= "" then
		activeName = name
	end
	local popup = findDuelPopup()
	if not popup then
		return false
	end
	-- Always re-apply layout: Blizzard may resize after the first OnShow hook.
	local ok = pcall(attachPanel, popup)
	if not ok then
		return false
	end
	bindChallenger(activeName)
	return true
end

local function scheduleActivate(name)
	if name and name ~= "" then
		activeName = name
	end
	activateDuelPopup(activeName)
	-- Re-apply for 2 frames so layout wins after Blizzard finishes StaticPopup sizing.
	local f = CreateFrame("Frame")
	local frames = 0
	local t = 0
	f:SetScript("OnUpdate", function(self, elapsed)
		t = t + elapsed
		frames = frames + 1
		activateDuelPopup(activeName)
		if frames >= 3 or t > 1.5 then
			self:SetScript("OnUpdate", nil)
		end
	end)
end

local function onCacheUpdate(guid, entry)
	if not activePopup or not activePopup:IsShown() then
		return
	end
	if activeGuid and guid ~= activeGuid then
		return
	end
	if not activeGuid and entry and activeName and namesMatch(entry.name, activeName) then
		activeGuid = guid
	end
	if activeGuid and guid == activeGuid then
		paintLabels(entry, entry and entry.status)
		if activeUnit then
			paintIcons(activeUnit)
		end
	end
end

local function wrapDialogOnShow()
	if dialogOnShowWrapped then
		return
	end
	if not StaticPopupDialogs or not StaticPopupDialogs["DUEL_REQUESTED"] then
		return
	end
	dialogOnShowWrapped = true
	local info = StaticPopupDialogs["DUEL_REQUESTED"]
	local prev = info.OnShow
	info.OnShow = function(self)
		if prev then
			prev(self)
		end
		local name = activeName
		if self and self.text_arg1 then
			name = self.text_arg1
		end
		scheduleActivate(name)
	end
end

local function installHooks()
	if hooksInstalled then
		return
	end
	hooksInstalled = true
	hooksecurefunc("StaticPopup_Show", function(which, text_arg1)
		if which ~= "DUEL_REQUESTED" then
			return
		end
		scheduleActivate(text_arg1)
	end)
	hooksecurefunc("StaticPopup_Hide", function(which)
		if which == "DUEL_REQUESTED" then
			detachPanel()
		end
	end)
	wrapDialogOnShow()
end

local function printDuelRecord(opponentName)
	if not opponentName or opponentName == "" then
		return
	end
	local label = GSX.FormatDuelRecord and GSX.FormatDuelRecord(opponentName) or "0 wins, 0 losses"
	local chat = DEFAULT_CHAT_FRAME
	if chat then
		chat:AddMessage(string.format("|cff66ccffGearScore X|r You have %s against %s.", label, opponentName))
	end
end

local function stripChatText(msg)
	if not msg then
		return ""
	end
	msg = string.gsub(msg, "|c%x%x%x%x%x%x%x%x", "")
	msg = string.gsub(msg, "|r", "")
	msg = string.gsub(msg, "|H.-|h(.-)|h", "%1")
	msg = string.gsub(msg, "|T.-|t", "")
	return msg
end

-- Turn "%1$s has defeated %2$s in a duel" into a match pattern + positional map.
local function formatToPattern(fmt)
	if not fmt or fmt == "" then
		return nil, nil
	end
	local map = {}
	local n = 0
	local escaped = string.gsub(fmt, "([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
	local pat = string.gsub(escaped, "%%%%%(%d+)%%%$s", function(idx)
		n = n + 1
		map[n] = tonumber(idx)
		return "(.+)"
	end)
	pat = string.gsub(pat, "%%%%%s", function()
		n = n + 1
		map[n] = n
		return "(.+)"
	end)
	return "^" .. pat .. "%.?$", map
end

local function matchPositional(fmt, msg)
	local pat, map = formatToPattern(fmt)
	if not pat then
		return nil
	end
	local caps = { string.match(msg, pat) }
	if not caps[1] then
		return nil
	end
	local out = {}
	for i, cap in ipairs(caps) do
		local idx = map[i]
		if idx then
			out[idx] = cap
		end
	end
	return out
end

-- Parse CHAT_MSG_SYSTEM using client globals (3.3.5):
-- DUEL_WINNER_KNOCKOUT = "%1$s has defeated %2$s in a duel"
-- DUEL_WINNER_RETREAT  = "%2$s has fled from %1$s in a duel"  (%1=winner, %2=fleer/loser)
local function onDuelSystemMessage(msg)
	if not msg or msg == "" then
		return
	end
	local me = UnitName("player")
	if not me then
		return
	end
	msg = stripChatText(msg)

	local knockoutFmt = DUEL_WINNER_KNOCKOUT or "%1$s has defeated %2$s in a duel"
	local retreatFmt = DUEL_WINNER_RETREAT or "%2$s has fled from %1$s in a duel"

	local caps = matchPositional(retreatFmt, msg)
	if caps and caps[1] and caps[2] then
		local winner, fleer = caps[1], caps[2]
		if namesMatch(fleer, me) then
			-- Player fled → loss.
			if GSX.RecordDuelResult then
				GSX.RecordDuelResult(winner, false)
			end
			printDuelRecord(winner)
		elseif namesMatch(winner, me) then
			-- Opponent fled → win.
			if GSX.RecordDuelResult then
				GSX.RecordDuelResult(fleer, true)
			end
			printDuelRecord(fleer)
		end
		return
	end

	-- Fallback retreat wording some private servers still use.
	local fleer, other = string.match(msg, "^(.+) has fled from a duel with (.+)%.?$")
	if fleer and other then
		if namesMatch(fleer, me) then
			if GSX.RecordDuelResult then
				GSX.RecordDuelResult(other, false)
			end
			printDuelRecord(other)
		elseif namesMatch(other, me) then
			if GSX.RecordDuelResult then
				GSX.RecordDuelResult(fleer, true)
			end
			printDuelRecord(fleer)
		end
		return
	end

	caps = matchPositional(knockoutFmt, msg)
	if not caps or not caps[1] or not caps[2] then
		local winner, loser = string.match(msg, "^(.+) has defeated (.+) in a duel%.?$")
		if winner and loser then
			caps = { [1] = winner, [2] = loser }
		end
	end
	if caps and caps[1] and caps[2] then
		local winner, loser = caps[1], caps[2]
		if namesMatch(winner, me) then
			if GSX.RecordDuelResult then
				GSX.RecordDuelResult(loser, true)
			end
			printDuelRecord(loser)
		elseif namesMatch(loser, me) then
			if GSX.RecordDuelResult then
				GSX.RecordDuelResult(winner, false)
			end
			printDuelRecord(winner)
		end
	end
end

local function onEvent(self, event, arg1)
	if event == "DUEL_REQUESTED" then
		scheduleActivate(arg1)
	elseif event == "DUEL_FINISHED" then
		detachPanel()
	elseif event == "CHAT_MSG_SYSTEM" then
		onDuelSystemMessage(arg1)
	elseif event == "PLAYER_TARGET_CHANGED" and activeName and activePopup then
		local unit = resolveUnitByName(activeName)
		if unit and unit ~= activeUnit then
			activeUnit = unit
			activeGuid = UnitGUID(unit)
			requestScore(unit)
		end
	end
end

local function onTicker(self, elapsed)
	if not activePopup then
		return
	end
	if not activePopup:IsShown() or activePopup.which ~= "DUEL_REQUESTED" then
		detachPanel()
		return
	end
	resolveElapsed = resolveElapsed + elapsed
	if resolveElapsed < 0.25 then
		return
	end
	resolveElapsed = 0

	paintWinLoss(activePopup, activeName)

	local entry = activeGuid and GSX.GetCached and GSX.GetCached(activeGuid)
	if (not entry or entry.status ~= "ready") and activeName then
		paintCachedByName(activeName)
		entry = activeGuid and GSX.GetCached and GSX.GetCached(activeGuid)
	end
	if entry and entry.status == "ready" then
		paintLabels(entry, "ready")
		if activeUnit then
			paintIcons(activeUnit)
		end
		return
	end

	if activeName and (not activeUnit or not UnitExists(activeUnit) or not namesMatch(UnitName(activeUnit), activeName)) then
		local unit = resolveUnitByName(activeName)
		if unit then
			activeUnit = unit
			activeGuid = UnitGUID(unit)
			requestScore(unit)
		elseif not paintCachedByName(activeName) then
			paintLabels(nil, "loading")
		end
	elseif activeUnit and GSX.IsRuntimeReady and GSX.IsRuntimeReady() then
		requestScore(activeUnit)
	end
end

local function buildFrames()
	if framesBuilt then
		return
	end
	framesBuilt = true
	ticker = CreateFrame("Frame")
	ticker:SetScript("OnUpdate", onTicker)
	eventFrame = CreateFrame("Frame")
	eventFrame:RegisterEvent("DUEL_REQUESTED")
	eventFrame:RegisterEvent("DUEL_FINISHED")
	eventFrame:RegisterEvent("CHAT_MSG_SYSTEM")
	eventFrame:RegisterEvent("PLAYER_TARGET_CHANGED")
	eventFrame:SetScript("OnEvent", onEvent)
end

local function bindCacheListener()
	if cacheListenerBound then
		return
	end
	if GSX.RegisterCacheListener then
		GSX.RegisterCacheListener(onCacheUpdate)
		cacheListenerBound = true
	end
end

function GSX.InitExtraFuncs()
	if inited and hooksInstalled then
		return
	end
	local ok = pcall(function()
		buildFrames()
		ensurePanel()
		bindCacheListener()
		installHooks()
	end)
	if ok then
		inited = true
	end
end
-- GSX_EXTRAFUNCS_END
