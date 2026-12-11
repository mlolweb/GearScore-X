-------------------------------------------------------------------------------
-- GearScoreX — Score.lua
-- Exact port of GearScoreLite v1.84 formula, slot tables, and quality colors.
-------------------------------------------------------------------------------

local GSX = GearScoreX or {}
GearScoreX = GSX

GSX.ItemTypes = {
	["INVTYPE_RELIC"] = { SlotMOD = 0.3164, ItemSlot = 18, Enchantable = false },
	["INVTYPE_TRINKET"] = { SlotMOD = 0.5625, ItemSlot = 33, Enchantable = false },
	["INVTYPE_2HWEAPON"] = { SlotMOD = 2.000, ItemSlot = 16, Enchantable = true },
	["INVTYPE_WEAPONMAINHAND"] = { SlotMOD = 1.0000, ItemSlot = 16, Enchantable = true },
	["INVTYPE_WEAPONOFFHAND"] = { SlotMOD = 1.0000, ItemSlot = 17, Enchantable = true },
	["INVTYPE_RANGED"] = { SlotMOD = 0.3164, ItemSlot = 18, Enchantable = true },
	["INVTYPE_THROWN"] = { SlotMOD = 0.3164, ItemSlot = 18, Enchantable = false },
	["INVTYPE_RANGEDRIGHT"] = { SlotMOD = 0.3164, ItemSlot = 18, Enchantable = false },
	["INVTYPE_SHIELD"] = { SlotMOD = 1.0000, ItemSlot = 17, Enchantable = true },
	["INVTYPE_WEAPON"] = { SlotMOD = 1.0000, ItemSlot = 36, Enchantable = true },
	["INVTYPE_HOLDABLE"] = { SlotMOD = 1.0000, ItemSlot = 17, Enchantable = false },
	["INVTYPE_HEAD"] = { SlotMOD = 1.0000, ItemSlot = 1, Enchantable = true },
	["INVTYPE_NECK"] = { SlotMOD = 0.5625, ItemSlot = 2, Enchantable = false },
	["INVTYPE_SHOULDER"] = { SlotMOD = 0.7500, ItemSlot = 3, Enchantable = true },
	["INVTYPE_CHEST"] = { SlotMOD = 1.0000, ItemSlot = 5, Enchantable = true },
	["INVTYPE_ROBE"] = { SlotMOD = 1.0000, ItemSlot = 5, Enchantable = true },
	["INVTYPE_WAIST"] = { SlotMOD = 0.7500, ItemSlot = 6, Enchantable = false },
	["INVTYPE_LEGS"] = { SlotMOD = 1.0000, ItemSlot = 7, Enchantable = true },
	["INVTYPE_FEET"] = { SlotMOD = 0.75, ItemSlot = 8, Enchantable = true },
	["INVTYPE_WRIST"] = { SlotMOD = 0.5625, ItemSlot = 9, Enchantable = true },
	["INVTYPE_HAND"] = { SlotMOD = 0.7500, ItemSlot = 10, Enchantable = true },
	["INVTYPE_FINGER"] = { SlotMOD = 0.5625, ItemSlot = 31, Enchantable = false },
	["INVTYPE_CLOAK"] = { SlotMOD = 0.5625, ItemSlot = 15, Enchantable = true },
	["INVTYPE_BODY"] = { SlotMOD = 0, ItemSlot = 4, Enchantable = false },
}

GSX.Formula = {
	["A"] = {
		[4] = { A = 91.4500, B = 0.6500 },
		[3] = { A = 81.3750, B = 0.8125 },
		[2] = { A = 73.0000, B = 1.0000 },
	},
	["B"] = {
		[4] = { A = 26.0000, B = 1.2000 },
		[3] = { A = 0.7500, B = 1.8000 },
		[2] = { A = 8.0000, B = 2.0000 },
		[1] = { A = 0.0000, B = 2.2500 },
	},
}

