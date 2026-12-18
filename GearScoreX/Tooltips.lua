-------------------------------------------------------------------------------
-- GearScoreX — Tooltips.lua
-- Unit mouseover GS+iLevel; item tooltips; safe single-line refresh.
-------------------------------------------------------------------------------

local GSX = GearScoreX or {}
GearScoreX = GSX

local tooltipUnitGuid = nil
local hookBusy = false
local lastAppliedGuid = nil
local lastAppliedStatus = nil
local lastAppliedGs = nil
local lastAppliedIlvl = nil
local lastAppliedRes = nil
local tipRefreshElapsed = 0
local tipRefreshGuid = nil
-- Trusted mouseover interval passes for the unit on the tooltip. The first pass
-- is often still transmog gear, so it is not broadcast.
local tipPasses = {}

local string_find = string.find
local string_gsub = string.gsub
local string_format = string.format
local tonumber = tonumber
local UnitExists = UnitExists
local UnitIsPlayer = UnitIsPlayer
local UnitGUID = UnitGUID
local IsEquippableItem = IsEquippableItem

local extrasBuf = {}
local resExtrasBuf = {}
local duelExtrasBuf = {}

-- Label color for "GearScore:" / "Resilience:" / "Duels:" (light blue).
local LABEL_COL = "|cff66ccff"
local LABEL_END = "|r"
-- Neutral gray for N/A and "...out of range" values.
local VALUE_GRAY = "|cff9d9d9d"
local WIN_GREEN = "|cff00ff00"
local LOSS_GREEN = "|cff008000"

local function gray()
	return 0.5, 0.5, 0.5
end

local function tipUnitUnscoreable(tooltip)
	local _, unit = tooltip:GetUnit()
	if not unit then
		return false
	end
	if GSX.IsEnemyOrOppositeFaction then
		return GSX.IsEnemyOrOppositeFaction(unit)
	end
	return false
end

local function formatDuelLine(wins, losses)
	local w = tonumber(wins) or 0
	local l = tonumber(losses) or 0
	local wText = (w > 0) and (WIN_GREEN .. w .. LABEL_END) or tostring(w)
	local lText = (l > 0) and (LOSS_GREEN .. l .. LABEL_END) or tostring(l)
	local total = w + l
	local base = LABEL_COL .. "Duels:" .. LABEL_END .. " " .. wText .. " wins, " .. lText .. " losses"
	if total > 19 then
		return base .. " (" .. total .. ")"
	end
	return base
end

local function rgbHex(r, g, b)
	return string_format("%02x%02x%02x", (r or 1) * 255 + 0.5, (g or 1) * 255 + 0.5, (b or 1) * 255 + 0.5)
end

local function stripColors(text)
	if not text then
		return ""
	end
	text = string_gsub(text, "|c%x%x%x%x%x%x%x%x", "")
	text = string_gsub(text, "|r", "")
	return text
end

local function clearLineIndexes(tipName, buf, count)
	for i = 1, count do
		local idx = buf[i]
		local left = _G[tipName .. "TextLeft" .. idx]
		local right = _G[tipName .. "TextRight" .. idx]
		if left then
			left:SetText(nil)
			left:Hide()
		end
		if right then
			right:SetText(nil)
			right:Hide()
		end
	end
end

-- Find first line whose plain text starts with label; stash duplicates in buf.
local function findPrefixedLines(tooltip, prefix, buf)
	local tipName = tooltip:GetName()
	local firstLeft, firstRight
	for i = 1, #buf do
		buf[i] = nil
	end
	local extraCount = 0
	local n = tooltip:NumLines() or 0
	for i = 1, n do
		local left = _G[tipName .. "TextLeft" .. i]
		local text = left and left:GetText()
		local plain = stripColors(text)
		if plain ~= "" and string_find(plain, prefix, 1, true) == 1 then
			if not firstLeft then
				firstLeft = left
				firstRight = _G[tipName .. "TextRight" .. i]
			else
				extraCount = extraCount + 1
				buf[extraCount] = i
			end
		end
	end
	return firstLeft, firstRight, tipName, extraCount
end

local function hideUnitTipSeparator(tooltip)
	if tooltip and tooltip.gsxSep then
		tooltip.gsxSep:Hide()
	end
end

