-------------------------------------------------------------------------------
-- GearScoreX — ChannelSync.lua
-- Hidden realm channel GSXv1. Same-zone score updates only.
-------------------------------------------------------------------------------

local GSX = GearScoreX or {}
GearScoreX = GSX

local CHANNEL_NAME = "GSXv1"
local PREFIX = "GSX1"
local CMD_UPDATE = "UPD"
local SEND_GAP = 0.5
local JOIN_RETRY = 1.5
local HIDE_AGAIN = 5
local ZONE_POLL = 1
local FUTURE_SKEW = 30
local DUMP_CAP = 8
local MAX_PACKET = 220
local REPLY_WAIT = 8
-- Full cache replies per request. A line with fewer than MIN_SUBSTANTIAL scores does not count.
local ANSWER_CAP = 3
local MIN_SUBSTANTIAL = 3
local WAVE_TTL = 8
-- One packed local-cache line every PULSE_INTERVAL (not per mouseover/inspect).
local PULSE_INTERVAL = 15
-- After this many pulses in a row with the same GearScore and resilience, omit that player
-- until one of those two changes. Zone Q replies are not capped.
local PULSE_REPEAT_CAP = 5
-- Hold every GSX send while the player is typing, and for 10s after the last chat line.
-- A new player line restarts the 10s. Addon CHANNEL sends do not count as player chat.
local CHAT_HOLD = 10
local MAX_GS = 100000
local MAX_ILVL = 400
local MAX_RES = 20000
local MAX_NAME = 12

local CHANNEL_EVENTS = {
	"CHAT_MSG_CHANNEL",
	"CHAT_MSG_CHANNEL_NOTICE",
	"ZONE_CHANGED",
	"ZONE_CHANGED_INDOORS",
	"ZONE_CHANGED_NEW_AREA",
	"PLAYER_ENTERING_WORLD",
	"PLAYER_LOGOUT",
}

local frame = CreateFrame("Frame")
local running = false
local filterInstalled = false
local listHookInstalled = false
local channelId = nil
local zoneRaw = nil
local zoneKey = nil
local joinElapsed = 0
local hideElapsed = 0
local worldAt = nil
local JOIN_AFTER = 8
local zoneElapsed = 0
local lastSendAt = 0
local rawQueue = {}
local replyAt = nil
local lastReplyAt = 0
local waveUntil = 0
local substantialHeard = 0
local sentSubstantial = 0
local seenWave = {}
local lastNotedKey = nil
local lastNotedAt = 0
local dumpRows = {}
local dumpHeader = nil
local dumpMode = nil -- "pulse" or "reply"
local lastPulseAt = 0
local pulseRepeats = {}
local lastPlayerChatAt = 0
local playerSending = false
local chatHookInstalled = false
local sendTextWrapped = false

local GetTime = GetTime
local UnitName = UnitName
local string_format = string.format
local string_find = string.find
local string_sub = string.sub
local string_match = string.match
local string_lower = string.lower
local string_gsub = string.gsub
local string_gmatch = string.gmatch
local tinsert = tinsert
local tremove = tremove
local math_floor = math.floor

local function trim(text)
	if type(text) ~= "string" then
		return nil
	end
	text = string_gsub(text, "^%s*(.-)%s*$", "%1")
	if text == "" then
		return nil
	end
	return text
end

-- Chat may wrap a line in |cAARRGGBB ... |r. The visible text still looks like GSX1#...
local function stripEscapes(text)
	if type(text) ~= "string" then
		return text
	end
	text = string_gsub(text, "|c%x%x%x%x%x%x%x%x", "")
	text = string_gsub(text, "|r", "")
	text = string_gsub(text, "|H.-|h(.-)|h", "%1")
	text = string_gsub(text, "|T.-|t", "")
	text = string_gsub(text, "|n", "")
	text = string_gsub(text, "[\r\n]", "")
	return text
end