GSX.Quality = {
	[6000] = {
		Red = { A = 0.94, B = 5000, C = 0.00006, D = 1 },
		Green = { A = 0.47, B = 5000, C = 0.00047, D = -1 },
		Blue = { A = 0, B = 0, C = 0, D = 0 },
		Description = "Legendary",
	},
	[5000] = {
		Red = { A = 0.69, B = 4000, C = 0.00025, D = 1 },
		Green = { A = 0.28, B = 4000, C = 0.00019, D = 1 },
		Blue = { A = 0.97, B = 4000, C = 0.00096, D = -1 },
		Description = "Epic",
	},
	[4000] = {
		Red = { A = 0.0, B = 3000, C = 0.00069, D = 1 },
		Green = { A = 0.5, B = 3000, C = 0.00022, D = -1 },
		Blue = { A = 1, B = 3000, C = 0.00003, D = -1 },
		Description = "Superior",
	},
	[3000] = {
		Red = { A = 0.12, B = 2000, C = 0.00012, D = -1 },
		Green = { A = 1, B = 2000, C = 0.00050, D = -1 },
		Blue = { A = 0, B = 2000, C = 0.001, D = 1 },
		Description = "Uncommon",
	},
	[2000] = {
		Red = { A = 1, B = 1000, C = 0.00088, D = -1 },
		Green = { A = 1, B = 000, C = 0.00000, D = 0 },
		Blue = { A = 1, B = 1000, C = 0.001, D = -1 },
		Description = "Common",
	},
	[1000] = {
		Red = { A = 0.55, B = 0, C = 0.00045, D = 1 },
		Green = { A = 0.55, B = 0, C = 0.00045, D = 1 },
		Blue = { A = 0.55, B = 0, C = 0.00045, D = 1 },
		Description = "Trash",
	},
}

local SCALE = 1.8618

-- Hot-path locals (WoW globals → upvalues).
local floor = floor
local GetItemInfo = GetItemInfo
local GetInventoryItemLink = GetInventoryItemLink
local GetInventoryItemID = GetInventoryItemID
local GetInventoryItemTransmog = GetInventoryItemTransmog
local GetInventoryItemTexture = GetInventoryItemTexture
local GetItemStats = GetItemStats
local UnitExists = UnitExists
local UnitGUID = UnitGUID
local UnitIsPlayer = UnitIsPlayer
local UnitClass = UnitClass
local UnitName = UnitName
local UnitBuff = UnitBuff
local string_find = string.find
local string_match = string.match
local string_gsub = string.gsub
local string_upper = string.upper
local string_lower = string.lower
local tonumber = tonumber
local type = type
local pairs = pairs
local ipairs = ipairs
local pcall = pcall
local CreateFrame = CreateFrame
local UIParent = UIParent
local wipe = wipe

-- Awesome / client may inject inventory APIs after file load (refresh rarely, not per slot).
local inventoryApisAt = 0
local function refreshInventoryApis(force)
	local t = GetTime and GetTime() or 0
	if (not force) and inventoryApisAt > 0 and (t - inventoryApisAt) < 5 then
		return
	end
	inventoryApisAt = t
	GetInventoryItemLink = _G.GetInventoryItemLink or GetInventoryItemLink
	GetInventoryItemID = _G.GetInventoryItemID
	GetInventoryItemTransmog = _G.GetInventoryItemTransmog
	GetInventoryItemTexture = _G.GetInventoryItemTexture
end

local statsBuf = {}

local ItemTypes = GSX.ItemTypes
local Formula = GSX.Formula
local Quality = GSX.Quality

-- Single shared source for item tips / Inspect overlay / mouseover:
-- tip-cache from SetInventoryItem→GetItem (hidden scan tip, or live GameTooltip hover),
-- else fall back to GetInventoryItemLink.
local slotTipLinks = {}

function GSX.ParseItemId(linkOrString)
	if not linkOrString then
		return nil
	end
	if type(linkOrString) == "number" then
		return linkOrString
	end
	local id = string_match(linkOrString, "item:(%d+)")
	return id and tonumber(id) or nil
end

-- Hidden only — never touch GameTooltip (steals/hides unit mouseover tips).
local scanTip
local function getScanTip()
	if not scanTip then
		scanTip = CreateFrame("GameTooltip", "GearScoreXScanTooltip", UIParent, "GameTooltipTemplate")
		scanTip:SetOwner(UIParent, "ANCHOR_NONE")
		scanTip:Hide()
	end
	return scanTip