-- Thin rule above the GearScore line (tooltip "hr").
local function showUnitTipSeparator(tooltip, gsLeft)
	if not tooltip or not gsLeft then
		return
	end
	if not tooltip.gsxSep then
		local tex = tooltip:CreateTexture(nil, "ARTWORK")
		tex:SetTexture("Interface\\Buttons\\WHITE8X8")
		tex:SetHeight(1)
		tex:SetVertexColor(0.55, 0.55, 0.60, 0.85)
		tooltip.gsxSep = tex
	end
	local tex = tooltip.gsxSep
	tex:ClearAllPoints()
	tex:SetPoint("LEFT", tooltip, "LEFT", 8, 0)
	tex:SetPoint("RIGHT", tooltip, "RIGHT", -8, 0)
	tex:SetPoint("BOTTOM", gsLeft, "TOP", 0, 3)
	tex:Show()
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

function GSX.NoteTooltipScorePass(guid)
	if not guid then
		return 0
	end
	tipPasses[guid] = (tipPasses[guid] or 0) + 1
	return tipPasses[guid]
end

-- Inspect and paperdoll scores are not held. A mouseover score waits for a second interval pass.
function GSX.TooltipScoreConfirmed(guid)
	if not guid or guid ~= tooltipUnitGuid then
		return true
	end
	return (tipPasses[guid] or 0) >= 2
end

local function clearTooltipPasses(guid)
	if guid then
		tipPasses[guid] = nil
	end
end

-- Hover publishes the score on the tooltip. The inspect window is not required.
-- The first interval pass is skipped; its GearScore is often still the transmog value.
local function shareTooltipScore(tooltip, entry)
	if not GSX.BroadcastScore or not entry or entry.origin == "channel" or entry.status ~= "ready" then
		return
	end
	local unit = nil
	if tooltip and tooltip.GetUnit then
		local _, tipUnit = tooltip:GetUnit()
		unit = tipUnit
	end
	local guid = (unit and UnitExists(unit) and UnitGUID(unit)) or tooltipUnitGuid
	if not guid or (GSX.TooltipScoreConfirmed and not GSX.TooltipScoreConfirmed(guid)) then
		return
	end
	GSX.BroadcastScore(guid, entry)
end

