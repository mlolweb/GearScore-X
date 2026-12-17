-------------------------------------------------------------------------------
-- GearScoreX — CharacterUI.lua
-- PaperDoll + Inspect overlays (GS: / ILevel:). No per-slot icon overlays.
-------------------------------------------------------------------------------

local GSX = GearScoreX or {}
GearScoreX = GSX

local charGS, charILvl
local inspectGS, inspectILvl
local inspectBoundGuid = nil
local inspectWatchElapsed = 0

local function makeOverlayFont(parent, name)
	local fs = parent:CreateFontString(name, "OVERLAY", "GameFontNormal")
	fs:SetFont("Fonts\\FRIZQT__.TTF", 10)
	fs:SetJustifyH("LEFT")
	return fs
end

local function colorFor(gs)
	local r, g, b = GSX.GetQualityRGB(gs or 0)
	return r, g, b
end

local function updateOverlayTexts(gsFS, ilvlFS, gs, ilvl, loading)
	if not gsFS or not ilvlFS then
		return
	end
	if loading then
		local load = GSX.GetLoadingDisplay()
		gsFS:SetText("GS: " .. load)
		ilvlFS:SetText("ILevel: " .. load)
		gsFS:SetTextColor(0.5, 0.5, 0.5, 1)
		ilvlFS:SetTextColor(0.5, 0.5, 0.5, 1)
		return
	end
	if gs == nil then
		gsFS:SetText("GS: N/A")
		ilvlFS:SetText("ILevel: N/A")
		gsFS:SetTextColor(0.5, 0.5, 0.5, 1)
		ilvlFS:SetTextColor(0.5, 0.5, 0.5, 1)
		return
	end
	local r, g, b = colorFor(gs)
	gsFS:SetText("GS: " .. tostring(gs))
	ilvlFS:SetText("ILevel: " .. tostring(ilvl or 0))
	gsFS:SetTextColor(r, g, b, 1)
	ilvlFS:SetTextColor(r, g, b, 1)
end

local function getInspectUnit()
	if not InspectFrame then
		return nil
	end
	local unit = InspectFrame.unit
	if unit and UnitExists(unit) then
		return unit
	end
	if UnitExists("target") and UnitIsPlayer("target") then
		return "target"
	end
	return nil
end

local function shownPlayerScore(entry)
	return entry and entry.status == "ready" and GSX.IsDisplayedScore and GSX.IsDisplayedScore(entry.gs)
end

function GSX.UpdateCharacterOverlay()
	local entry = GSX.RequestUnitScore("player")
	if shownPlayerScore(entry) then
		updateOverlayTexts(charGS, charILvl, entry.gs, entry.ilvl or 0, false)
	else
		updateOverlayTexts(charGS, charILvl, nil, nil, true)
	end
end

function GSX.UpdateInspectOverlay()
	if not InspectFrame or not InspectFrame:IsShown() then
		inspectBoundGuid = nil
		return
	end
	local unit = getInspectUnit()
	if not unit or not UnitIsPlayer(unit) then
		inspectBoundGuid = nil
		updateOverlayTexts(inspectGS, inspectILvl, nil, nil, false)
		return
	end

	local guid = UnitGUID(unit)
	if not guid then
		updateOverlayTexts(inspectGS, inspectILvl, nil, nil, false)
		return
	end

	-- Unit swapped: show cached GS immediately if present, then refresh in background.
	if inspectBoundGuid ~= guid then
		inspectBoundGuid = guid
		local cached = GSX.GetCached(guid)
		if shownPlayerScore(cached) then
			updateOverlayTexts(inspectGS, inspectILvl, cached.gs, cached.ilvl or 0, false)
		else
			updateOverlayTexts(inspectGS, inspectILvl, nil, nil, true)
		end
		GSX.ScoreInspectUnit(unit)
	else
		inspectBoundGuid = guid
	end

	-- Observe Blizzard inspect data only — never RequestUnitScore/NotifyInspect here.
	local entry, status = GSX.RefreshFromInspectUI(unit)
	if shownPlayerScore(entry) then
		updateOverlayTexts(inspectGS, inspectILvl, entry.gs, entry.ilvl or 0, false)
	elseif status == "loading" or (entry and entry.status == "loading") then
		-- Keep cached numbers if we already painted them; only show ... when nothing ready.
		if not (entry and entry.gs) then
			updateOverlayTexts(inspectGS, inspectILvl, nil, nil, true)
		end
	elseif status == "failed" or (entry and entry.status == "failed") then
		updateOverlayTexts(inspectGS, inspectILvl, nil, nil, false)
	else
		updateOverlayTexts(inspectGS, inspectILvl, nil, nil, true)
	end
end