end

function GSX.ClearSlotTipLinks(guid)
	if guid then
		slotTipLinks[guid] = nil
	end
end

function GSX.RememberSlotTipLink(unit, slot, link)
	if not unit or not slot or not link then
		return
	end
	local guid = UnitGUID(unit)
	if not guid then
		return
	end
	local bySlot = slotTipLinks[guid]
	if not bySlot then
		bySlot = {}
		slotTipLinks[guid] = bySlot
	end
	bySlot[slot] = link
end

function GSX.GetRememberedSlotTipLink(unit, slot)
	local guid = unit and UnitGUID(unit)
	if not guid then
		return nil
	end
	local bySlot = slotTipLinks[guid]
	return bySlot and bySlot[slot] or nil
end

function GSX.HasSlotTipLinkCache(unit)
	local guid = unit and UnitGUID(unit)
	local bySlot = guid and slotTipLinks[guid]
	if not bySlot then
		return false
	end
	for slot = 1, 18 do
		if slot ~= 4 and bySlot[slot] then
			return true
		end
	end
	return false
end

local function readTipItemLink(tip)
	if not tip then
		return nil
	end
	local _, itemLink = tip:GetItem()
	if itemLink then
		return itemLink
	end
	return nil
end

-- One hidden-tooltip pass: SetInventoryItem→GetItem per equipped slot.
-- overwrite=true replaces tip-cache entries; false only fills gaps (keeps hover remembers).
-- Never touches GameTooltip.
-- Normally never runs while Inspect UI is open — SetInventoryItem steals Blizzard's
-- inspect buffer and can blank slot tips. allowDuringInspect=true is only for a brief
-- deferred confirm after Inspect links have already settled (tips already usable).
function GSX.CaptureSlotTipLinks(unit, overwrite, allowDuringInspect)
	if GSX.IsRuntimeReady and not GSX.IsRuntimeReady() then
		return false
	end
	if InspectFrame and InspectFrame:IsShown() and not allowDuringInspect then
		return false
	end
	if not unit or not UnitExists(unit) or not UnitIsPlayer(unit) then
		return false
	end
	local guid = UnitGUID(unit)
	if not guid then
		return false
	end
	-- Other players: only after their inspect reply (else SetInventoryItem returns transmog items).
	if GSX.HasInspectData and not GSX.HasInspectData(unit) then
		return false
	end

	local tip = getScanTip()
	local bySlot = slotTipLinks[guid]
	if not bySlot then
		bySlot = {}
		slotTipLinks[guid] = bySlot
	end
	local captured = 0

	for slot = 1, 18 do
		if slot ~= 4 then
			tip:SetOwner(UIParent, "ANCHOR_NONE")
			tip:ClearLines()
			local hasItem = tip:SetInventoryItem(unit, slot)
			if hasItem then
				local itemLink = readTipItemLink(tip)
				if itemLink then
					if overwrite or not bySlot[slot] then
						bySlot[slot] = itemLink
					end
					captured = captured + 1
				end
			end
		end
	end
	tip:Hide()

	return captured > 0
end

-- Fresh one-pass resweep (inspect ready / new NotifyInspect).
function GSX.CaptureSlotTipLinksFresh(unit)
	local guid = unit and UnitGUID(unit)
	if guid then
		slotTipLinks[guid] = nil
	end
	return GSX.CaptureSlotTipLinks(unit, true)
end

local function itemLinkFromId(itemId)
	if not itemId then
		return nil
	end
	local _, link = GetItemInfo(itemId)
	return link or ("item:" .. tostring(itemId))
end

-- Keep enchant/gem fields from a display link when swapping to the real item id.
local function linkWithItemId(link, itemId)
	if not itemId then
		return nil
	end
	if not link then
		return itemLinkFromId(itemId)
	end
	local swapped, n = string_gsub(link, "item:%d+", "item:" .. tostring(itemId), 1)
	if n and n > 0 then
		return swapped
	end
	return itemLinkFromId(itemId)