local function applyUnitScoreLine(tooltip, entry, status)
	local leftText, rightText
	local r, g, b = gray()
	local st = status or (entry and entry.status)
	local res = 0
	local unscoreable = tipUnitUnscoreable(tooltip)

	-- Prefer a ready cached score even if a transient status sneaks through.
	-- A GearScore of 0 is not a score (failed combat inspect / empty gear).
	if entry and entry.status == "ready" and hasPlayerScore(entry) and (st == "oor" or st == "failed" or st == "loading") then
		st = "ready"
	end
	-- Far mouseover cannot inspect, but a zone-cached score is still the score.
	if st == "oor" and hasPlayerScore(entry) and entry.scoredRealItems
		and entry.scoringRevision == GSX.SCORING_REVISION then
		st = "ready"
	end
	-- The score may be stored under the guid the other player saw. Match the name.
	if st == "oor" and GSX.GetCachedByName and tooltip and tooltip.GetUnit then
		local tipName, tipUnit = tooltip:GetUnit()
		local unitName = (tipUnit and UnitName(tipUnit)) or tipName
		local byName = (type(unitName) == "string") and GSX.GetCachedByName(unitName) or nil
		if byName and hasPlayerScore(byName) and byName.scoredRealItems
			and byName.scoringRevision == GSX.SCORING_REVISION then
			entry = byName
			st = "ready"
		end
	end

	if st == "ready" and hasPlayerScore(entry) then
		local gs = entry.gs
		local ilvl = entry.ilvl or 0
		res = tonumber(entry.resilience) or 0
		r, g, b = GSX.GetQualityRGB(gs)
		local val = "|cff" .. rgbHex(r, g, b)
		leftText = LABEL_COL .. "GearScore:" .. LABEL_END .. " " .. val .. gs .. LABEL_END
		rightText = val .. "(iLevel: " .. ilvl .. ")" .. LABEL_END
		shareTooltipScore(tooltip, entry)
	elseif unscoreable or (entry and entry.reason == "faction") then
		-- Enemy / opposite faction: gray N/A (not OOR).
		leftText = LABEL_COL .. "GearScore:" .. LABEL_END .. " " .. VALUE_GRAY .. "N/A" .. LABEL_END
		rightText = VALUE_GRAY .. "(iLevel: N/A)" .. LABEL_END
	elseif st == "oor" or (entry and entry.reason == "oor") then
		leftText = LABEL_COL .. "GearScore:" .. LABEL_END .. " " .. VALUE_GRAY .. (GSX.OOR_TEXT or "...out of range") .. LABEL_END
		rightText = ""
	elseif st == "loading" or st == "starting" or st == "ready" then
		-- "ready" with no positive score (gs 0) keeps the loading line, never "GearScore: 0".
		leftText = LABEL_COL .. "GearScore:" .. LABEL_END .. " " .. GSX.LOADING_TEXT
		rightText = ""
	else
		-- Other failed / unknown: gray N/A.
		leftText = LABEL_COL .. "GearScore:" .. LABEL_END .. " " .. VALUE_GRAY .. "N/A" .. LABEL_END
		rightText = VALUE_GRAY .. "(iLevel: N/A)" .. LABEL_END
	end

	local left, right, tipName, extraCount = findPrefixedLines(tooltip, "GearScore:", extrasBuf)
	if extraCount > 0 then
		clearLineIndexes(tipName, extrasBuf, extraCount)
	end

	if left then
		left:SetText(leftText)
		left:SetTextColor(1, 1, 1)
		left:Show()
		if right then
			right:SetText(rightText)
			right:SetTextColor(1, 1, 1)
			right:Show()
		end
	else
		-- Spacer line so the rule has room above GearScore.
		tooltip:AddLine(" ")
		tooltip:AddDoubleLine(leftText, rightText, 1, 1, 1, 1, 1, 1)
		left = select(1, findPrefixedLines(tooltip, "GearScore:", extrasBuf))
	end

	showUnitTipSeparator(tooltip, left)

	-- Resilience below GearScore when > 0 (player mouseover / unit tips only).
	local resLeft, resRight, resTipName, resExtra = findPrefixedLines(tooltip, "Resilience:", resExtrasBuf)
	if resExtra > 0 then
		clearLineIndexes(resTipName, resExtrasBuf, resExtra)
	end
	local duelLeft, duelRight, duelTipName, duelExtra = findPrefixedLines(tooltip, "Duels:", duelExtrasBuf)
	if duelExtra > 0 then
		clearLineIndexes(duelTipName, duelExtrasBuf, duelExtra)
	end

	if st == "ready" and res > 0 then
		local resText = LABEL_COL .. "Resilience:" .. LABEL_END .. " " .. res
		if resLeft then
			resLeft:SetText(resText)
			resLeft:SetTextColor(1, 1, 1)
			resLeft:Show()
			if resRight then
				resRight:SetText(nil)
				resRight:Hide()
			end
		elseif duelLeft then
			-- Keep Res above Duels: reuse the Duels slot for Res, then re-add Duels below.
			duelLeft:SetText(resText)
			duelLeft:SetTextColor(1, 1, 1)
			duelLeft:Show()
			if duelRight then
				duelRight:SetText(nil)
				duelRight:Hide()
			end
			resLeft = duelLeft
			duelLeft = nil
			duelRight = nil
		else
			tooltip:AddLine(resText, 1, 1, 1)
		end
	elseif resLeft then
		resLeft:SetText(nil)
		resLeft:Hide()
		if resRight then
			resRight:SetText(nil)
			resRight:Hide()
		end
	end

	-- Duels below GearScore (or below Resilience when that line is shown).
	local tipUnitName = select(1, tooltip:GetUnit())
	local duelName = tipUnitName or (entry and entry.name)
	local showDuels = duelName and GSX.HasDuelRecord and GSX.HasDuelRecord(duelName)
	if showDuels then
		local rec = GSX.GetDuelRecord(duelName)
		local duelText = formatDuelLine(rec and rec.wins, rec and rec.losses)
		if duelLeft then
			duelLeft:SetText(duelText)
			duelLeft:SetTextColor(1, 1, 1)
			duelLeft:Show()
			if duelRight then
				duelRight:SetText(nil)
				duelRight:Hide()
			end
		else
			tooltip:AddLine(duelText, 1, 1, 1)
		end
	elseif duelLeft then
		duelLeft:SetText(nil)
		duelLeft:Hide()
		if duelRight then
			duelRight:SetText(nil)
			duelRight:Hide()
		end
	end
end

local function setLastApplied(guid, status, gs, ilvl, res)
	lastAppliedGuid = guid
	lastAppliedStatus = status
	lastAppliedGs = gs
	lastAppliedIlvl = ilvl
	lastAppliedRes = res
end

local function isSameApplied(guid, status, gs, ilvl, res)
	return lastAppliedGuid == guid
		and lastAppliedStatus == status
		and lastAppliedGs == gs
		and lastAppliedIlvl == ilvl
		and lastAppliedRes == res
end