local INSPECT_SLOT_BUTTONS = {
	"InspectHeadSlot",
	"InspectNeckSlot",
	"InspectShoulderSlot",
	"InspectShirtSlot",
	"InspectChestSlot",
	"InspectWaistSlot",
	"InspectLegsSlot",
	"InspectFeetSlot",
	"InspectWristSlot",
	"InspectHandsSlot",
	"InspectFinger0Slot",
	"InspectFinger1Slot",
	"InspectTrinket0Slot",
	"InspectTrinket1Slot",
	"InspectBackSlot",
	"InspectMainHandSlot",
	"InspectSecondaryHandSlot",
	"InspectRangedSlot",
	"InspectTabardSlot",
}

local refreshingPaperDoll = false

function GSX.IsRefreshingInspectPaperDoll()
	return refreshingPaperDoll
end

-- Repaint Blizzard's inspect slots from the current inspect buffer.
-- refreshModel resets the 3D model (weapon / armor appearance).
-- No-op when the buffer has no icons, so a NotifyInspect gap cannot blank the paper doll.
function GSX.RefreshInspectPaperDoll(refreshModel)
	if refreshingPaperDoll then
		return
	end
	if not InspectFrame or not InspectFrame:IsShown() then
		return
	end
	local unit = InspectFrame.unit
	if not unit or not UnitExists(unit) then
		return
	end
	local getTex = rawget(_G, "GetInventoryItemTexture")
	if type(getTex) ~= "function" then
		return
	end
	local textured = 0
	for i = 1, #INSPECT_SLOT_BUTTONS do
		local button = rawget(_G, INSPECT_SLOT_BUTTONS[i])
		if button and button.GetID then
			local slot = button:GetID()
			local ok, tex = pcall(getTex, unit, slot)
			if ok and tex then
				textured = textured + 1
			end
		end
	end
	if textured <= 0 then
		return
	end
	refreshingPaperDoll = true
	local update = rawget(_G, "InspectPaperDollItemSlotButton_Update")
	for i = 1, #INSPECT_SLOT_BUTTONS do
		local button = rawget(_G, INSPECT_SLOT_BUTTONS[i])
		if button then
			if type(update) == "function" then
				pcall(update, button)
			elseif button.GetID and type(rawget(_G, "SetItemButtonTexture")) == "function" then
				local slot = button:GetID()
				local ok, tex = pcall(getTex, unit, slot)
				if not ok then
					tex = nil
				end
				if tex then
					SetItemButtonTexture(button, tex)
					button.hasItem = 1
				else
					SetItemButtonTexture(button, button.backgroundTextureName)
					button.hasItem = nil
				end
				if GameTooltip and GameTooltip:IsShown() and GameTooltip.IsOwned and GameTooltip:IsOwned(button) then
					GameTooltip:SetInventoryItem(unit, slot)
				end
			end
		end
	end
	if refreshModel then
		local model = rawget(_G, "InspectModelFrame")
		if model and type(model.SetUnit) == "function" then
			pcall(model.SetUnit, model, unit)
		end
	end
	refreshingPaperDoll = false
end

-- Blizzard NotifyInspect / InspectUnit / Watch while Inspect UI is up.
function GSX.OnInspectUnitChanged(unit)
	if not InspectFrame or not InspectFrame:IsShown() then
		return
	end
	unit = unit or InspectFrame.unit
	if not unit or not UnitExists(unit) then
		return
	end
	GSX.ScoreInspectUnit(unit)
	GSX.UpdateInspectOverlay()
end

local function createCharacterOverlay()
	if not PaperDollFrame then
		return
	end
	charGS = makeOverlayFont(PaperDollFrame, "GearScoreX_CharGS")
	charILvl = makeOverlayFont(PaperDollFrame, "GearScoreX_CharILvl")
	-- Yellow-rect zone: left of model, above Spell stats (unchanged).
	charGS:SetPoint("BOTTOMLEFT", PaperDollFrame, "TOPLEFT", 72, -253)
	charILvl:SetPoint("BOTTOMLEFT", PaperDollFrame, "TOPLEFT", 72, -265)
	charGS:SetText("GS: 0")
	charILvl:SetText("ILevel: 0")
	charGS:Show()
	charILvl:Show()

	PaperDollFrame:HookScript("OnShow", function()
		GSX.UpdateCharacterOverlay()
	end)
end