end

local function readMogId(unit, slot)
	if not GetInventoryItemTransmog then
		return nil
	end
	local ok, a = pcall(GetInventoryItemTransmog, unit, slot)
	if not ok then
		return nil
	end
	local id = tonumber(a)
	if not id or id == 0 then
		return nil
	end
	return id
end

local function readInvId(unit, slot)
	if not GetInventoryItemID then
		return nil
	end
	local ok, a = pcall(GetInventoryItemID, unit, slot)
	if not ok then
		return nil
	end
	local id = tonumber(a)
	if not id or id == 0 then
		return nil
	end
	return id
end

-- Pick a scoreable link that is never the transmog appearance alone.
-- Prefer tip-cache (SetInventoryItem→GetItem / hover), then non-mog inventory link,
-- then GetInventoryItemID rewritten into the display link. No SetInventoryItem here
-- (safe while Inspect UI owns the buffer).
local function resolveSlotScoreLink(unit, slot, tipLink)
	local link = GetInventoryItemLink(unit, slot)
	local mogId = readMogId(unit, slot)
	local invId = readInvId(unit, slot)
	local tipId = GSX.ParseItemId(tipLink)
	local linkId = GSX.ParseItemId(link)

	local function accept(id, sourceLink)
		if not id then
			return nil
		end
		if mogId and id == mogId then
			return nil
		end
		if sourceLink and GSX.ParseItemId(sourceLink) == id then
			return sourceLink
		end
		return linkWithItemId(sourceLink or link or tipLink, id)
	end

	if mogId then
		local chosen = accept(tipId, tipLink)
		if chosen then
			return chosen
		end
		chosen = accept(linkId, link)
		if chosen then
			return chosen
		end
		chosen = accept(invId, link or tipLink)
		if chosen then
			return chosen
		end
		-- Last resort: tip/link even if mog-tagged — deferred tip confirm upgrades real items.
		return tipLink or link
	end

	if tipLink then
		return tipLink
	end
	if link then
		return link
	end
	if invId then
		return itemLinkFromId(invId)
	end
	return nil
end

-- Tip-cache first; else Inspect-safe real-item resolution (ID/link, never mog-only when avoidable).
function GSX.GetSlotScoreLink(unit, slot)
	if not unit or not slot then
		return nil
	end
	refreshInventoryApis(false)
	local tipLink = GSX.GetRememberedSlotTipLink(unit, slot)
	return resolveSlotScoreLink(unit, slot, tipLink)
end

-- Cheap Inspect settle helper: equipped textures/links only (no per-slot mog resolve).
function GSX.CountInspectSlotCoverage(unit)
	if not unit or not UnitExists(unit) then
		return 0, 0
	end
	refreshInventoryApis(false)
	local equipped = 0
	local linked = 0
	for slot = 1, 18 do
		if slot ~= 4 then
			local hasTex = false
			if GetInventoryItemTexture then
				local ok, tex = pcall(GetInventoryItemTexture, unit, slot)
				hasTex = ok and tex and true or false
			end
			local hasLink = GetInventoryItemLink(unit, slot) ~= nil
			if hasTex or hasLink then
				equipped = equipped + 1
				if hasLink then
					linked = linked + 1
				end
			end
		end
	end
	return linked, equipped
end

-- Call once before a full GetScore pass (optional explicit refresh).
function GSX.PrepareSlotScoreApis()
	refreshInventoryApis(true)
end

-- Lite GetQuality return order (quirky locals); callers unpack as Red, Blue, Green.
function GSX.GetQuality(ItemScore)
	if ItemScore > 5999 then
		ItemScore = 5999
	end
	if not ItemScore then
		return 0, 0, 0, "Trash"
	end
	for i = 0, 6 do
		if (ItemScore > i * 1000) and (ItemScore <= ((i + 1) * 1000)) then
			local band = Quality[(i + 1) * 1000]
			local Red = band.Red.A + (((ItemScore - band.Red.B) * band.Red.C) * band.Red.D)
			local Blue = band.Green.A + (((ItemScore - band.Green.B) * band.Green.C) * band.Green.D)
			local Green = band.Blue.A + (((ItemScore - band.Blue.B) * band.Blue.C) * band.Blue.D)
			return Red, Green, Blue, band.Description
		end
	end
	return 0.1, 0.1, 0.1