function GSX.GetTooltipUnitGuid()
	return tooltipUnitGuid
end

function GSX.IsTooltipShowingLoading()
	return lastAppliedStatus == "loading" or lastAppliedStatus == "starting"
end

-- Target acquired: if unit tip is stuck on "..." for that player, score and refresh.
function GSX.OnTargetChanged()
	if GSX.IsRuntimeReady and not GSX.IsRuntimeReady() then
		return
	end
	if not UnitExists("target") or not UnitIsPlayer("target") then
		return
	end
	local targetGuid = UnitGUID("target")
	if not targetGuid then
		return
	end

	local mouseGuid = (UnitExists("mouseover") and UnitIsPlayer("mouseover")) and UnitGUID("mouseover") or nil
	local tipMatches = tooltipUnitGuid == targetGuid
	local mouseMatches = mouseGuid == targetGuid
	if not tipMatches and not mouseMatches then
		return
	end
	if not GameTooltip:IsShown() then
		return
	end
	if not GSX.IsTooltipShowingLoading() then
		return
	end

	-- Target token is stable for NotifyInspect; use mouseover if that is the tip unit.
	local unit = "target"
	local tipName, tipUnit = GameTooltip:GetUnit()
	if tipUnit and UnitExists(tipUnit) and UnitGUID(tipUnit) == targetGuid then
		unit = tipUnit
	elseif mouseMatches then
		unit = "mouseover"
	end

	tooltipUnitGuid = targetGuid
	hookBusy = true
	local entry, status = GSX.RequestUnitScore(unit, GSX.PRIORITY_MOUSEOVER)
	if tipUnit and UnitGUID(tipUnit) == targetGuid then
		applyUnitScoreLine(GameTooltip, entry, status)
		setLastApplied(
			targetGuid,
			status or (entry and entry.status),
			entry and entry.gs,
			entry and entry.ilvl,
			entry and entry.resilience
		)
		if status == "ready" or (entry and entry.status == "ready") then
			GameTooltip:Show()
		end
	end
	hookBusy = false
end

function GSX.HookSetUnit(tooltip)
	if hookBusy then
		return
	end
	if GSX.IsRuntimeReady and not GSX.IsRuntimeReady() then
		return
	end
	tooltip = tooltip or GameTooltip

	local name, unit = tooltip:GetUnit()
	if not name or not unit or not UnitExists(unit) then
		clearTooltipPasses(tooltipUnitGuid)
		tooltipUnitGuid = nil
		setLastApplied(nil, nil, nil, nil, nil)
		return
	end
	if not UnitIsPlayer(unit) then
		clearTooltipPasses(tooltipUnitGuid)
		tooltipUnitGuid = nil
		setLastApplied(nil, nil, nil, nil, nil)
		return
	end

	local guid = UnitGUID(unit)
	if guid ~= tooltipUnitGuid then
		clearTooltipPasses(tooltipUnitGuid)
		clearTooltipPasses(guid)
	end
	tooltipUnitGuid = guid
	if tipRefreshGuid ~= tooltipUnitGuid then
		-- New unit: first live refresh pass on the next frame.
		tipRefreshGuid = tooltipUnitGuid
		tipRefreshElapsed = GSX.TIP_RESCORE_INTERVAL or 0.25
	end

	hookBusy = true
	local entry, status = GSX.RequestUnitScore(unit, GSX.PRIORITY_MOUSEOVER)
	applyUnitScoreLine(tooltip, entry, status)
	setLastApplied(
		tooltipUnitGuid,
		status or (entry and entry.status),
		entry and entry.gs,
		entry and entry.ilvl,
		entry and entry.resilience
	)
	hookBusy = false
end

-- While a player unit tip is open: re-inspect (~1s), rescore real links (0.25s), update the line in place.
function GSX.WatchMouseoverTipRefresh(elapsed)
	if not GameTooltip or not GameTooltip:IsShown() then
		tipRefreshElapsed = 0
		return
	end
	local tipName, tipUnit = GameTooltip:GetUnit()
	if not tipUnit or not UnitExists(tipUnit) or not UnitIsPlayer(tipUnit) then
		tipRefreshElapsed = 0
		return
	end
	local guid = UnitGUID(tipUnit)
	if not guid or guid ~= tooltipUnitGuid then
		tipRefreshElapsed = 0
		return
	end
	local interval = GSX.TIP_RESCORE_INTERVAL or 0.25
	if tipRefreshGuid ~= guid then
		tipRefreshGuid = guid
		tipRefreshElapsed = interval
	end
	tipRefreshElapsed = tipRefreshElapsed + (elapsed or 0)
	if tipRefreshElapsed < interval then
		return
	end
	tipRefreshElapsed = 0
	if (GSX.IsRuntimeReady and not GSX.IsRuntimeReady()) or not GSX.TipRefreshTick then
		return
	end

	local entry = GSX.TipRefreshTick(tipUnit, guid)
	if hookBusy or not entry or entry.status ~= "ready" or not hasPlayerScore(entry) then
		return
	end
	if isSameApplied(guid, entry.status, entry.gs, entry.ilvl, entry.resilience) then
		return
	end
	hookBusy = true
	applyUnitScoreLine(GameTooltip, entry, "ready")
	setLastApplied(guid, entry.status, entry.gs, entry.ilvl, entry.resilience)
	GameTooltip:Show()
	hookBusy = false