local function createInspectOverlay()
	local parent = InspectPaperDollFrame or InspectFrame
	if not parent then
		return
	end
	if inspectGS then
		return
	end
	inspectGS = makeOverlayFont(parent, "GearScoreX_InspectGS")
	inspectILvl = makeOverlayFont(parent, "GearScoreX_InspectILvl")
	-- Inspect-only: lower toward bottom of central model pane (not mid-model).
	local anchor = InspectModelFrame or parent
	inspectGS:ClearAllPoints()
	inspectILvl:ClearAllPoints()
	inspectGS:SetPoint("BOTTOMLEFT", anchor, "BOTTOMLEFT", 10, 28)
	inspectILvl:SetPoint("BOTTOMLEFT", anchor, "BOTTOMLEFT", 10, 16)
	inspectGS:SetText("GS: 0")
	inspectILvl:SetText("ILevel: 0")
	inspectGS:Show()
	inspectILvl:Show()

	if InspectFrame then
		InspectFrame:HookScript("OnShow", function()
			inspectBoundGuid = nil
			local unit = getInspectUnit()
			-- Abort other-unit GS work immediately so Inspect slot tips are not delayed.
			if unit then
				GSX.OnBlizzardNotifyInspect(unit)
			end
			GSX.UpdateInspectOverlay()
		end)
		InspectFrame:HookScript("OnHide", function()
			inspectBoundGuid = nil
			if GSX.ClearInspectTipConfirmState then
				GSX.ClearInspectTipConfirmState()
			end
			-- Resume mouseover / warm-up queue paused while Inspect owned NotifyInspect.
			GSX.ProcessQueue()
		end)
	end
	if InspectPaperDollFrame then
		InspectPaperDollFrame:HookScript("OnShow", function()
			GSX.UpdateInspectOverlay()
		end)
	end

	-- Observe Blizzard's NotifyInspect — ignore our mouseover-preempt notifies.
	hooksecurefunc("NotifyInspect", function(unit)
		if GSX.IsOwnNotifyInspect() then
			return
		end
		if InspectFrame and InspectFrame:IsShown() then
			GSX.OnInspectUnitChanged(unit)
		end
	end)

	if InspectUnit then
		hooksecurefunc("InspectUnit", function(unit)
			if InspectFrame and InspectFrame:IsShown() then
				-- InspectUnit sets up the frame; Blizzard will NotifyInspect.
				-- Clear stale overlay GUID; score after NotifyInspect / READY / gear poll.
				if unit and UnitGUID(unit) and UnitGUID(unit) ~= inspectBoundGuid then
					inspectBoundGuid = nil
					updateOverlayTexts(inspectGS, inspectILvl, nil, nil, true)
				end
				GSX.UpdateInspectOverlay()
			end
		end)
	end
end

function GSX.InitCharacterUI()
	createCharacterOverlay()
	-- When Blizzard builds a slot tip, remember that link for aggregates.
	if GameTooltip and GameTooltip.SetInventoryItem then
		hooksecurefunc(GameTooltip, "SetInventoryItem", function(self, unit, slot)
			if GSX.IsRuntimeReady and not GSX.IsRuntimeReady() then
				return
			end
			-- Slot repaint calls SetInventoryItem for the owned tip. Scoring from
			-- that hook calls the repaint again and locks the client.
			if GSX.IsRefreshingInspectPaperDoll and GSX.IsRefreshingInspectPaperDoll() then
				return
			end
			local _, link = self:GetItem()
			if link then
				GSX.RememberSlotTipLink(unit, slot, link)
				GSX.RescoreIfAggregateMismatch(unit)
			end
		end)
	end
	GSX.UpdateCharacterOverlay()

	if IsAddOnLoaded("Blizzard_InspectUI") then
		createInspectOverlay()
	end
end

function GSX.OnInspectUILoaded()
	createInspectOverlay()
	GSX.UpdateInspectOverlay()
end

-- Always track InspectFrame unit changes (swap without relying only on NotifyInspect).
function GSX.WatchInspectUnit(elapsed)
	if not InspectFrame or not InspectFrame:IsShown() then
		inspectWatchElapsed = 0
		return
	end
	inspectWatchElapsed = inspectWatchElapsed + (elapsed or 0)
	if inspectWatchElapsed < 0.1 then
		return
	end
	inspectWatchElapsed = 0
	local unit = getInspectUnit()
	local guid = unit and UnitGUID(unit) or nil
	if guid and guid ~= inspectBoundGuid then
		GSX.OnInspectUnitChanged(unit)
	end
end

GSX.RegisterCacheListener(function(guid, entry)
	if not InspectFrame or not InspectFrame:IsShown() then
		return
	end
	local unit = getInspectUnit()
	if unit and UnitGUID(unit) == guid then
		if entry and entry.status == "loading" then
			updateOverlayTexts(inspectGS, inspectILvl, nil, nil, true)
		elseif shownPlayerScore(entry) then
			updateOverlayTexts(inspectGS, inspectILvl, entry.gs, entry.ilvl or 0, false)
		elseif entry and entry.status == "failed" then
			updateOverlayTexts(inspectGS, inspectILvl, nil, nil, false)
		else
			GSX.UpdateInspectOverlay()
		end
	end
end)