end

-- Correct RGB for SetTextColor / AddDoubleLine (matches Lite call-site unpacking).
-- Slight lift toward white so dark legendaries stay readable on tooltips.
function GSX.GetQualityRGB(score)
	local Red, Blue, Green = GSX.GetQuality(score)
	local lift = 0.22
	Red = (Red or 0) + (1 - (Red or 0)) * lift
	Green = (Green or 0) + (1 - (Green or 0)) * (lift * 0.85)
	Blue = (Blue or 0) + (1 - (Blue or 0)) * (lift * 0.85)
	if Red > 1 then Red = 1 end
	if Green > 1 then Green = 1 end
	if Blue > 1 then Blue = 1 end
	return Red, Green, Blue
end

function GSX.GetEnchantInfo(ItemLink, ItemEquipLoc)
	local typeInfo = ItemEquipLoc and ItemTypes[ItemEquipLoc]
	if not ItemLink or not typeInfo then
		return 1
	end
	-- Same enchant field as Lite (item:id:enchant:...); avoid per-call temp table.
	local enchant = string_match(ItemLink, "|Hitem:[^:]+:([^:]+):")
	if not enchant then
		local found, _, ItemSubString = string_find(ItemLink, "^|c%x+|H(.+)|h%[.*%]")
		if found and ItemSubString then
			enchant = string_match(ItemSubString, "^item:[^:]+:([^:]+)")
		end
	end
	if (enchant == "0") and typeInfo.Enchantable then
		local percent = (floor((-2 * typeInfo.SlotMOD) * 100) / 100)
		return (1 + (percent / 100))
	end
	return 1
end

-- skipColor: aggregate GetScore path does not need quality RGB (tooltips still compute colors).
function GSX.GetItemScore(ItemLink, skipColor)
	local QualityScale = 1
	local PVPScore = 0
	local GearScore = 0
	if not ItemLink then
		return 0, 0
	end
	local ItemName, ItemLink2, ItemRarity, ItemLevel, ItemMinLevel, ItemType, ItemSubType, ItemStackCount, ItemEquipLoc = GetItemInfo(ItemLink)
	ItemLink = ItemLink2 or ItemLink
	if not ItemRarity or not ItemLevel then
		return -1, ItemLevel or 0, 50, 1, 1, 1, PVPScore, ItemEquipLoc, 1
	end
	if ItemRarity == 5 then
		QualityScale = 1.3
		ItemRarity = 4
	elseif ItemRarity == 1 then
		QualityScale = 0.005
		ItemRarity = 2
	elseif ItemRarity == 0 then
		QualityScale = 0.005
		ItemRarity = 2
	end
	if ItemRarity == 7 then
		ItemRarity = 3
		ItemLevel = 187.05
	end
	local typeInfo = ItemTypes[ItemEquipLoc]
	if typeInfo then
		local Table = (ItemLevel > 120) and Formula["A"] or Formula["B"]
		if (ItemRarity >= 2) and (ItemRarity <= 4) and Table[ItemRarity] then
			local fa, fb = Table[ItemRarity].A, Table[ItemRarity].B
			GearScore = floor(((ItemLevel - fa) / fb) * typeInfo.SlotMOD * SCALE * QualityScale)
			local Red, Green, Blue = 1, 1, 1
			if not skipColor then
				Red, Green, Blue = GSX.GetQuality((floor(((ItemLevel - fa) / fb) * 1 * SCALE)) * 11.25)
			end
			if ItemLevel == 187.05 then
				ItemLevel = 0
			end
			if GearScore < 0 then
				GearScore = 0
				if not skipColor then
					Red, Green, Blue = GSX.GetQuality(1)
				end
			end
			PVPScore = 0
			local percent = (GSX.GetEnchantInfo(ItemLink, ItemEquipLoc) or 1)
			GearScore = floor(GearScore * percent)
			return GearScore, ItemLevel, typeInfo.ItemSlot, Red, Green, Blue, PVPScore, ItemEquipLoc, percent
		end
	end
	return -1, ItemLevel, 50, 1, 1, 1, PVPScore, ItemEquipLoc, 1