local function extractPayload(msg)
	if type(msg) ~= "string" then
		return nil
	end
	msg = stripEscapes(msg)
	local hashAt = string_find(msg, PREFIX .. "#", 1, true)
	local pipeAt = string_find(msg, PREFIX .. "|", 1, true)
	local at = hashAt
	if not at or (pipeAt and pipeAt < at) then
		at = pipeAt
	end
	if not at then
		return nil
	end
	msg = string_sub(msg, at)
	if string_sub(msg, 1, #PREFIX + 1) == (PREFIX .. "#") then
		msg = (string_gsub(msg, "#", "|"))
	end
	return msg
end

local function normZone(text)
	text = trim(text)
	if not text then
		return nil
	end
	return string_lower(text)
end

local function unixNow()
	if type(time) ~= "function" then
		return nil
	end
	return time()
end

local function refreshZone()
	if type(GetRealZoneText) ~= "function" then
		zoneRaw = nil
		zoneKey = nil
		return
	end
	local text = trim(GetRealZoneText())
	if text then
		text = trim(stripEscapes(text))
	end
	if not text or string_find(text, "|", 1, true) or string_find(text, "#", 1, true) then
		zoneRaw = nil
		zoneKey = nil
		return
	end
	zoneRaw = text
	zoneKey = string_lower(text)
end

-- The options list is built from every joined channel. Drop GSXv1 so the row is not shown.
local function hideChannelListRow()
	local list = CHAT_CONFIG_CHANNEL_LIST
	if type(list) ~= "table" then
		return
	end
	local kept = {}
	local i
	for i = 1, #list do
		local row = list[i]
		local name = row and row.channelName
		if type(name) ~= "string" or string_lower(name) ~= "gsxv1" then
			kept[#kept + 1] = row
		end
	end
	CHAT_CONFIG_CHANNEL_LIST = kept
end

local function installChannelListHook()
	if listHookInstalled or type(hooksecurefunc) ~= "function" then
		return
	end
	if type(CreateChatChannelList) ~= "function" then
		return
	end
	listHookInstalled = true
	hooksecurefunc("CreateChatChannelList", hideChannelListRow)
end

local function hideChannel()
	local windows = NUM_CHAT_WINDOWS or 7
	for i = 1, windows do
		if RemoveChatWindowChannel then
			pcall(RemoveChatWindowChannel, i, CHANNEL_NAME)
		end
		local chat = _G["ChatFrame" .. i]
		if chat and ChatFrame_RemoveChannel then
			pcall(ChatFrame_RemoveChannel, chat, CHANNEL_NAME)
		end
	end
end

local function namedChannel(name)
	if type(GetChannelName) ~= "function" then
		return nil
	end
	local a, b = GetChannelName(name)
	if type(a) == "number" and a > 0 then
		return a
	end
	if type(b) == "number" and b > 0 then
		return b
	end
	return nil
end

-- City channels take the low numbers. Joining before them makes GSXv1 channel 1.
local function joinAllowed()
	if namedChannel("General") or namedChannel("Trade") or namedChannel("LocalDefense") then
		return true
	end
	if not worldAt then
		if type(GetRealZoneText) == "function" then
			local zone = GetRealZoneText()
			if type(zone) == "string" and zone ~= "" then
				worldAt = GetTime()
			end
		end
	end
	if not worldAt then
		return false
	end
	return (GetTime() - worldAt) >= JOIN_AFTER
end

local function restoreSay(id)
	local boxes = { _G.ChatFrameEditBox, _G.ChatFrame1EditBox }
	local i
	for i = 1, #boxes do
		local box = boxes[i]
		if box and box ~= boxes[i - 1] then
			local kind, target
			if box.GetAttribute then
				kind = box:GetAttribute("chatType")
				target = box:GetAttribute("channelTarget")
			end
			if kind == nil then
				kind = box.chatType
				target = box.channelTarget
			end
			local n = tonumber(target)
			if kind == "CHANNEL" and (n == id or target == id or target == CHANNEL_NAME) then
				if box.SetAttribute then
					pcall(box.SetAttribute, box, "chatType", "SAY")
					pcall(box.SetAttribute, box, "channelTarget", nil)
				end
				box.chatType = "SAY"
				box.channelTarget = nil
				if type(ChatEdit_UpdateHeader) == "function" then
					pcall(ChatEdit_UpdateHeader, box)
				end
			end
		end
	end
end

local function isSyncChannel(channelString, channelName)
	if channelName == CHANNEL_NAME or channelString == CHANNEL_NAME then
		return true
	end
	if type(channelString) ~= "string" then
		return false
	end
	local suffix = " " .. CHANNEL_NAME
	if string_sub(channelString, -#suffix) == suffix then
		return true
	end
	suffix = "." .. CHANNEL_NAME
	return string_sub(channelString, -#suffix) == suffix
end

local function suppressChannelMessage(msg, channelString, channelName)
	if isSyncChannel(channelString, channelName) then
		return true
	end
	if type(msg) ~= "string" then
		return false
	end
	return extractPayload(msg) ~= nil
end

local function readFilterArgs(...)
	local a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11 = ...
	-- 3.3.5 passes (chatFrame, event, message, ...). Some cores pass the message first.
	if type(a2) == "string" and string_sub(a2, 1, 8) == "CHAT_MSG" then
		return a3, a4, a6, a11
	end
	return a1, a2, a4, a9
end

local function installFilter()
	if filterInstalled or type(ChatFrame_AddMessageEventFilter) ~= "function" then
		return
	end
	filterInstalled = true
	ChatFrame_AddMessageEventFilter("CHAT_MSG_CHANNEL", function(...)
		local msg, sender, channelString, channelName = readFilterArgs(...)
		if msg and GSX.HandleChannelMessage then
			GSX.HandleChannelMessage(msg, sender, channelString, channelName)
		end
		if suppressChannelMessage(msg, channelString, channelName) then
			return true
		end
	end)
end

local function readChannelId()
	if type(GetChannelName) ~= "function" then
		return nil
	end
	local a, b = GetChannelName(CHANNEL_NAME)
	if type(a) == "number" and a > 0 then
		return a
	end
	if type(b) == "number" and b > 0 then
		return b
	end
	return nil
end

local function settleChannel()
	local id = readChannelId()
	if not id then
		return
	end
	channelId = id
	hideChannel()
	restoreSay(id)
end

local function joinChannel()
	if channelId and readChannelId() then
		return
	end
	if not joinAllowed() then
		return
	end
	if JoinTemporaryChannel then
		pcall(JoinTemporaryChannel, CHANNEL_NAME)
	end
	if not readChannelId() and JoinChannelByName then
		pcall(JoinChannelByName, CHANNEL_NAME)
	end
	if not readChannelId() then
		channelId = nil
		return
	end
	settleChannel()
end

local function isSelf(sender)
	if type(sender) ~= "string" then
		return false
	end
	local mine = UnitName("player")
	if type(mine) ~= "string" or mine == "" then
		return false
	end
	local short = string_match(sender, "^([^%-]+)") or sender
	return short == mine
end

local function parseInt(text, minValue, maxValue)
	if type(text) ~= "string" or not string_match(text, "^%-?%d+$") then
		return nil
	end
	local value = tonumber(text)
	if not value or value < minValue or value > maxValue then
		return nil
	end
	return value
end

local function acceptableStamp(stamp)
	local nowStamp = unixNow()
	if not nowStamp then
		return true
	end
	local age = nowStamp - stamp
	-- A few minutes old on the same clock is stale. A stamp days away is the
	-- other client's clock (private servers do not share one epoch) and is kept.
	if age < -FUTURE_SKEW then
		return -age > 86400
	end
	local maxAge = GSX.CACHE_TTL or 300
	if age > maxAge and age <= 86400 then
		return false
	end
	return true
end

local function parseUpdate(msg)
	if type(msg) ~= "string" then
		return nil
	end
	local prefix, cmd, zone, name, guid, gs, ilvl, res, rev, stamp = string_match(
		msg,
		"^([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)$"
	)
	if prefix ~= PREFIX or cmd ~= CMD_UPDATE then
		return nil
	end
	zone = trim(zone)
	name = trim(name)
	if not zone or not name or not zoneKey or normZone(zone) ~= zoneKey then
		return nil
	end
	if not string_match(name, "^%a+$") or #name > MAX_NAME then
		return nil
	end
	if type(guid) ~= "string" or not string_match(guid, "^0x[0-9A-Fa-f]+$") or #guid > 20 then
		return nil
	end
	gs = parseInt(gs, 1, MAX_GS)
	ilvl = parseInt(ilvl, 0, MAX_ILVL)
	res = parseInt(res, 0, MAX_RES)
	rev = parseInt(rev, 0, 1000000)
	stamp = parseInt(stamp, 1, 9999999999)
	if not gs or not ilvl or not res or not rev or not stamp then
		return nil
	end
	if rev ~= GSX.SCORING_REVISION or not acceptableStamp(stamp) then
		return nil
	end
	if GSX.IsDisplayedScore and not GSX.IsDisplayedScore(gs) then
		return nil
	end
	return {
		zone = zone,
		name = name,
		guid = guid,
		gs = gs,
		ilvl = ilvl,
		res = res,
		stamp = stamp,
	}
end

local function enqueueRaw(payload, front)
	if type(payload) ~= "string" or payload == "" or #payload > MAX_PACKET then
		return
	end
	if front then
		tinsert(rawQueue, 1, payload)
		return
	end
	while #rawQueue >= DUMP_CAP do
		tremove(rawQueue, 1)
	end
	tinsert(rawQueue, payload)
end

function GSX.GetSyncZoneKey()
	return zoneKey
end

local function requestZoneCache()
	if not running or not zoneRaw then
		return
	end
	enqueueRaw(PREFIX .. "#Q#" .. zoneRaw, true)
end

local function syncZone(allowRequest)
	local prev = zoneKey
	refreshZone()
	if not allowRequest or not running or not zoneKey or zoneKey == prev then
		return
	end
	requestZoneCache()
end

local function hexOfGuid(guid)
	if type(guid) ~= "string" then
		return nil
	end
	local hex = string_match(guid, "^0x([0-9A-Fa-f]+)$")
	if not hex or #hex > 16 then
		return nil
	end
	return hex
end

local function clearDump()
	for i = #dumpRows, 1, -1 do
		dumpRows[i] = nil
	end
	dumpHeader = nil
	dumpMode = nil
end

-- 3.3.5 IM chat leaves the edit box shown at low alpha when nobody is typing.
-- IsShown/IsVisible stay true, so those must not hold the pulse or it never sends.
-- ChatEdit_ActivateChat sets the active window and focus; deactivate clears both.
local function boxHasFocus(box)
	if not box or not box.HasFocus then
		return false
	end
	return box:HasFocus()
end

local function chatBoxOpen()
	if type(ChatEdit_GetActiveWindow) == "function" then
		local box = ChatEdit_GetActiveWindow()
		if not box then
			return false
		end
		if box.HasFocus and not box:HasFocus() then
			return false
		end
		return true
	end
	if boxHasFocus(_G.ChatFrameEditBox) then
		return true
	end
	local windows = NUM_CHAT_WINDOWS or 10
	local i
	for i = 1, windows do
		if boxHasFocus(_G["ChatFrame" .. i .. "EditBox"]) then
			return true
		end
	end
	return false
end

local function holdForPlayerChat()
	if chatBoxOpen() then
		return true
	end
	if lastPlayerChatAt > 0 and (GetTime() - lastPlayerChatAt) < CHAT_HOLD then
		return true
	end
	return false
end

local function installChatHook()
	if not sendTextWrapped and type(ChatEdit_SendText) == "function" then
		sendTextWrapped = true
		local orig = ChatEdit_SendText
		ChatEdit_SendText = function(editBox, addHistory)
			playerSending = true
			local ok, a, b, c = pcall(orig, editBox, addHistory)
			playerSending = false
			if not ok then
				error(a)
			end
			return a, b, c
		end
	end
	if chatHookInstalled or type(hooksecurefunc) ~= "function" then
		return
	end
	chatHookInstalled = true
	-- Only a line the player sent from the chat box starts or resets the hold.
	-- GSX's own CHANNEL pulse/reply must not count, or the hold would never end.
	hooksecurefunc("SendChatMessage", function()
		if running and playerSending then
			lastPlayerChatAt = GetTime()
		end
	end)
end

local function sendSlotFree()
	if not channelId then
		return false
	end
	if replyAt then
		return false
	end
	if dumpHeader and #dumpRows > 0 then
		return false
	end
	if #rawQueue > 0 then
		return false
	end
	if (GetTime() - lastSendAt) < SEND_GAP then
		return false
	end
	return true
end

local function resetWave(now)
	substantialHeard = 0
	sentSubstantial = 0
	for hex in pairs(seenWave) do
		seenWave[hex] = nil
	end
	waveUntil = now + WAVE_TTL
end

local function beginWave()
	local now = GetTime()
	if now > waveUntil then
		resetWave(now)
	end
end

local function markSeenBody(body)
	local count = 0
	if type(body) ~= "string" then
		return 0
	end
	for rec in string_gmatch(body, "[^;]+") do
		local hex = string_match(rec, "^%a+:%d+:%d+:%d+:%d+:([0-9A-Fa-f]+)$")
		if hex then
			seenWave[string_lower(hex)] = true
			count = count + 1
		end
	end
	return count
end

-- Full answers share the cap. A line with only one or two scores does not.
local function noteHeardBatch(sender, body)
	if type(body) ~= "string" or body == "" then
		return
	end
	local key = (sender or "") .. "\0" .. body
	local now = GetTime()
	if key == lastNotedKey and (now - lastNotedAt) < 2 then
		return
	end
	lastNotedKey = key
	lastNotedAt = now
	if now > waveUntil then
		resetWave(now)
	end
	local count = markSeenBody(body)
	if count >= MIN_SUBSTANTIAL then
		substantialHeard = substantialHeard + 1
	end
end

local function noteSentBatch(body, substantial)
	markSeenBody(body)
	if substantial then
		substantialHeard = substantialHeard + 1
		sentSubstantial = sentSubstantial + 1
	end
end

local function pulseRepeatKey(hex)
	return (zoneKey or "") .. "\0" .. hex
end

-- True when this zone already got PULSE_REPEAT_CAP pulses of this GearScore and resilience.
local function pulseRepeatCapped(hex, gs, res)
	if type(gs) ~= "number" or type(res) ~= "number" then
		return false
	end
	local prev = pulseRepeats[pulseRepeatKey(hex)]
	if not prev or prev.gs ~= gs or prev.res ~= res then
		return false
	end
	return prev.n >= PULSE_REPEAT_CAP
end

local function notePulseBody(body)
	if type(body) ~= "string" or body == "" or not zoneKey then
		return
	end
	for rec in string_gmatch(body, "[^;]+") do
		local gsText, resText, hex = string_match(rec, "^%a+:(%d+):%d+:(%d+):%d+:([0-9A-Fa-f]+)$")
		local gs = tonumber(gsText)
		local res = tonumber(resText)
		if gs and res and hex then
			hex = string_lower(hex)
			local key = pulseRepeatKey(hex)
			local prev = pulseRepeats[key]
			if not prev or prev.gs ~= gs or prev.res ~= res then
				pulseRepeats[key] = { gs = gs, res = res, n = 1 }
			else
				prev.n = prev.n + 1
			end
		end
	end
end

-- mode "pulse": one packed line of local scores (periodic share).
-- mode "reply": answer a zone Q (answer cap + skip ids already heard this wave).
local function sendZoneDump(mode)
	clearDump()
	if not zoneRaw or not zoneKey or not GSX.CollectZoneScores or not unixNow() then
		return
	end
	mode = mode or "reply"
	local rows = GSX.CollectZoneScores(zoneKey, true)
	if not rows or #rows == 0 then
		return
	end
	-- Most recently stored score first, so a cut line still keeps the newest.
	table.sort(rows, function(a, b)
		local as = a.seen or 0
		local bs = b.seen or 0
		if as ~= bs then
			return as > bs
		end
		return (a.unix or 0) > (b.unix or 0)
	end)
	local base = math_floor(unixNow())
	local ttl = GSX.CACHE_TTL or 300
	dumpHeader = string_format("%s#B#%s#%d#%d#", PREFIX, zoneRaw, GSX.SCORING_REVISION, base)
	dumpMode = mode
	for i = 1, #rows do
		local row = rows[i]
		local hex = hexOfGuid(row.guid)
		local age = base - math_floor(row.unix or base)
		if age < 0 then
			age = 0
		elseif age > ttl then
			age = ttl
		end
		if hex and string_match(row.name, "^%a+$") and #row.name <= MAX_NAME then
			hex = string_lower(hex)
			local include = false
			if mode == "pulse" then
				include = not pulseRepeatCapped(hex, row.gs, row.res)
			else
				include = not seenWave[hex]
			end
			if include then
				dumpRows[#dumpRows + 1] = {
					hex = hex,
					rec = string_format("%s:%d:%d:%d:%d:%s", row.name, row.gs, row.ilvl, row.res, age, hex),
				}
			end
		end
	end
	if #dumpRows == 0 then
		clearDump()
	end
end

-- One packed line. Pulse always ends after one line. Reply stops when the request has enough full answers.
local function takeDumpMessage()
	local mode = dumpMode
	if mode == "reply" then
		local i = 1
		while dumpHeader and i <= #dumpRows do
			if seenWave[dumpRows[i].hex] then
				tremove(dumpRows, i)
			else
				i = i + 1
			end
		end
	end
	if not dumpHeader or #dumpRows == 0 then
		clearDump()
		return nil
	end
	local slots = ANSWER_CAP - substantialHeard
	local maxParts = 100
	if mode == "pulse" then
		maxParts = 100
	elseif slots <= 0 then
		if sentSubstantial > 0 then
			clearDump()
			return nil
		end
		maxParts = MIN_SUBSTANTIAL - 1
	end
	local parts = {}
	local size = #dumpHeader
	local used = {}
	for n = 1, #dumpRows do
		if #parts >= maxParts then
			break
		end
		local rec = dumpRows[n].rec
		local add = #rec
		if #parts > 0 then
			add = add + 1
		end
		if size + add > MAX_PACKET then
			break
		end
		parts[#parts + 1] = rec
		used[#used + 1] = n
		size = size + add
	end
	if #parts == 0 then
		clearDump()
		return nil
	end
	for n = #used, 1, -1 do
		tremove(dumpRows, used[n])
	end
	local header = dumpHeader
	local body = table.concat(parts, ";")
	local substantial = #parts >= MIN_SUBSTANTIAL
	if mode == "pulse" then
		clearDump()
	elseif slots <= 0 or not substantial then
		clearDump()
	elseif #dumpRows == 0 then
		dumpHeader = nil
		dumpMode = nil
	end
	return header .. body, substantial, body, mode
end

local function replyDelay()
	local name = UnitName("player")
	local hash = 0
	if type(name) == "string" then
		for i = 1, #name do
			hash = hash + string.byte(name, i)
		end
	end
	return 0.35 + (hash % 8) * 0.15
end

local function scheduleZoneReply()
	local t = GetTime()
	if replyAt or (t - lastReplyAt) < REPLY_WAIT then
		return
	end
	-- Zone request wins over a pending pulse dump.
	if dumpMode == "pulse" then
		clearDump()
	end
	beginWave()
	replyAt = t + replyDelay()
end

local function tryPulse()
	local now = GetTime()
	if (now - lastPulseAt) < PULSE_INTERVAL then
		return
	end
	if not sendSlotFree() then
		return
	end
	if holdForPlayerChat() then
		return
	end
	refreshZone()
	sendZoneDump("pulse")
	-- If there was nothing local to share, avoid retrying every frame.
	if not dumpHeader then
		lastPulseAt = now
	end
	-- lastPulseAt is also stamped when a pulse line actually sends (pumpSend).
end

local function sendPayload(payload)
	if not payload or type(SendChatMessage) ~= "function" then
		return false
	end
	local lang = nil
	if type(GetDefaultLanguage) == "function" then
		lang = GetDefaultLanguage("player")
	end
	SendChatMessage(payload, "CHANNEL", lang, channelId)
	lastSendAt = GetTime()
	return true
end

local function pumpSend()
	if not running or not channelId then
		return
	end
	local haveDump = dumpHeader ~= nil and #dumpRows > 0
	if #rawQueue == 0 and not haveDump then
		return
	end
	local now = GetTime()
	if holdForPlayerChat() then
		return
	end
	if (now - lastSendAt) < SEND_GAP then
		return
	end
	if #rawQueue > 0 then
		sendPayload(tremove(rawQueue, 1))
		return
	end
	local payload, substantial, body, mode = takeDumpMessage()
	if payload then
		local sentOk = sendPayload(payload)
		if mode == "pulse" then
			lastPulseAt = GetTime()
			if sentOk then
				notePulseBody(body)
			end
		elseif mode == "reply" then
			noteSentBatch(body, substantial)
		end
	end
end

-- Kept for callers / tests. Live publishing is the 15s pulse + zone Q reply only.
function GSX.BroadcastScore()
end

local function handleBatch(msg, sender)
	if not GSX.MergeRemoteScore or not zoneKey then
		return false
	end
	local zone, rev, base, body = string_match(msg, "^" .. PREFIX .. "|B|([^|]*)|([^|]*)|([^|]*)|(.*)$")
	zone = trim(zone)
	if not zone or not body or normZone(zone) ~= zoneKey then
		return false
	end
	rev = parseInt(rev, 0, 1000000)
	base = parseInt(base, 1, 9999999999)
	if not rev or not base or rev ~= GSX.SCORING_REVISION or not acceptableStamp(base) then
		return false
	end
	noteHeardBatch(sender, body)
	local ttl = GSX.CACHE_TTL or 300
	local changed = false
	for rec in string_gmatch(body, "[^;]+") do
		local name, gs, ilvl, res, age, hex = string_match(rec, "^(%a+):(%d+):(%d+):(%d+):(%d+):([0-9A-Fa-f]+)$")
		gs = parseInt(gs, 1, MAX_GS)
		ilvl = parseInt(ilvl, 0, MAX_ILVL)
		res = parseInt(res, 0, MAX_RES)
		age = parseInt(age, 0, ttl)
		if name and #name <= MAX_NAME and gs and ilvl and res and age and hex and #hex <= 16 then
			local stamp = base - age
			if acceptableStamp(stamp) and GSX.MergeRemoteScore("0x" .. hex, name, gs, ilvl, res, stamp, zoneKey) then
				changed = true
			end
		end
	end
	return changed
end

local function handleRequest(msg)
	local zone = string_match(msg, "^" .. PREFIX .. "|Q|([^|]*)$")
	zone = trim(zone)
	if not zone or not zoneKey or normZone(zone) ~= zoneKey then
		return false
	end
	scheduleZoneReply()
	return true
end

function GSX.HandleChannelMessage(msg, sender, channelString, channelName)
	if isSelf(sender) then
		return false
	end
	msg = extractPayload(msg)
	if not msg then
		return false
	end
	refreshZone()
	local cmd = string_match(msg, "^" .. PREFIX .. "|([^|]*)")
	if cmd == "B" then
		return handleBatch(msg, sender)
	end
	if cmd == "Q" then
		return handleRequest(msg)
	end
	local packet = parseUpdate(msg)
	if not packet or not GSX.MergeRemoteScore then
		return false
	end
	return GSX.MergeRemoteScore(packet.guid, packet.name, packet.gs, packet.ilvl, packet.res, packet.stamp, zoneKey) and true or false
end

local function onNotice(...)
	local notice, _, _, channelString, _, _, _, _, channelName = ...
	if notice ~= "YOU_JOINED" and notice ~= "YOU_CHANGED" and notice ~= "YOU_LEFT" then
		return
	end
	if not isSyncChannel(channelString, channelName) then
		return
	end
	if notice == "YOU_LEFT" then
		channelId = nil
		worldAt = nil
		joinChannel()
		return
	end
	settleChannel()
end

local function onEvent(self, event, ...)
	if event == "PLAYER_LOGOUT" then
		GSX.StopChannelSync()
		return
	end
	if event == "CHAT_MSG_CHANNEL" then
		local msg, sender, _, channelString, _, _, _, _, channelName = ...
		GSX.HandleChannelMessage(msg, sender, channelString, channelName)
		return
	end
	if not running then
		return
	end
	if event == "CHAT_MSG_CHANNEL_NOTICE" then
		onNotice(...)
		return
	end
	if event == "PLAYER_ENTERING_WORLD" or event == "ZONE_CHANGED_NEW_AREA" then
		worldAt = nil
	end
	syncZone(true)
end

local function onUpdate(self, elapsed)
	if not running then
		return
	end
	elapsed = elapsed or 0
	if not channelId then
		joinElapsed = joinElapsed + elapsed
		if joinElapsed >= JOIN_RETRY then
			joinElapsed = 0
			joinChannel()
		end
	else
		hideElapsed = hideElapsed + elapsed
		if hideElapsed >= 10 then
			hideElapsed = 0
			if not readChannelId() then
				channelId = nil
				joinChannel()
			end
		end
	end
	zoneElapsed = zoneElapsed + elapsed
	if zoneElapsed >= ZONE_POLL then
		zoneElapsed = 0
		syncZone(true)
	end
	if replyAt and GetTime() >= replyAt then
		-- Wait until the send path is free; zone Q may interrupt a pending pulse.
		-- Also wait out the player-chat hold so a reply is not sent while the player is typing.
		if holdForPlayerChat() or #rawQueue > 0 or (GetTime() - lastSendAt) < SEND_GAP then
			replyAt = GetTime() + 0.05
		else
			replyAt = nil
			lastReplyAt = GetTime()
			if dumpMode == "pulse" then
				clearDump()
			end
			sendZoneDump("reply")
		end
	end
	tryPulse()
	pumpSend()
end

function GSX.StartChannelSync()
	if running then
		return
	end
	if GSX.IsRuntimeReady and not GSX.IsRuntimeReady() then
		return
	end
	running = true
	installFilter()
	installChatHook()
	installChannelListHook()
	refreshZone()
	lastPulseAt = GetTime()
	if zoneKey then
		requestZoneCache()
	end
	frame:SetScript("OnEvent", onEvent)
	frame:SetScript("OnUpdate", onUpdate)
	for i = 1, #CHANNEL_EVENTS do
		frame:RegisterEvent(CHANNEL_EVENTS[i])
	end
	joinChannel()
end

function GSX.StopChannelSync()
	if not running and not channelId then
		return
	end
	running = false
	for i = #rawQueue, 1, -1 do
		rawQueue[i] = nil
	end
	clearDump()
	waveUntil = 0
	substantialHeard = 0
	sentSubstantial = 0
	for hex in pairs(seenWave) do
		seenWave[hex] = nil
	end
	for key in pairs(pulseRepeats) do
		pulseRepeats[key] = nil
	end
	lastPlayerChatAt = 0
	replyAt = nil
	if channelId and LeaveChannelByName then
		pcall(LeaveChannelByName, CHANNEL_NAME)
	end
	channelId = nil
end

frame:SetScript("OnEvent", onEvent)
frame:RegisterEvent("CHAT_MSG_CHANNEL")
installFilter()