end

local function refreshUnitTooltipIfNeeded(guid, entry)
	if hookBusy then
		return
	end
	if not guid or guid ~= tooltipUnitGuid then
		return
	end
	if not entry then
		return
	end
	-- Skip pure loading spam; ready / oor / failed must refresh the visible line.
	if entry.status == "loading" then
		return
	end
	if not GameTooltip:IsShown() then
		return
	end
	local tipName, tipUnit = GameTooltip:GetUnit()
	if not tipUnit or UnitGUID(tipUnit) ~= guid then
		return
	end

	if isSameApplied(guid, entry.status, entry.gs, entry.ilvl, entry.resilience) then
		return
	end

	applyUnitScoreLine(GameTooltip, entry, entry.status)
	setLastApplied(guid, entry.status, entry.gs, entry.ilvl, entry.resilience)
	GameTooltip:Show()
end

GSX.RegisterCacheListener(function(guid, entry)
	refreshUnitTooltipIfNeeded(guid, entry)
end)

function GSX.HookItem(tooltip)
	if not tooltip then
		return
	end
	if GSX.IsRuntimeReady and not GSX.IsRuntimeReady() then
		return
	end
	local ItemName, ItemLink = tooltip:GetItem()
	if not ItemLink then
		return
	end
	if not IsEquippableItem(ItemLink) then
		return
	end

	-- Score the tip's own GetItem link (same item Blizzard shows). No SetInventoryItem.
	local left, right, tipName, extraCount = findPrefixedLines(tooltip, "GearScore:", extrasBuf)
	if extraCount > 0 then
		clearLineIndexes(tipName, extrasBuf, extraCount)
	end

	local ItemScore, ItemLevel, _, Red, Green, Blue = GSX.GetItemScore(ItemLink)
	if ItemScore and ItemScore >= 0 then
		local leftText = "GearScore: " .. ItemScore
		local rightText = "(iLevel " .. (ItemLevel or 0) .. ")"
		if left then
			left:SetText(leftText)
			left:SetTextColor(Red, Blue, Green)
			left:Show()
			if right then
				right:SetText(rightText)
				right:SetTextColor(Red, Blue, Green)
				right:Show()
			end
		else
			tooltip:AddDoubleLine(leftText, rightText, Red, Blue, Green, Red, Blue, Green)
		end
	elseif ItemLevel and not left then
		tooltip:AddLine("iLevel " .. ItemLevel)
	end
end

function GSX.InitTooltips()
	GameTooltip:HookScript("OnTooltipSetUnit", function(tip)
		GSX.HookSetUnit(tip)
	end)
	GameTooltip:HookScript("OnTooltipSetItem", function(tip)
		GSX.HookItem(tip)
	end)
	if ItemRefTooltip then
		ItemRefTooltip:HookScript("OnTooltipSetItem", function(tip)
			GSX.HookItem(tip)
		end)
	end
	if ShoppingTooltip1 then
		ShoppingTooltip1:HookScript("OnTooltipSetItem", function(tip)
			GSX.HookItem(tip)
		end)
	end
	if ShoppingTooltip2 then
		ShoppingTooltip2:HookScript("OnTooltipSetItem", function(tip)
			GSX.HookItem(tip)
		end)
	end
	-- No SetInventoryItem → NotifyInspect hook (raced Blizzard Inspect and emptied slot tips).

	GameTooltip:HookScript("OnHide", function(tip)
		clearTooltipPasses(tooltipUnitGuid)
		tooltipUnitGuid = nil
		tipRefreshGuid = nil
		tipRefreshElapsed = 0
		setLastApplied(nil, nil, nil, nil, nil)
		hideUnitTipSeparator(tip)
	end)
end