end

-- Resilience from GetItemStats (base + gems + enchants + socket bonus when present in link).
local function itemResilienceFromStats(link)
	if not link or not GetItemStats then
		return 0
	end
	if wipe then
		wipe(statsBuf)
	else
		for k in pairs(statsBuf) do
			statsBuf[k] = nil
		end
	end
	local stats = GetItemStats(link, statsBuf) or statsBuf
	if not stats then
		return 0
	end
	local sum = 0
	local v = stats.ITEM_MOD_RESILIENCE_RATING_SHORT or stats.ITEM_MOD_RESILIENCE_RATING
		or stats["ITEM_MOD_RESILIENCE_RATING_SHORT"] or stats["ITEM_MOD_RESILIENCE_RATING"]
	if v then
		sum = tonumber(v) or 0
	else
		for k, val in pairs(stats) do
			if type(k) == "string" and string_find(string_upper(k), "RESILIENCE", 1, true) then
				sum = sum + (tonumber(val) or 0)
			end
		end
	end
	return sum
end

local function tipLeftText(tip, i)
	local fs = _G[tip:GetName() .. "TextLeft" .. i]
	return fs and fs:GetText() or nil
end

-- Cached SetHyperlink parse (set name / set resilience bonuses / tip item sum). Keyed by full link.
local resTipCache = {}

local function scanItemResilienceTipCached(link)
	local cached = resTipCache[link]
	if cached then
		return cached
	end
	local tip = getScanTip()
	tip:SetOwner(UIParent, "ANCHOR_NONE")
	tip:ClearLines()
	pcall(tip.SetHyperlink, tip, link)

	local itemSum = 0
	local setName = nil
	local bonuses = {}
	local n = tip:NumLines() or 0
	for i = 1, n do
		local text = tipLeftText(tip, i)
		if text then
			local name = string_match(text, "^(.+) %(%d+/%d+%)$")
			if name and not string_find(text, "^%(") then
				setName = name
			end

			local need, amt = string_match(text, "^%((%d+)%)%s*Set:.-(%d+)%s+[Rr]esilience")
			if not amt then
				amt = string_match(text, "^Set:%s*%+?(%d+)%s+[Rr]esilience")
				if amt and setName then
					need = need or "2"
				end
			end
			if need and amt then
				bonuses[#bonuses + 1] = { pieces = tonumber(need), amount = tonumber(amt) }
			elseif not string_find(text, "Set:") then
				local a = string_match(text, "%+(%d+)%s+[Rr]esilience")
					or string_match(text, "[Rr]esilience [Rr]ating by (%d+)")
					or string_match(text, "[Ii]mproves.-[Rr]esilience.-(%d+)")
				if a then
					itemSum = itemSum + (tonumber(a) or 0)
				end
			end
		end
	end
	tip:Hide()

	cached = { itemSum = itemSum, setName = setName, bonuses = bonuses }
	resTipCache[link] = cached
	return cached
end

-- Stats for item/gems; one cached tip parse for set bonuses (avoid 17x SetHyperlink every score).
local function itemResilience(link, setInfo)
	local fromStats = itemResilienceFromStats(link)
	local tipData = scanItemResilienceTipCached(link)
	local fromTip = tipData.itemSum or 0

	if tipData.setName then
		local list = setInfo[tipData.setName]
		if not list then
			list = { count = 0, bonuses = {} }
			setInfo[tipData.setName] = list
		end
		list.count = list.count + 1
		for _, b in ipairs(tipData.bonuses or {}) do
			local exists = false
			for _, have in ipairs(list.bonuses) do
				if have.pieces == b.pieces and have.amount == b.amount then
					exists = true
					break
				end
			end
			if not exists then
				list.bonuses[#list.bonuses + 1] = b
			end
		end
	end

	if fromTip > fromStats then
		return fromTip
	end
	return fromStats
end

local function setBonusResilience(setInfo)
	local sum = 0
	for _, info in pairs(setInfo) do
		local count = info.count or 0
		for _, b in ipairs(info.bonuses or {}) do
			if count >= (b.pieces or 0) then
				sum = sum + (b.amount or 0)
			end
		end
	end
	return sum
end

-- Buffs that grant resilience — name match only (no per-buff SetUnitBuff tip scans).
local function auraResilience(unit)
	if not unit or not UnitExists(unit) then
		return 0
	end
	local sum = 0
	local i = 1
	while i <= 40 do
		local name = UnitBuff(unit, i)
		if not name then
			break
		end
		if name == "Lesser Flask of Toughness" then
			sum = sum + 50
		elseif name == "Flask of Toughness" then
			sum = sum + 50
		elseif name == "Elixir of Ironskin" then
			sum = sum + 20
		end
		i = i + 1
	end
	return sum
end

-- Returns gs, avgIlvl, resilienceSum (one inventory/tip-cache pass).
function GSX.GetScore(Name, Target)
	if not UnitIsPlayer(Target) then
		return nil, nil, nil
	end
	refreshInventoryApis(false)
	local _, PlayerEnglishClass = UnitClass(Target)
	local GearScore = 0
	local ItemCount = 0
	local LevelTotal = 0
	local Resilience = 0
	local setInfo = {}
	local TitanGrip = 1
	local playerName = UnitName("player")

	local mhLink = GSX.GetSlotScoreLink(Target, 16)
	local ohLink = GSX.GetSlotScoreLink(Target, 17)

	if mhLink and ohLink then
		local _, _, _, _, _, _, _, _, ItemEquipLoc = GetItemInfo(mhLink)
		if ItemEquipLoc == "INVTYPE_2HWEAPON" then
			TitanGrip = 0.5
		end
	end

	if ohLink then
		local _, _, _, _, _, _, _, _, ItemEquipLoc = GetItemInfo(ohLink)
		if ItemEquipLoc == "INVTYPE_2HWEAPON" then
			TitanGrip = 0.5
		end
		local TempScore, ItemLevel = GSX.GetItemScore(ohLink, true)
		if TempScore and TempScore >= 0 then
			if PlayerEnglishClass == "HUNTER" then
				TempScore = TempScore * 0.3164
			end
			GearScore = GearScore + TempScore * TitanGrip
			ItemCount = ItemCount + 1
			LevelTotal = LevelTotal + (ItemLevel or 0)
			Resilience = Resilience + itemResilience(ohLink, setInfo)
		end
	end

	for i = 1, 18 do
		if (i ~= 4) and (i ~= 17) then
			local ItemLink = (i == 16) and mhLink or GSX.GetSlotScoreLink(Target, i)
			if ItemLink then
				local TempScore, ItemLevel = GSX.GetItemScore(ItemLink, true)
				if TempScore and TempScore >= 0 then
					if (i == 16) and (PlayerEnglishClass == "HUNTER") then
						TempScore = TempScore * 0.3164
					end
					if (i == 18) and (PlayerEnglishClass == "HUNTER") then
						TempScore = TempScore * 5.3224
					end
					if i == 16 then
						TempScore = TempScore * TitanGrip
					end
					GearScore = GearScore + TempScore
					ItemCount = ItemCount + 1
					LevelTotal = LevelTotal + (ItemLevel or 0)
					Resilience = Resilience + itemResilience(ItemLink, setInfo)
				end
			end
		end
	end

	Resilience = Resilience + setBonusResilience(setInfo) + auraResilience(Target)

	-- 0 means empty / unscored gear (common in combat). Callers must not cache it.
	if (GearScore <= 0) and (Name ~= playerName) then
		return 0, 0, floor(Resilience)
	elseif (Name == playerName) and (GearScore <= 0) then
		GearScore = 0
	end
	if ItemCount == 0 then
		return floor(GearScore), 0, floor(Resilience)
	end
	return floor(GearScore), floor(LevelTotal / ItemCount), floor(Resilience)
end
