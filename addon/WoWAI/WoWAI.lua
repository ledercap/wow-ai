-- WoWAI: talk to local coding agents (Claude Code, Codex, Grok) from inside WoW,
-- without reloading.
--
-- The WoW sandbox has no network and no file reads at runtime. Two doors remain open:
--
--   OUT ("pixel" mode): pending messages are drawn as a strip of colored squares in
--        the top-left corner of the screen until the bridge acknowledges them.
--        bridge.js screen-captures that corner and decodes it. Nothing touches the game.
--   IN:  load-on-demand addons read their files from disk at the moment they load.
--        The bridge writes the latest replies for every chat into a pool of pre-made
--        slot addons (WoWAI_S001..S200); we load a fresh slot from a timer.
--        Each slot is single-use per session; a /reload frees them all.
--   Fallback ("reload" mode): SavedVariables + Inbox.lua, a ReloadUI() per step.
--
-- Chats: each chat is its own agent session (like a separate terminal) with its own
-- folder, agent, history and pending message. The bridge runs them in parallel.
-- Everything here is plain addon API. No automation, no memory reading.

local ADDON_NAME = ...
local WoWAI = {}
_G.WoWAI = WoWAI
local Codec = WoWAI_Codec

local DEFAULT_CWD = "" -- empty = the bridge's configured defaultCwd
local MAX_HISTORY = 200
local MAX_CHATS = 16

local SLOT_COUNT = 200
local SLOT_PREFIX = "WoWAI_S"
local ACT_MAX = 60 -- heartbeat files per message (act/NNN/01..60.wav)
local PRESENCE_MAX = 2000 -- presence/0001..2000.wav, one flipped by the bridge every 30 s
local STRIP_TRIES = 3 -- re-show an unacknowledged message this many times before falling back
local CELL, CELLS_PER_ROW, MAX_ROWS = 4, 200, 48
local STRIP_SECONDS = 40 -- max per message; it leaves the strip as soon as the bridge acknowledges
local POLL_SCHEDULE = { 5, 10, 16, 24, 34, 46, 60, 80, 100, 130, 160, 200, 240, 300 }
local POLL_TAIL = 60
local TICK_SECONDS = 2
local CONNECT_WAIT = 15 -- seconds the Connect button waits for the bridge before giving up
local IDLE_POLL_SECONDS = 600 -- without the sound channel, spend one slot this often while idle to check the bridge
local SLOTS_LOW = 15 -- say so once when this many reply slots are left in the session
local RS, US = "\30", "\31" -- record / unit separators in the strip payload

local db
local ui = {}
-- Transport state for this UI session. outbound[id] = { chat, cwd, flags, text, sentAt, acked }
local run = { outbound = {} }

-- Shared window backdrop. Declared up here because ShowCopy (rendering section)
-- uses it too: a later `local` would be invisible there and resolve to a nil global.
--
-- The look: Blizzard's own dialog frame (the heavy metal-and-gold border, the
-- header plate, the red panel buttons) around dark, see-through surfaces, in
-- the player's faction colours: blood red and iron for the Horde, blue and
-- gold for the Alliance, with the faction crest in the header and, faintly,
-- behind the transcript. Everything is painted from THEME through Skin.
local THEME = {
	window = { 0.035, 0.030, 0.030 }, -- menus, the mini bar
	well   = { 0.000, 0.000, 0.000 }, -- sunken, see-through areas: chat list, input box
	raised = { 0.100, 0.080, 0.075 }, -- chips
	edge   = { 0.480, 0.400, 0.300 }, -- bronze: inner borders
	frame  = { 0.820, 0.670, 0.360 }, -- gold: menus and the mini bar
	gold   = { 1.000, 0.820, 0.300 },
	accent = { 0.850, 0.160, 0.110 }, -- the faction colour (see ApplyFaction): selection, glows
	danger = { 0.860, 0.260, 0.220 },
	crest  = "Interface\\TargetingFrame\\UI-PVP-Horde",
}

-- The window itself: the dialog border every WoW popup wears, over the dark dialog fill.
local DIALOG_BACKDROP = {
	bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
	edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
	tile = true, tileSize = 32, edgeSize = 32,
	insets = { left = 11, right = 12, top = 12, bottom = 11 },
}

-- The rounded backdrop at a given edge thickness (16 = a window, 9 = a chip).
local BACKDROPS = {}
local function RoundedBackdrop(edge)
	local b = BACKDROPS[edge]
	if not b then
		local inset = math.max(2, math.floor(edge / 4 + 0.5))
		b = {
			bgFile = "Interface\\Buttons\\WHITE8x8",
			edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
			tile = true, tileSize = 16, edgeSize = edge,
			insets = { left = inset, right = inset, top = inset, bottom = inset },
		}
		BACKDROPS[edge] = b
	end
	return b
end
local BACKDROP = RoundedBackdrop(16)

-- Paint a BackdropTemplate frame: a THEME surface at some opacity, inside a
-- rounded border of a THEME colour.
local function Skin(frame, surface, alpha, edge, size)
	local c, e = THEME[surface] or THEME.window, THEME[edge or "edge"] or THEME.edge
	frame:SetBackdrop(size and RoundedBackdrop(size) or BACKDROP)
	frame:SetBackdropColor(c[1], c[2], c[3], alpha or 1)
	frame:SetBackdropBorderColor(e[1], e[2], e[3], 1)
end

-- A colour ramp on a texture: (r, g, b) from alpha a1 to a2, bottom to top or
-- left to right. The gradient call changed between clients; with neither, the
-- texture is simply filled at the mean.
local function Gradient(tex, orientation, r, g, b, a1, a2)
	tex:SetColorTexture(1, 1, 1, 1)
	local ok = pcall(function() tex:SetGradient(orientation, CreateColor(r, g, b, a1), CreateColor(r, g, b, a2)) end)
	if not ok then ok = pcall(function() tex:SetGradientAlpha(orientation, r, g, b, a1, r, g, b, a2) end) end
	if not ok then tex:SetColorTexture(r, g, b, (a1 + a2) / 2) end
end

-- The soft glow the quest log puts behind a selected line.
local function Glow(tex, r, g, b, a)
	tex:SetTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight")
	tex:SetBlendMode("ADD")
	tex:SetVertexColor(r, g, b, a)
end

-- Blizzard's red panel button with gold lettering: nothing says WoW more.
local function MakeButton(parent, label, width, onClick)
	local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
	b:SetSize(width, 22)
	b:SetText(label)
	b:SetScript("OnClick", onClick)
	return b
end

-- Make a square texture a disc (status dots), where the client can mask textures.
local function Round(tex)
	pcall(function()
		local mask = tex:GetParent():CreateMaskTexture()
		mask:SetTexture("Interface\\CharacterFrame\\TempPortraitAlphaMask", "CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
		mask:SetAllPoints(tex)
		tex:AddMaskTexture(mask)
	end)
end

-- The assistant bubble is labelled with the agent that wrote it (see AgentName).
local ROLE_STYLE = {
	user      = { label = "You",    color = { 0.49, 0.78, 1.00 }, bg = { 0.07, 0.15, 0.28, 0.62 } },
	assistant = { label = "AI",     color = { 1.00, 0.82, 0.25 }, bg = { 0.13, 0.10, 0.05, 0.58 } },
	system    = { label = "System", color = { 0.62, 0.62, 0.62 }, bg = { 0.09, 0.09, 0.10, 0.45 } },
}

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function ToHex(s)
	return (s:gsub(".", function(c)
		return string.format("%02x", c:byte())
	end))
end

-- Record fields use control characters as separators, so keep them out of the wire format.
local function Wire(s)
	local value = tostring(s or "")
	return (value:gsub("[\30\31]", " "))
end

-- EditBoxes do not render UI escape sequences, so just make pipes harmless.
local function Display(s)
	return (tostring(s or ""):gsub("|", "¦"))
end

local function Trim(s)
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Text is cut on whole UTF-8 characters: a cut through a multibyte letter shows
-- as a broken glyph in the window and the game chat, and reaches the agent as
-- invalid UTF-8.

-- The first n characters of s.
local function Utf8Head(s, n)
	local count = 0
	for i = 1, #s do
		local b = s:byte(i)
		if b < 128 or b >= 192 then
			count = count + 1
			if count > n then return s:sub(1, i - 1) end
		end
	end
	return s
end

-- At most n bytes of s, backed off to the start of a character.
local function Utf8CutBytes(s, n)
	if #s <= n then return s end
	while n > 0 do
		local b = s:byte(n + 1)
		if b < 128 or b >= 192 then break end
		n = n - 1
	end
	return s:sub(1, n)
end
WoWAI.Utf8CutBytes = Utf8CutBytes -- for the tests

local function FmtDur(sec)
	sec = math.floor(sec or 0)
	if sec < 60 then return sec .. "s" end
	if sec < 3600 then return math.floor(sec / 60) .. "m" .. string.format("%02d", sec % 60) .. "s" end
	return math.floor(sec / 3600) .. "h" .. string.format("%02d", math.floor(sec / 60) % 60) .. "m"
end

-- Last path component of a folder, for labels.
local function FolderName(cwd)
	local name = tostring(cwd or ""):gsub("[\\/]+$", ""):match("([^\\/]+)$")
	return name or ""
end

-- The folder a chat works in: its own, or the bridge's default (the folder the
-- bridge was started from), which the bridge reports in every slot file.
local function ChatFolder(c)
	if c and c.cwd ~= "" then return c.cwd end
	return run.bridgeCwd or ""
end

-- Agents are named by id as the bridge knows them ("claude", "codex", "grok");
-- the bridge lists the ones it has, and its default, in every slot file. A chat
-- with no agent of its own runs on the bridge's default.
local AGENT_NAMES = { claude = "Claude", codex = "Codex", grok = "Grok", agy = "Antigravity", hermes = "Hermes" }

local function AgentName(id)
	id = tostring(id or "")
	if id == "" then return "AI" end
	return AGENT_NAMES[id] or (id:sub(1, 1):upper() .. id:sub(2))
end

local function ChatAgent(c)
	if c and c.agent and c.agent ~= "" then return c.agent end
	return run.bridgeAgent or ""
end

local function ChatAgentName(c)
	return AgentName(ChatAgent(c))
end

-- The name to show on a reply: the agent the bridge says wrote it, else the chat's.
local function ReplyAgentName(c, agent)
	if agent and agent ~= "" then return AgentName(agent) end
	return ChatAgentName(c)
end

local function Contains(list, v)
	for _, x in ipairs(list or {}) do
		if x == v then return true end
	end
	return false
end

-- The window wears the colours of the character's faction. Called once, before
-- the UI is built; without a faction (or on a neutral character) it stays Horde red.
-- The colours follow the character's faction unless the crest in the header
-- was clicked to wear the other side's (db.settings.faction; nil = the character's).
local function ThemeFaction()
	local own = UnitFactionGroup and UnitFactionGroup("player")
	local chosen = db and db.settings and db.settings.faction
	return (chosen == "Alliance" or chosen == "Horde") and chosen or (own == "Alliance" and "Alliance" or "Horde")
end

local function ApplyFaction()
	if ThemeFaction() == "Alliance" then
		THEME.accent = { 0.300, 0.560, 1.000 }
		THEME.crest = "Interface\\TargetingFrame\\UI-PVP-Alliance"
		ROLE_STYLE.user.color = { 0.49, 0.78, 1.00 }
		ROLE_STYLE.user.bg = { 0.07, 0.15, 0.28, 0.62 }
	else
		THEME.accent = { 0.850, 0.160, 0.110 }
		THEME.crest = "Interface\\TargetingFrame\\UI-PVP-Horde"
		ROLE_STYLE.user.color = { 1.00, 0.50, 0.42 }
		ROLE_STYLE.user.bg = { 0.26, 0.05, 0.04, 0.62 }
	end
end

-- Model and effort. The bridge says in every slot file what each agent runs on
-- by default and what it can be switched to (`info`); a chat with none of its
-- own runs on that. Both ride on each message as "model=" / "effort=" flags.
local EFFORTS = { "low", "medium", "high", "xhigh", "max" }

local function AgentInfo(agent)
	local info = run.bridgeInfo and run.bridgeInfo[agent or ""]
	return type(info) == "table" and info or nil
end

-- The model / effort a chat's next message runs with, and whether it is the
-- chat's own choice (true) or the bridge's default for its agent (false).
local function ChatModel(c)
	if c and c.model and c.model ~= "" then return c.model, true end
	local info = AgentInfo(ChatAgent(c))
	return (info and type(info.model) == "string" and info.model) or "", false
end

local function ChatEffort(c)
	if c and c.effort and c.effort ~= "" then return c.effort, true end
	local info = AgentInfo(ChatAgent(c))
	return (info and type(info.effort) == "string" and info.effort) or "", false
end

-- "claude-fable-5-2" reads better as "fable-5-2" on a label.
local function ShortModel(model)
	return (tostring(model or ""):gsub("^claude%-", ""))
end

-- "fable-5-2 · high" for labels; "" when neither is known.
local function RunsOn(model, effort)
	local parts = {}
	if model and model ~= "" then parts[#parts + 1] = ShortModel(model) end
	if effort and effort ~= "" then parts[#parts + 1] = effort end
	return table.concat(parts, " · ")
end

-- The flag tokens every message of a chat carries: its own agent, model and effort.
local function ChatFlagTokens(c, tokens)
	tokens = tokens or {}
	if c.agent and c.agent ~= "" then table.insert(tokens, "agent=" .. c.agent) end
	if c.model and c.model ~= "" then table.insert(tokens, "model=" .. c.model) end
	if c.effort and c.effort ~= "" then table.insert(tokens, "effort=" .. c.effort) end
	return tokens
end

-- First few words of a message, as a chat title.
local function AutoTitle(text)
	local words = {}
	for w in tostring(text or ""):gmatch("%S+") do
		w = w:gsub("^[%p]+", ""):gsub("[%p]+$", "")
		if w ~= "" then
			table.insert(words, w)
			if #words >= 5 then break end
		end
	end
	local title = table.concat(words, " ")
	local cut = Utf8Head(title, 24)
	if cut ~= title then title = cut:gsub("%s+%S*$", "") end
	if title == "" then return nil end
	-- Capitalize the whole first character: the client's string.upper handles a
	-- UTF-8 letter ("где" gives "ГДЕ") but garbles its lone first byte ("□де").
	local first = Utf8Head(title, 1)
	return first:upper() .. title:sub(#first + 1)
end

local function NewId()
	return string.format("%x%04x", time() % 0xFFFFFF, math.random(0, 0xFFFF))
end

local function FindChat(id)
	for i, c in ipairs(db.chats) do
		if c.id == id then return c, i end
	end
end

local function ActiveChat()
	return FindChat(db.activeChat)
end

local function AddChat(name, cwd)
	if #db.chats >= MAX_CHATS then return nil end
	local current = ActiveChat()
	local c = {
		id = NewId(),
		name = name or ("Chat " .. (#db.chats + 1)),
		cwd = cwd or (current and current.cwd) or DEFAULT_CWD,
		agent = (current and current.agent) or "",
		model = (current and current.model) or "",
		effort = (current and current.effort) or "",
		history = {},
		unread = 0,
		created = time(),
	}
	table.insert(db.chats, c)
	return c
end

local function AnyPending()
	for _, c in ipairs(db.chats) do
		if c.pendingId then return true end
	end
	return false
end

local function InitDB()
	WoWAIDB = WoWAIDB or {}
	db = WoWAIDB
	db.settings = db.settings or {}
	local s = db.settings
	if s.autoRefresh == nil then s.autoRefresh = true end
	if s.signal == nil then s.signal = true end
	if s.context == nil then s.context = true end -- tell the agent about the character, zone, etc.
	-- How much of each reply to print in the game chat. "summary" (the agent's
	-- closing TL;DR lines) replaced "full" as the default; an install that still
	-- has the old default saved moves over once, any other choice is kept.
	if not s.echoV2 then
		s.echoV2 = true
		if s.echo == "full" then s.echo = "summary" end
	end
	s.echo = s.echo or "summary"
	s.mode = s.mode or "pixel"
	s.interval = s.interval or 20
	s.cwd = s.cwd or DEFAULT_CWD
	s.width = s.width or 780
	s.height = s.height or 500
	-- /r taking over the game's chat box replaces methods on Blizzard's edit box,
	-- which taints it: slash commands typed there that do protected things
	-- (/cast, /use, /target) can then be blocked. So it is opt-in (/wow-ai rkey on).
	if s.replyHook == nil then s.replyHook = false end
	if s.combatHide == nil then s.combatHide = true end -- collapse to the mini bar while in combat
	if s.yield == nil then s.yield = true end -- collapse when an NPC panel opens underneath
	if s.markdown == nil then s.markdown = true end -- render replies' markdown instead of showing it raw
	db.lastSeq = db.lastSeq or 0
	-- Chats deleted in game that the bridge hasn't confirmed forgetting yet.
	db.forget = db.forget or {}
	-- Identifies this counter's lifetime. If the saved data is ever reset, a new
	-- session lets the bridge tell "message #1 again" from "message #1, already done".
	if not db.session then
		db.session = string.format("%x%04x%04x", time() % 0xFFFFFF, math.random(0, 0xFFFF), math.random(0, 0xFFFF))
	end
	if not db.chats then
		-- Migrate the single-chat layout into the first chat.
		db.chats = {}
		local c = {
			id = NewId(),
			name = "Chat 1",
			cwd = s.cwd,
			history = db.history or {},
			pendingId = db.pendingId,
			unread = db.unread or 0,
			draft = db.draft,
			created = time(),
		}
		table.insert(db.chats, c)
		db.activeChat = c.id
		db.history, db.pendingId, db.unread, db.draft = nil, nil, nil, nil
	end
	if #db.chats == 0 then AddChat() end
	if not FindChat(db.activeChat) then db.activeChat = db.chats[1].id end
	-- Chats from before agents had names: replies were stored with role "claude".
	for _, c in ipairs(db.chats) do
		c.agent = c.agent or ""
		c.model = c.model or ""
		c.effort = c.effort or ""
		for _, m in ipairs(c.history or {}) do
			if m.role == "claude" then m.role, m.agent = "assistant", m.agent or "claude" end
		end
	end
end

local function AddHistory(chat, role, text, id, denied, agent, macros, model, effort)
	if model == "" then model = nil end
	if effort == "" then effort = nil end
	table.insert(chat.history, { role = role, text = text, id = id, t = time(), denied = denied, agent = agent, macros = macros, model = model, effort = effort })
	while #chat.history > MAX_HISTORY do
		table.remove(chat.history, 1)
	end
end

local function SlotName(i)
	return string.format("%s%03d", SLOT_PREFIX, i)
end

local function SlotNumber(id)
	return ((id - 1) % SLOT_COUNT) + 1
end

---------------------------------------------------------------------------
-- Reload plumbing (fallback path)
---------------------------------------------------------------------------

local function SafeReload()
	if InCombatLockdown() then
		WoWAI.reloadAfterCombat = true
		if ui.status then
			ui.status:SetText("In combat - will reload as soon as it ends")
		end
		return
	end
	ReloadUI()
end

-- ReloadUI() only works from a hardware event (a keypress or click), never from
-- a timer. So the automatic reload piggybacks on the player's own next keypress
-- once the interval has elapsed. The key still reaches the game normally.
local keyCatcher = CreateFrame("Frame", "WoWAIKeyCatcher", UIParent)
keyCatcher:Hide()
keyCatcher:EnableKeyboard(true)
keyCatcher:SetScript("OnKeyDown", function(self, key)
	if db and AnyPending() and db.settings.autoRefresh
		and GetTime() >= (WoWAI.nextAutoRefresh or 0)
		and not InCombatLockdown() then
		self:Hide()
		ReloadUI()
	end
end)

-- Arm the keypress reload. Reload mode only: that is the transport the player
-- chose, and a reload per step is how it works. In pixel mode a problem (slot
-- pool used up, slots disabled, bridge away) never reloads the UI by itself:
-- a reload on some unrelated keypress closes whatever was open (an NPC's
-- gossip, vendor or quest panel, the map). The status line says what is wrong
-- and the Reload button is there for when the player wants it.
function WoWAI.ArmAutoRefresh()
	keyCatcher:Hide()
	if not AnyPending() or not db.settings.autoRefresh then return end
	if db.settings.mode == "pixel" then return end
	-- Propagation can't be changed in combat. Never show the catcher without it,
	-- or it would eat every keypress. PLAYER_REGEN_ENABLED re-arms after combat.
	if not keyCatcher.propagates then
		if InCombatLockdown() or not keyCatcher.SetPropagateKeyboardInput then return end
		keyCatcher:SetPropagateKeyboardInput(true)
		keyCatcher.propagates = true
	end
	WoWAI.nextAutoRefresh = GetTime() + db.settings.interval
	keyCatcher:Show()
end

---------------------------------------------------------------------------
-- Pixel strip (out)
---------------------------------------------------------------------------

local strip
local cellPool = {}

local function EnsureStrip()
	if strip then return strip end
	strip = CreateFrame("Frame", "WoWAIStrip", UIParent)
	strip:SetFrameStrata("TOOLTIP")
	strip:SetFrameLevel(10000)
	-- Scale so that one UI unit is exactly one physical pixel (see Blizzard's PixelUtil).
	local physH = 1080
	if GetPhysicalScreenSize then
		local _, h = GetPhysicalScreenSize()
		physH = h or physH
	end
	if strip.SetIgnoreParentScale then strip:SetIgnoreParentScale(true) end
	strip:SetScale(768 / physH)
	strip:SetPoint("TOPLEFT", UIParent, "TOPLEFT", 0, 0)
	strip:SetSize(CELLS_PER_ROW * CELL, MAX_ROWS * CELL)
	strip:Hide()
	return strip
end

local function HideStrip()
	if strip then strip:Hide() end
	run.stripShown = nil
end

local function ShowStrip(id, payload)
	local cells = Codec.Encode(id % 65536, payload)
	local s = EnsureStrip()
	local rows = math.ceil(#cells / CELLS_PER_ROW)
	local total = rows * CELLS_PER_ROW
	for i = 1, total do
		local t = cellPool[i]
		if not t then
			t = s:CreateTexture(nil, "OVERLAY")
			t:SetSize(CELL, CELL)
			local c = (i - 1) % CELLS_PER_ROW
			local r = math.floor((i - 1) / CELLS_PER_ROW)
			t:SetPoint("TOPLEFT", s, "TOPLEFT", c * CELL, -r * CELL)
			cellPool[i] = t
		end
		local cr, cg, cb = Codec.CellColor(cells[i] or 0)
		t:SetColorTexture(cr, cg, cb, 1)
		t:Show()
	end
	for i = total + 1, #cellPool do
		cellPool[i]:Hide()
	end
	s:Show()
	run.stripShown = true
end

-- Record: session, chat, id, cwd, flags, name, [context,] text. Several records
-- per frame. The context field is only present when the flags carry "c", so the
-- bridge can tell it from a separator inside the text.
local function RecordFor(id, rec)
	local flags = Wire(rec.flags)
	local fields = { Wire(db.session), Wire(rec.chat), tostring(id), Wire(rec.cwd), flags, Wire(rec.name) }
	if rec.ctx ~= nil then
		fields[5] = flags == "" and "c" or (flags .. ";c")
		table.insert(fields, Wire(rec.ctx))
	end
	table.insert(fields, Wire(rec.text))
	return table.concat(fields, US)
end

-- Redraw the strip from every outbound message the bridge hasn't acknowledged.
local function RefreshStrip()
	local ids = {}
	for id, rec in pairs(run.outbound) do
		if not rec.acked then table.insert(ids, id) end
	end
	if #ids == 0 then
		HideStrip()
		return
	end
	table.sort(ids)
	-- Newest first; drop the oldest if the frame would overflow.
	local parts, size, latest = {}, 0, ids[#ids]
	for i = #ids, 1, -1 do
		local r = RecordFor(ids[i], run.outbound[ids[i]])
		if size + #r + 1 > Codec.MAX_PAYLOAD then break end
		table.insert(parts, 1, r)
		size = size + #r + 1
	end
	ShowStrip(latest, table.concat(parts, RS))
end

---------------------------------------------------------------------------
-- Signals and slots (in)
---------------------------------------------------------------------------

-- Optional cheap poll: whether PlaySoundFile would play a .wav the bridge writes
-- (sig/NNN.wav when reply NNN is ready, ack/, act/, presence/). This client only
-- plays a file that was on disk when the game started, plays it while it is on
-- disk, keeps it playable until the game restarts once it has played, and plays
-- an empty file too. So the bridge keeps every file on disk between game
-- sessions, moves them all aside once the game is up ("arms" them) and writes one
-- back to raise it; each file is one signal per game session (bridge/signals.js).
-- Nothing is asked about until a slot written since this login says the files
-- are armed: asking about a file still on disk would make it read as raised for
-- the rest of the session. Self-disables if it misbehaves.
local signalAvailable = type(PlaySoundFile) == "function"
local signalStats = { checks = 0, hits = 0, lastHit = nil }

local function SignalPath(kind, id)
	return string.format("Interface\\AddOns\\WoWAI\\%s\\%03d.wav", kind, SlotNumber(id))
end

-- Asks the client, whatever the arming: only the self-test calls this directly.
local function Playable(path)
	signalStats.checks = signalStats.checks + 1
	local ok, willPlay, handle = pcall(PlaySoundFile, path, "Master")
	if not ok then
		signalAvailable = false
		signalStats.error = tostring(willPlay)
		return false
	end
	if willPlay and handle then pcall(StopSound, handle) end
	if willPlay then
		signalStats.hits = signalStats.hits + 1
		signalStats.lastHit = GetTime()
	end
	return willPlay and true or false
end

local function SoundValid(path)
	if not run.signalsArmed or not signalAvailable or not db.settings.signal then return false end
	return Playable(path)
end

local function CheckSignal(kind, id)
	if run.signalUnreliable or (run.spent and run.spent[kind .. id]) then return false end
	return SoundValid(SignalPath(kind, id))
end

-- A record about to go up: if a file it will be signalled through already reads
-- as raised, an earlier record with the same slot number used it this game
-- session (ids wrap at SLOT_COUNT), and it would answer at once. Not trusted for
-- this record, which then waits for its slot checks instead.
local function NoteSpent(id)
	for _, kind in ipairs({ "ack", "sig" }) do
		if SoundValid(SignalPath(kind, id)) then
			run.spent = run.spent or {}
			run.spent[kind .. id] = true
		end
	end
end

-- Heartbeat: the bridge flips act/NNN/kk.wav for the k-th action of message NNN.
local function ActPath(id, k)
	return string.format("Interface\\AddOns\\WoWAI\\act\\%03d\\%02d.wav", SlotNumber(id), k)
end

local function StartActivity(chat, id)
	local a = { next = 1, count = 0, startedAt = GetTime() }
	-- The bridge can't have written anything yet, so a valid first file means the
	-- client cached this slot number's files from an earlier use: don't trust them.
	if SoundValid(ActPath(id, 1)) then a.unreliable = true end
	run.act = run.act or {}
	run.act[chat.id] = a
end

-- Returns true if the counter moved.
local function PollActivity(chat)
	local a = run.act and run.act[chat.id]
	if not a or a.unreliable or not chat.pendingId then return false end
	local moved = false
	for _ = 1, 3 do
		if a.next > ACT_MAX then break end
		if not SoundValid(ActPath(chat.pendingId, a.next)) then break end
		a.count = a.count + 1
		a.next = a.next + 1
		a.last = GetTime()
		moved = true
	end
	return moved
end

-- Bridge presence. Evidence the bridge is alive comes from several places:
-- presence beats, acks, slot data (which carries the bridge's clock), replies.
local function NotedBridge(at)
	at = at or GetTime()
	if not run.bridgeSeen or at > run.bridgeSeen then run.bridgeSeen = at end
	run.pixelFailed = nil
end

local function PresencePath(k)
	return string.format("Interface\\AddOns\\WoWAI\\presence\\%04d.wav", k)
end

-- Valid presence files form a prefix 1..k, so a binary search finds the head.
local function FindPresenceHead()
	local lo, hi = 0, PRESENCE_MAX
	while lo < hi do
		local mid = math.ceil((lo + hi) / 2)
		if SoundValid(PresencePath(mid)) then lo = mid else hi = mid - 1 end
	end
	return lo
end

-- Whether the 30-second presence beats can reach us: the files armed for this
-- game session and the self-test passed, and beats left (a session has
-- PRESENCE_MAX, about 16 hours). When they can't (or signal checks are turned
-- off), the only evidence of the bridge is a slot read: the idle poll below and
-- the replies themselves.
local function PresenceWorks()
	return signalAvailable and db ~= nil and db.settings.signal and run.signalsArmed ~= nil
		and not (run.presence and run.presence.last >= PRESENCE_MAX)
end

local function PollPresence()
	if not PresenceWorks() then return end
	run.presence = run.presence or { last = FindPresenceHead() }
	local p = run.presence
	for _ = 1, 3 do
		if p.last >= PRESENCE_MAX then break end
		local k = p.last + 1
		if not SoundValid(PresencePath(k)) then break end
		p.last = k
		p.beats = (p.beats or 0) + 1
		NotedBridge()
	end
end

-- Returns state ("ok" | "stale" | "down" | "unknown"), a color and a description.
-- With presence beats the bridge is heard from every 30 s, so 90 s of silence is
-- suspicious. Without them the addon only hears from it every IDLE_POLL_SECONDS,
-- so the windows have to be wider or the light could never stay green between
-- messages and every reply would be followed by a Reconnect.
function WoWAI.BridgeState()
	local seen = run.bridgeSeen
	if not seen then
		return "unknown", 0.6, 0.6, 0.6, "Bridge: not seen yet this session"
	end
	local age = GetTime() - seen
	local okFor, staleFor = 90, 300
	if not PresenceWorks() then
		okFor, staleFor = IDLE_POLL_SECONDS + 120, IDLE_POLL_SECONDS * 2 + 120
	end
	if age < okFor then
		return "ok", 0.2, 0.9, 0.3, "Bridge: connected (seen " .. FmtDur(age) .. " ago)"
	elseif age < staleFor then
		return "stale", 0.95, 0.8, 0.2, "Bridge: last seen " .. FmtDur(age) .. " ago"
	end
	return "down", 0.9, 0.25, 0.25, "Bridge: not seen for " .. FmtDur(age) .. " - is the bridge running?"
end

-- Same icons the friends list uses for online / away / busy / offline.
local STATE_ICON = {
	ok = "Interface\\FriendsFrame\\StatusIcon-Online",
	stale = "Interface\\FriendsFrame\\StatusIcon-Away",
	down = "Interface\\FriendsFrame\\StatusIcon-DnD",
	unknown = "Interface\\FriendsFrame\\StatusIcon-Offline",
}

function WoWAI.UpdateDot()
	local state, _, _, _, tip = WoWAI.BridgeState()
	if run.pixelFailed then state = "down" end
	if not signalAvailable and signalStats.selftest then
		tip = tip .. "\n(sound-file channel unavailable: " .. signalStats.selftest .. "; using slot checks only)"
	end
	for _, dot in ipairs({ ui.dot, ui.miniDot }) do
		if dot then
			dot:SetTexture(STATE_ICON[state] or STATE_ICON.unknown)
			dot.tip = tip
		end
	end
end

-- Connected = the bridge has been seen recently. In pixel mode, sending needs this;
-- until then the Connect button takes the Send button's place. The reload
-- transport has no idea whether the bridge is there, so it never gates.
function WoWAI.IsConnected()
	if not db or db.settings.mode ~= "pixel" then return true end
	return WoWAI.BridgeState() == "ok" and not run.pixelFailed
end

-- Connect button: say hello to the bridge (it acks, refreshes the slots and
-- offers a restore), ignoring SayHello's throttle so a click always does something.
function WoWAI.Connect()
	if db.settings.mode ~= "pixel" then
		SafeReload()
		return
	end
	run.lastHelloAt = nil
	run.pixelFailed = nil
	run.connectFailed = nil
	run.connectingAt = GetTime()
	WoWAI.SayHello()
end

-- One word for the connection state, so Tick can tell when it changed.
local function ConnectionKey()
	if WoWAI.IsConnected() then return "ok" end
	if run.connectingAt then return "connecting" end
	if run.connectFailed then return "failed" end
	return WoWAI.BridgeState()
end

-- Called every tick: time out a Connect attempt, and redraw when the state flips
-- (light, button, status line, placeholder) without redrawing every tick.
function WoWAI.CheckConnection()
	if run.connectingAt then
		if WoWAI.IsConnected() then
			run.connectingAt, run.connectFailed = nil, nil
			-- A message typed while disconnected goes out now, without a second click,
			-- as long as the same chat is still in front and free.
			local queued = run.sendOnConnect
			run.sendOnConnect = nil
			local c = queued and ActiveChat()
			if c and c.id == queued.chat and not c.pendingId then
				if ui.input and Trim(ui.input:GetText() or "") == queued.text then ui.input:SetText("") end
				WoWAI.Send(queued.text, queued.allow)
			end
		elseif GetTime() - run.connectingAt > CONNECT_WAIT then
			run.connectingAt, run.connectFailed = nil, true
			run.sendOnConnect = nil -- the text is still in the box
		end
	elseif run.connectFailed and WoWAI.IsConnected() then
		run.connectFailed = nil
	end
	local key = ConnectionKey()
	if key ~= run.connKey then
		run.connKey = key
		WoWAI.Render()
	end
end

-- Swap Send and Connect depending on the state; part of UpdateStatus.
function WoWAI.UpdateConnect()
	if not ui.connect or not ui.send then return end
	local connected = WoWAI.IsConnected()
	ui.send:SetShown(connected)
	ui.connect:SetShown(not connected)
	if connected then return end
	if run.connectingAt then
		ui.connect:SetText("Connecting...")
		ui.connect:Disable()
	else
		ui.connect:SetText(WoWAI.BridgeState() == "stale" and "Reconnect" or "Connect")
		ui.connect:Enable()
	end
end

-- Prove the channel works this game session before trusting it for presence,
-- heartbeats and readiness signals: ctl/off.wav, moved aside when the bridge
-- armed the files, must read as off, and ctl/on-N.wav, written right after,
-- as on. Which ON file alternates with each arm, so a game started while the
-- files were still armed (not put back since the last session) fails here.
local function SelfTestSignals(on)
	signalAvailable = type(PlaySoundFile) == "function"
	if not signalAvailable then
		signalStats.selftest = "PlaySoundFile missing"
		return
	end
	local offPlays = Playable("Interface\\AddOns\\WoWAI\\ctl\\off.wav")
	local onPlays = signalAvailable and Playable(string.format("Interface\\AddOns\\WoWAI\\ctl\\on-%d.wav", on))
	if not signalAvailable then
		signalStats.selftest = "PlaySoundFile failed"
	elseif offPlays then
		signalAvailable = false
		signalStats.selftest = "a file the bridge moved aside still reports as playable"
	elseif not onPlays then
		signalAvailable = false
		signalStats.selftest = "a file the bridge wrote reports as unplayable: were the files there when the game started? Quit the game with the bridge running, then start it again"
	else
		signalStats.selftest = "passed"
	end
end

-- A slot saying the bridge armed the files for this game session. Only a slot
-- written since this login counts: one left from an earlier session, read
-- before the bridge has seen this one, would have us ask about files that are
-- all still on disk.
local function NoteSignals(data)
	local s = type(data) == "table" and data.signals
	if type(s) ~= "table" or type(s.id) ~= "string" or s.id == "" or s.id == run.signalsArmed then return end
	if type(data.now) ~= "number" or data.now < (run.loginAt or 0) then return end
	if not db.settings.signal then return end
	run.signalsArmed = s.id
	run.spent = nil
	run.presence = type(s.presence) == "number" and { last = s.presence } or nil
	SelfTestSignals(tonumber(s.on) or 0)
end

local function ActivityLine(chat)
	local a = run.act and run.act[chat.id]
	local now = GetTime()
	local started = (a and a.startedAt) or run.sentAt or now
	local s = "running " .. FmtDur(now - started)
	if a and not a.unreliable then
		s = s .. " - " .. a.count .. (a.count == 1 and " action" or " actions")
		if a.last then
			local quiet = now - a.last
			s = s .. ", last " .. FmtDur(quiet) .. " ago"
			if quiet > 120 then s = s .. " (quiet for a while - stuck? Stop ends it)" end
		elseif now - started > 60 then
			s = s .. ", no activity seen yet"
		end
	end
	return s
end

local function FreeSlot()
	for i = 1, SLOT_COUNT do
		local name = SlotName(i)
		if not C_AddOns.IsAddOnLoaded(name) then
			return name
		end
	end
end

local function ScheduleNextPoll()
	local idx = (run.polls or 0) + 1
	local t = POLL_SCHEDULE[idx]
	if not t then
		t = POLL_SCHEDULE[#POLL_SCHEDULE] + POLL_TAIL * (idx - #POLL_SCHEDULE)
	end
	run.nextPollAt = (run.sentAt or GetTime()) + t
end

local Finish -- defined below

-- The bridge has read this record: whatever game context rode on it is now
-- what the bridge knows, so later messages only carry it again if it changes.
local function NoteAcked(rec)
	rec.acked = true
	if rec.ctx ~= nil then run.contextSent = rec.ctx end
end

local function MarkAcked(id)
	local rec = run.outbound[id]
	if rec and not rec.acked then
		NoteAcked(rec)
		RefreshStrip()
	end
	NotedBridge()
end

-- Dispatch a list of reply records to the chats waiting for them.
local function ApplyReplies(replies)
	local matched = false
	for _, r in ipairs(replies or {}) do
		local c = FindChat(r.chat)
		if c and c.pendingId and r.id == c.pendingId then
			matched = true
			MarkAcked(r.id)
			local denied = type(r.denied) == "table" and #r.denied > 0 and r.denied or nil
			if r.status == "done" then
				c.last = "done"
				Finish(c, "assistant", r.text or "", denied, r.agent, r.summary, WoWAI.CleanMacros(r.macros), r.model, r.effort)
			elseif r.status == "error" then
				c.last = "error"
				Finish(c, "system", "Bridge error: " .. tostring(r.text), denied)
			elseif r.status == "stopped" then
				-- Stopped on the bridge without us asking (we clear our side when we do).
				c.last = "stopped"
				Finish(c, "system", "Stopped #" .. tostring(r.id) .. ((r.text and r.text ~= "" and r.text ~= "Stopped.") and (": " .. r.text) or "."))
			elseif r.status == "queued" then
				-- Read and waiting for a free agent slot on the bridge.
				c.queued = true
				c.progress = r.text
			elseif r.status == "working" then
				c.queued = nil
				c.progress = r.text
			end
		end
	end
	return matched
end

-- The bridge keeps every chat's transcript. After the client wipes our saved data,
-- it sends them back once, addressed to our new session token.
local function ImportRestore(r)
	if type(r) ~= "table" or r.token ~= db.session or db.restored then return end
	db.restored = true
	local added = 0
	local current = ActiveChat()
	for _, rc in ipairs(r.chats or {}) do
		-- Skip chats deleted here that the bridge hasn't been told about yet.
		if type(rc) == "table" and rc.id and not FindChat(rc.id) and not db.forget[rc.id] and #db.chats < MAX_CHATS then
			local chat = {
				id = rc.id,
				name = (rc.name and rc.name ~= "") and rc.name or ("Chat " .. (#db.chats + 1)),
				cwd = rc.cwd or DEFAULT_CWD,
				agent = "",
				model = "",
				effort = "",
				history = {},
				unread = 0,
				created = time(),
			}
			for _, m in ipairs(rc.messages or {}) do
				local role, agent = m.role, m.agent
				if role == "claude" then role, agent = "assistant", agent or "claude" end -- an older bridge's transcript
				if agent == "" then agent = nil end
				table.insert(chat.history, { role = role, text = m.text, id = m.id, t = m.t, agent = agent, model = m.model ~= "" and m.model or nil, effort = m.effort ~= "" and m.effort or nil })
			end
			-- Keep the chat we're currently using last so it stays where it was.
			table.insert(db.chats, math.max(1, #db.chats), chat)
			added = added + 1
		end
	end
	run.restoring = nil
	if added > 0 then
		if current and #current.history <= 2 then
			for _, ch in ipairs(db.chats) do
				if ch ~= current and ch.name == current.name then current.name = "New chat" end
			end
		end
		AddHistory(current, "system", "Restored " .. added .. " chat(s) from the bridge after the game reset the saved data.")
		WoWAI.RenderChatList()
	end
end

-- What every slot file (and Inbox.lua) says about the bridge itself: its default
-- folder and agent, the agents it knows and what they run on, its protocol
-- version (2 = it understands Stop, model and effort) and how busy it is.
local function NoteBridgeData(data)
	if type(data) ~= "table" then return end
	if type(data.cwd) == "string" and data.cwd ~= "" then run.bridgeCwd = data.cwd end
	if type(data.agent) == "string" and data.agent ~= "" then run.bridgeAgent = data.agent end
	if type(data.agents) == "table" and #data.agents > 0 then run.bridgeAgents = data.agents end
	run.bridgeV = type(data.v) == "number" and data.v or 0
	if type(data.info) == "table" then run.bridgeInfo = data.info end
	if type(data.parallel) == "table" then run.bridgeParallel = data.parallel end
end

local function TryLoadSlot(why)
	local name = FreeSlot()
	if not name then
		run.slotsExhausted = true
		WoWAI.ArmAutoRefresh()
		WoWAI.UpdateStatus()
		return
	end
	WoWAI_SlotData = nil
	local called, loaded, reason = pcall(C_AddOns.LoadAddOn, name)
	if not called then loaded, reason = false, tostring(loaded) end
	if not loaded then
		run.slotError = reason
		if reason == "MISSING" or reason == "DISABLED" then
			run.slotsMissing = true
			WoWAI.ArmAutoRefresh()
		end
		WoWAI.UpdateStatus()
		return
	end
	run.polls = (run.polls or 0) + 1
	run.slotsUsed = (run.slotsUsed or 0) + 1
	if SLOT_COUNT - run.slotsUsed == SLOTS_LOW then
		local active = ActiveChat()
		if active then
			AddHistory(active, "system", SLOTS_LOW .. " reply slots left this session. /wow-ai reload at a quiet moment frees all " .. SLOT_COUNT .. " (nothing is lost).")
		end
	end
	ScheduleNextPoll()
	local data = WoWAI_SlotData
	if type(data) == "table" and type(data.now) == "number" then
		-- The bridge's clock and ours are the same machine; translate to GetTime().
		NotedBridge(GetTime() - (time() - data.now))
	end
	NoteBridgeData(data)
	NoteSignals(data)
	local matched = ApplyReplies(type(data) == "table" and data.replies or nil)
	if type(data) == "table" and data.restore then ImportRestore(data.restore) end
	if type(data) == "table" and data.map and WoWAIMap then WoWAIMap.Sync(data.map) end
	if why == "signal" and not matched then
		run.signalUnreliable = true
	end
	WoWAI.Render()
end

local function Tick()
	if not db then return end
	local now = GetTime()
	PollPresence()
	-- Without presence beats, the only evidence is a slot read; spend one every
	-- IDLE_POLL_SECONDS while idle so the light still reflects reality (and stays
	-- green while the bridge is up: BridgeState allows for this interval).
	if not PresenceWorks() and db.settings.mode == "pixel" and not AnyPending()
		and now - (run.lastIdlePoll or -1e9) >= IDLE_POLL_SECONDS then
		run.lastIdlePoll = now
		TryLoadSlot("idle")
	end
	WoWAI.UpdateDot()
	WoWAI.CheckConnection()
	if db.settings.mode ~= "pixel" then return end
	local changed = false
	if run.helloPollAt and now >= run.helloPollAt then
		run.helloPollAt = nil
		TryLoadSlot("hello")
		-- Whatever that slot held, the wait is over.
		if run.restoring then
			run.restoring = nil
			WoWAI.Render()
		end
	end
	if run.restoring and now - run.restoring > 25 then
		run.restoring = nil
		WoWAI.Render()
	end
	for id, rec in pairs(run.outbound) do
		if not rec.acked and CheckSignal("ack", id) then
			NoteAcked(rec)
			changed = true
			NotedBridge()
		end
		-- A hello only needs the bridge to have been seen; it never escalates.
		-- A forget or a stop is the same, but the bridge must have been seen a moment
		-- after the record went up, so it had a chance to read it.
		if (rec.hello or rec.forget or rec.stop) and not rec.acked and run.bridgeSeen and run.bridgeSeen >= rec.sentAt + (rec.hello and 0 or 2) then
			NoteAcked(rec)
			changed = true
		end
		if rec.acked then
			if rec.forget then db.forget[rec.forget] = nil end
			run.outbound[id] = nil
			changed = true
		elseif rec.hello and now - rec.sentAt >= 20 then
			run.outbound[id] = nil
			changed = true
		elseif now - rec.sentAt >= STRIP_SECONDS then
			rec.tries = (rec.tries or 1) + 1
			if rec.tries <= STRIP_TRIES then
				-- Nobody picked it up: show it again.
				rec.sentAt = now
				changed = true
			elseif rec.forget or rec.stop then
				-- The bridge is away; db.forget keeps a forget for the next hello, and
				-- a stop has nothing left to stop.
				run.outbound[id] = nil
				changed = true
			else
				-- Nobody read it: the bridge is not running (or can't see the game
				-- window). Hand the message back instead of leaving the chat waiting.
				run.outbound[id] = nil
				run.pixelFailed = true
				changed = true
				WoWAI.FailSend(id, rec)
			end
		end
	end
	if changed then
		RefreshStrip()
		WoWAI.UpdateStatus()
	end
	if not AnyPending() then return end
	local moved = false
	for _, c in ipairs(db.chats) do
		if c.pendingId and PollActivity(c) then moved = true end
	end
	-- The chat list shows running times and last actions, so it repaints on every tick.
	if moved then WoWAI.Render() else WoWAI.RenderChatList() end
	for _, c in ipairs(db.chats) do
		if c.pendingId and CheckSignal("sig", c.pendingId) then
			TryLoadSlot("signal")
			return
		end
	end
	if run.nextPollAt and now >= run.nextPollAt then
		if WoWAI.BridgeAway() then
			-- The bridge is gone: a slot read can only come back empty, and each one
			-- is spent for the session. The presence beats say when it is back.
			run.nextPollAt = now + POLL_TAIL
			if not run.pollsPaused then
				run.pollsPaused = true
				WoWAI.UpdateStatus()
			end
		else
			run.pollsPaused = nil
			TryLoadSlot("schedule")
		end
	end
end

-- True when the presence beats work and say the bridge is not there: either it
-- went quiet, or (after a reload with a message still pending) it has not been
-- heard from at all after a few tries.
function WoWAI.BridgeAway()
	if not PresenceWorks() then return false end
	local state = WoWAI.BridgeState()
	return state == "down" or (state == "unknown" and (run.polls or 0) >= 3)
end

-- A message the bridge never picked up: take it back out of the transcript, put
-- the text back in the input box (or the chat's draft) and stop waiting.
function WoWAI.FailSend(id, rec)
	local c = rec and FindChat(rec.chat)
	if not c or c.pendingId ~= id then return end
	for i = #c.history, 1, -1 do
		if c.history[i].id == id and c.history[i].role == "user" then
			table.remove(c.history, i)
			break
		end
	end
	c.pendingId, c.progress = nil, nil
	if run.act then run.act[c.id] = nil end
	if db.outbox and db.outbox.id == id then db.outbox = nil end
	local text = rec.raw or rec.text or ""
	if db.activeChat == c.id and ui.input and Trim(ui.input:GetText() or "") == "" then
		ui.input:SetText(text)
	elseif not c.draft or c.draft == "" then
		c.draft = text
	end
	AddHistory(c, "system", "The bridge did not pick that message up (" .. STRIP_TRIES .. " tries). It is back in the input box. Check that the bridge is running (the light turns green), then send it again.")
	if not AnyPending() then keyCatcher:Hide() end
	WoWAI.Render()
end

-- Pull whatever bridge.js last wrote into Inbox.lua (the reload path).
local function ProcessInbox()
	local inbox = WoWAI_Inbox
	if type(inbox) ~= "table" then return end
	NoteBridgeData(inbox)
	ApplyReplies(inbox.replies)
	if inbox.restore then ImportRestore(inbox.restore) end
	if inbox.map and WoWAIMap then WoWAIMap.Sync(inbox.map) end
end

Finish = function(chat, role, text, denied, agent, summary, macros, model, effort)
	AddHistory(chat, role, text, chat.pendingId, denied, agent, macros, model, effort)
	chat.pendingId = nil
	chat.progress = nil
	chat.queued = nil
	if run.act then run.act[chat.id] = nil end
	NotedBridge()
	local visible = ui.frame and ui.frame:IsShown() and db.activeChat == chat.id
	if not visible then
		chat.unread = (chat.unread or 0) + 1
	end
	if not AnyPending() then
		keyCatcher:Hide()
	end
	if visible and ui.input and chat.draft and chat.draft ~= "" then
		ui.input:SetText(chat.draft)
		chat.draft = nil
	end
	WoWAI.Render()
	WoWAI.Notify(chat, text, agent, summary)
end

---------------------------------------------------------------------------
-- Game context and links
---------------------------------------------------------------------------

-- The agent only sees text, so two things about the game are spelled out for it:
-- who is asking (the character, where they are; sent with the hello and again
-- when it changes, and put into the agent's system prompt by the bridge), and
-- what the player shift-clicked into the message (item, spell and quest links
-- are meaningless markup to the agent; their tooltips are what the player sees).
-- Every game API here is optional: whatever the client lacks is left out.

-- Bytes of context per record; the strip has ~3.2 KB for everything. 1400 holds a
-- full talent tree and quest log; a message too long to share the strip with it
-- goes without, and the context follows with a later one.
local CONTEXT_MAX = 1400
local LINK_LINES_MAX = 30 -- tooltip lines kept per link
local LINK_BYTES_MAX = 900 -- bytes kept per link

-- Call a game API that may not exist or may throw, and get its returns or nothing.
local function Try(fn, ...)
	if type(fn) ~= "function" then return nil end
	local ok, a, b, c, d, e, f, g = pcall(fn, ...)
	if ok then return a, b, c, d, e, f, g end
end

local function Money(copper)
	copper = tonumber(copper) or 0
	local g, s, c = math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100
	if g > 0 then return g .. "g " .. s .. "s " .. c .. "c" end
	if s > 0 then return s .. "s " .. c .. "c" end
	return c .. "c"
end

-- Join the context lines (most important first) into at most CONTEXT_MAX bytes.
-- When they are over it, the lines with a brief form (brief[i]: the talents as
-- tree totals) take that first, which often is enough.
-- Whole lines are then kept while they fit. The first one that doesn't is dropped, or
-- for a list (lists[i]: entries separated by commas after "label: ") cut after
-- its last complete entry, never mid quest id. Every line after it is dropped
-- too, even a short one that would fit: a lower-priority line must never be sent
-- in place of a higher-priority one, and what is kept is the same every time.
-- Only when nothing precedes it (the very first line alone is over the cap) is
-- that line cut by bytes, on a character boundary, so the context is never empty.
local function FitContext(lines, lists, brief)
	if #table.concat(lines, "\n") > CONTEXT_MAX then
		for i, line in pairs(brief) do lines[i] = line end
	end
	local out, used = {}, 0
	for i, line in ipairs(lines) do
		local room = CONTEXT_MAX - used - (#out > 0 and 1 or 0)
		if #line <= room then
			table.insert(out, line)
			used = used + #line + (#out > 1 and 1 or 0)
		else
			local cut
			local from = line:find(": ", 1, true)
			if lists[i] and from then
				for p in line:sub(1, room + 1):gmatch("(),") do
					if p > from + 2 then cut = p - 1 end
				end
			end
			if cut then
				table.insert(out, line:sub(1, cut))
			elseif #out == 0 then
				table.insert(out, Utf8CutBytes(line, room))
			end
			break
		end
	end
	return table.concat(out, "\n")
end

-- The active talent config as one line: each tree (trait group) with its points
-- and the talents bought in it, e.g. "Frost 21 (Ice Shards 5/5, Shatter 2/5) / Fire 0".
-- Nil when the client has no trait talents or nothing can be read. The second
-- result is the brief form, the trees and their points only: "Frost 21 / Fire 0".
function WoWAI.TraitTalents()
	if not (C_ClassTalents and C_Traits) then return nil end
	local configID = Try(C_ClassTalents.GetActiveConfigID)
	local config = type(configID) == "number" and Try(C_Traits.GetConfigInfo, configID)
	if type(config) ~= "table" or type(config.treeIDs) ~= "table" then return nil end
	local function SpellName(id)
		local name = C_Spell and Try(C_Spell.GetSpellName, id)
		if type(name) ~= "string" then
			local info = C_Spell and Try(C_Spell.GetSpellInfo, id)
			name = type(info) == "table" and info.name or nil
		end
		return name
	end
	local groups, byID, other = {}, {}, nil
	for _, treeID in ipairs(config.treeIDs) do
		for _, g in ipairs(Try(C_Traits.GetGroupDisplayInfoByTreeID, treeID) or {}) do
			if type(g) == "table" and g.groupID and not byID[g.groupID] then
				local group = { name = g.displayName or "?", order = g.orderIndex or #groups, points = 0, taken = {} }
				byID[g.groupID] = group
				table.insert(groups, group)
			end
		end
		for _, nodeID in ipairs(Try(C_Traits.GetTreeNodes, treeID) or {}) do
			local node = Try(C_Traits.GetNodeInfo, configID, nodeID)
			local spent = type(node) == "table" and node.ranksPurchased or 0
			if spent > 0 and node.activeEntry then
				local entry = Try(C_Traits.GetEntryInfo, configID, node.activeEntry.entryID)
				local def = type(entry) == "table" and entry.definitionID and Try(C_Traits.GetDefinitionInfo, entry.definitionID)
				local name = type(def) == "table" and (def.overrideName or (def.spellID and SpellName(def.spellID))) or ("node " .. nodeID)
				local group
				for _, gid in ipairs(node.groupIDs or {}) do group = group or byID[gid] end
				if not group then
					other = other or { name = "Other", order = math.huge, points = 0, taken = {} }
					group = other
				end
				group.points = group.points + spent
				table.insert(group.taken, { y = node.posY or 0, x = node.posX or 0,
					text = name .. " " .. (node.activeRank or spent) .. "/" .. (node.maxRanks or "?") })
			end
		end
	end
	if other then table.insert(groups, other) end
	if #groups == 0 then return nil end
	table.sort(groups, function(a, b) return a.order < b.order end)
	local parts, totals = {}, {}
	for _, group in ipairs(groups) do
		-- Top of the tree first, as the talent frame shows it.
		table.sort(group.taken, function(a, b) if a.y ~= b.y then return a.y < b.y end return a.x < b.x end)
		local names = {}
		for _, t in ipairs(group.taken) do table.insert(names, t.text) end
		table.insert(totals, group.name .. " " .. group.points)
		table.insert(parts, group.name .. " " .. group.points .. (#names > 0 and (" (" .. table.concat(names, ", ") .. ")") or ""))
	end
	return table.concat(parts, " / "), table.concat(totals, " / ")
end

-- A few lines about the game and the character, as the bridge will show them to the agent.
-- Profession and secondary skill lines by skill id (vanilla ids).
local PROFESSION_SKILL_IDS = {
	[164] = true, [165] = true, [171] = true, [182] = true, [186] = true, [197] = true, [202] = true,
	[333] = true, [393] = true, [129] = true, [185] = true, [356] = true,
}

-- The character's skill lines as { name, isHeader, rank, maxRank, skillID }.
-- Forever only has C_SkillInfo (one table per line); the classic globals
-- (multiple returns) are the fallback for other clients.
function WoWAI.SkillLines()
	local out = {}
	if C_SkillInfo and C_SkillInfo.GetNumSkillLines then
		local n = Try(C_SkillInfo.GetNumSkillLines)
		local seen = {}
		for i = 1, (type(n) == "number" and n or 0) do
			local sk = Try(C_SkillInfo.GetSkillLineInfo, i)
			-- Child lines (parentSkillLineID ~= 0) repeat their parent; Blizzard's
			-- skills frame skips them too.
			if type(sk) == "table" and type(sk.name) == "string" and (sk.parentSkillLineID or 0) == 0 then
				local key = sk.isHeader and ("h:" .. sk.name) or (sk.skillID or sk.name)
				if not seen[key] then
					seen[key] = true
					out[#out + 1] = { name = sk.name, isHeader = sk.isHeader, rank = sk.rank, maxRank = sk.maxRank, skillID = sk.skillID }
				end
			end
		end
		return out
	end
	local n = Try(GetNumSkillLines)
	for i = 1, (type(n) == "number" and n or 0) do
		local sname, isHeader, _, rank, _, _, maxRank = Try(GetSkillLineInfo, i)
		if type(sname) == "string" then
			out[#out + 1] = { name = sname, isHeader = isHeader and true or false, rank = rank, maxRank = maxRank }
		end
	end
	return out
end

function WoWAI.GameContext()
	local lines, lists, brief = {}, {}, {}
	local version, build, _, toc = Try(GetBuildInfo)
	toc = tonumber(toc)
	local game = "World of Warcraft"
	if toc and toc >= 16000 and toc < 20000 then game = "World of Warcraft: Forever" end
	local client = ""
	if version then
		client = " (client " .. tostring(version) .. (build and ("." .. tostring(build)) or "") .. (toc and (", interface " .. toc) or "") .. ")"
	end
	table.insert(lines, "Game: " .. game .. client)

	local name = Try(UnitName, "player")
	if name then
		local realm = Try(GetRealmName)
		local level = Try(UnitLevel, "player")
		local race = Try(UnitRace, "player")
		local class = Try(UnitClass, "player")
		local faction = Try(UnitFactionGroup, "player")
		local guild = Try(GetGuildInfo, "player")
		local who = "Character: " .. tostring(name) .. ((realm and realm ~= "") and (" on " .. tostring(realm)) or "")
		local desc = {}
		if level then table.insert(desc, "level " .. tostring(level)) end
		if race then table.insert(desc, tostring(race)) end
		if class then table.insert(desc, tostring(class)) end
		if #desc > 0 then who = who .. ", " .. table.concat(desc, " ") end
		if faction then who = who .. " (" .. tostring(faction) .. ")" end
		if guild then who = who .. ", guild <" .. tostring(guild) .. ">" end
		table.insert(lines, who)
	end

	local zone = Try(GetZoneText)
	local sub = Try(GetSubZoneText)
	if zone and zone ~= "" then
		table.insert(lines, "Location: " .. zone .. ((sub and sub ~= "" and sub ~= zone) and (" - " .. sub) or ""))
	end

	-- Map coordinates, as the minimap shows them (0-100 across the current map;
	-- addons get no world x/y/z). Modern C_Map first, the vanilla call as fallback.
	local x, y, mapName
	local mapId = Try(C_Map and C_Map.GetBestMapForUnit, "player")
	if type(mapId) == "number" then
		local pos = Try(C_Map.GetPlayerMapPosition, mapId, "player")
		if type(pos) == "table" and type(pos.x) == "number" and type(pos.y) == "number" then x, y = pos.x, pos.y end
		local info = Try(C_Map.GetMapInfo, mapId)
		if type(info) == "table" and type(info.name) == "string" then mapName = info.name end
	end
	if not x then
		local px, py = Try(GetPlayerMapPosition, "player")
		if type(px) == "number" and type(py) == "number" then x, y = px, py end
	end
	if x and y and (x > 0 or y > 0) then
		local where = (mapName and mapName ~= zone) and (" on " .. mapName) or ""
		table.insert(lines, string.format("Position: %.1f, %.1f%s%s", x * 100, y * 100, where, mapId and (" (map " .. mapId .. ")") or ""))
	end

	local progress = {}
	local copper = Try(GetMoney)
	if copper then table.insert(progress, "Money: " .. Money(copper)) end
	local xp, xpMax = Try(UnitXP, "player"), Try(UnitXPMax, "player")
	if type(xp) == "number" and type(xpMax) == "number" and xpMax > 0 then
		table.insert(progress, "XP: " .. xp .. "/" .. xpMax)
	end
	if #progress > 0 then table.insert(lines, table.concat(progress, "; ")) end

	-- Forever's talents are a trait tree (C_Traits); the classic talent tabs are the fallback.
	local traits, treeTotals = WoWAI.TraitTalents()
	local tabs = not traits and Try(GetNumTalentTabs)
	if traits then
		table.insert(lines, "Talents: " .. traits)
		brief[#lines] = "Talents: " .. treeTotals
	elseif type(tabs) == "number" and tabs > 0 then
		local parts = {}
		for i = 1, tabs do
			local tname, _, points = Try(GetTalentTabInfo, i)
			if type(tname) == "string" and type(points) == "number" then
				table.insert(parts, tname .. " " .. points)
			end
		end
		if #parts > 0 then table.insert(lines, "Talents: " .. table.concat(parts, " / ")) end
	end

	-- Skill lines under the Professions and Secondary Skills headers.
	local header, parts = nil, {}
	local wanted = { [TRADE_SKILLS or "Professions"] = true, [SECONDARY_SKILLS or "Secondary Skills"] = true }
	for _, sk in ipairs(WoWAI.SkillLines()) do
		if sk.isHeader then
			header = sk.name
		elseif (header and wanted[header]) or PROFESSION_SKILL_IDS[sk.skillID] then
			table.insert(parts, sk.name .. (sk.rank and (" " .. tostring(sk.rank) .. (sk.maxRank and ("/" .. tostring(sk.maxRank)) or "")) or ""))
		end
	end
	if #parts > 0 then
		table.insert(lines, "Professions: " .. table.concat(parts, ", "))
		lists[#lines] = true
	end

	-- Quest log ids (what is accepted, and which are done), so route planning can
	-- skip pickups and turn-ins that no longer apply.
	local quests = {}
	local qn = Try(C_QuestLog and C_QuestLog.GetNumQuestLogEntries) or Try(GetNumQuestLogEntries)
	if type(qn) == "number" then
		for i = 1, math.min(qn, 40) do
			local id, header, complete
			local info = Try(C_QuestLog and C_QuestLog.GetInfo, i)
			if type(info) == "table" then
				id, header = info.questID, info.isHeader
				complete = Try(C_QuestLog.IsComplete, id)
			else
				local _, _, _, isHeader, _, isComplete, _, qid = Try(GetQuestLogTitle, i)
				id, header, complete = qid, isHeader, isComplete == 1 or isComplete == true
			end
			if not header and type(id) == "number" and id > 0 then
				table.insert(quests, tostring(id) .. (complete and "*" or ""))
			end
		end
	end
	if #quests > 0 then
		table.insert(lines, "Quest log (id, * = ready to turn in): " .. table.concat(quests, ","))
		lists[#lines] = true
	end

	local function Clean(line) return (line:gsub("[\30\31]", " ")) end
	for i, line in ipairs(lines) do lines[i] = Clean(line) end
	for i, line in pairs(brief) do brief[i] = Clean(line) end
	return FitContext(lines, lists, brief)
end

-- The context to put on the next record, or nil when the bridge already has
-- it (or it wouldn't fit next to this message; it goes with a later one).
-- "" when the setting is off, so the bridge drops what it had.
local function ContextToSend(room)
	local ctx = db.settings.context and WoWAI.GameContext() or ""
	if ctx == (run.contextSent or "") then return nil end
	if room and #ctx > room then return nil end
	return ctx
end

-- Read a link's tooltip off a hidden GameTooltip, one line per row.
local scanTip
local function TooltipLines(payload)
	if not scanTip then
		scanTip = CreateFrame("GameTooltip", "WoWAIScanTip", UIParent, "GameTooltipTemplate")
	end
	scanTip:SetOwner(UIParent, "ANCHOR_NONE")
	scanTip:ClearLines()
	local lines = {}
	if pcall(scanTip.SetHyperlink, scanTip, payload) then
		for i = 1, math.min(scanTip:NumLines() or 0, LINK_LINES_MAX) do
			local left = _G["WoWAIScanTipTextLeft" .. i]
			local right = _G["WoWAIScanTipTextRight" .. i]
			local l = Trim(tostring((left and left:GetText()) or ""))
			local r = Trim(tostring((right and right:IsShown() and right:GetText()) or ""))
			if r ~= "" then l = l .. "  " .. r end
			if l ~= "" then table.insert(lines, l) end
		end
	end
	scanTip:Hide()
	return lines
end

-- What a link is, in words: "item 2140 (Uncommon)", "spell 1978", "quest 176".
local function DescribeLink(payload)
	local kind, id = payload:match("^(%a+):(%d+)")
	if not kind then return payload:match("^(%a+)") or "link" end
	local s = kind .. " " .. id
	if kind == "item" then
		local _, _, quality = Try((C_Item and C_Item.GetItemInfo) or GetItemInfo, payload)
		local desc = type(quality) == "number" and _G["ITEM_QUALITY" .. quality .. "_DESC"]
		if desc then s = s .. " (" .. desc .. ")" end
	end
	return s
end

-- Turn the links in a message into text the agent can use: each becomes [Name]
-- in place, and a block at the end lists what the tooltip says about it.
-- Returns the new text and the number of links found.
function WoWAI.ExpandLinks(text)
	local links, seen = {}, {}
	local function Take(payload, name)
		if not seen[payload] then
			seen[payload] = true
			table.insert(links, { payload = payload, name = name })
		end
		return "[" .. name .. "]"
	end
	-- Coloured links first (|cAARRGGBB|H...|h[Name]|h|r), then bare ones.
	local out = text:gsub("|c%x%x%x%x%x%x%x%x|H([^|]+)|h%[([^%]]*)%]|h|r", Take)
	out = out:gsub("|H([^|]+)|h%[([^%]]*)%]|h", Take)
	if #links == 0 then return text, 0 end
	local blocks = {}
	for _, l in ipairs(links) do
		local head = "[" .. l.name .. "] " .. DescribeLink(l.payload)
		local body = table.concat(TooltipLines(l.payload), "\n  ")
		local block = body ~= "" and (head .. "\n  " .. body) or head
		if #block > LINK_BYTES_MAX then block = Utf8CutBytes(block, LINK_BYTES_MAX) .. "..." end
		table.insert(blocks, block)
	end
	return out .. "\n\n--- Linked from the game ---\n" .. table.concat(blocks, "\n"), #links
end

---------------------------------------------------------------------------
-- Sending
---------------------------------------------------------------------------

-- allow: optional list of permission rules to grant before this message runs.
function WoWAI.Send(text, allow)
	local c = ActiveChat()
	if not c then return end
	text = Trim(text or "")
	if c.pendingId then
		-- Typing while waiting: keep the draft, and check for the reply.
		if text ~= "" then c.draft = text end
		if db.settings.mode ~= "pixel" then
			SafeReload()
		elseif not (run.slotsExhausted or run.slotsMissing) then
			TryLoadSlot("manual")
		else
			WoWAI.UpdateStatus() -- says what is wrong; the Reload button is the way out
		end
		return
	end
	if text == "" then return end
	if not WoWAI.IsConnected() then
		-- Not connected: the message stays in the box and we try to connect;
		-- CheckConnection sends it the moment the light turns green. If the bridge
		-- never answers, the text is still in the box for a later try.
		if ui.input then ui.input:SetText(text) end
		run.sendOnConnect = { chat = c.id, text = text, allow = allow }
		if not run.connectingAt then WoWAI.Connect() end
		WoWAI.Toggle(true)
		return
	end
	-- Shift-clicked links become [Name] plus their tooltip, which is what the agent can read.
	local links
	local raw = text
	text, links = WoWAI.ExpandLinks(text)
	local limit = Codec.MAX_PAYLOAD - 300
	if #text > limit then
		AddHistory(c, "system", "That message is too long for one send (" .. #text .. " chars, max ~" .. limit .. "). Split it up." .. (links > 0 and " Each linked item adds its tooltip to the message." or ""))
		WoWAI.Render()
		return
	end
	-- The game context rides along when the bridge doesn't have this version yet.
	local ctx = ContextToSend(limit - #text)

	db.lastSeq = db.lastSeq + 1
	local id = db.lastSeq
	local tokens = {}
	if c.resetNext then table.insert(tokens, "n") end
	ChatFlagTokens(c, tokens)
	local allowHex
	if type(allow) == "table" and #allow > 0 then
		table.insert(tokens, "allow=" .. table.concat(allow, ","))
		allowHex = ToHex(table.concat(allow, US))
	end
	local flags = table.concat(tokens, ";")
	local newSession = c.resetNext and true or nil
	c.resetNext = nil
	db.outbox = {
		id = id,
		session = db.session,
		chat = c.id,
		text = ToHex(text),
		cwd = ToHex(c.cwd),
		ctx = ctx and ToHex(ctx) or nil,
		agent = (c.agent and c.agent ~= "") and c.agent or nil,
		model = (c.model and c.model ~= "") and c.model or nil,
		effort = (c.effort and c.effort ~= "") and c.effort or nil,
		allow = allowHex,
		newSession = newSession,
		t = time(),
	}
	c.pendingId = id
	c.draft = nil
	c.progress = nil
	c.queued, c.last = nil, nil
	AddHistory(c, "user", text, id)
	-- A chat still carrying its default name takes its title from the first message
	-- you send (system notes like "/wow-ai cd" before it don't count).
	if c.name:match("^Chat %d+$") then
		local first = true
		for _, m in ipairs(c.history) do
			if m.role == "user" and m.id ~= id then first = false break end
		end
		if first then c.name = AutoTitle(text) or c.name end
	end
	db.settings.shown = true

	if db.settings.mode == "pixel" then
		run.outbound[id] = { chat = c.id, cwd = c.cwd, flags = flags, name = c.name, text = text, raw = raw, ctx = ctx, sentAt = GetTime() }
		NoteSpent(id)
		run.sentAt = GetTime()
		run.polls = 0
		run.pollsPaused = nil
		run.stickBottom = true
		StartActivity(c, id)
		ScheduleNextPoll()
		RefreshStrip()
		WoWAI.Render()
	else
		SafeReload()
	end
end

-- Forget: a record with no text telling the bridge a chat was deleted, so it drops
-- the transcript (which a later restore would otherwise bring back) and the
-- agent session. db.forget keeps the id until the bridge acks, so a delete made
-- while the bridge was away is sent again with the next hello.
local function SendForget(chatId)
	if db.settings.mode ~= "pixel" then return end
	for _, rec in pairs(run.outbound) do
		if rec.forget == chatId and not rec.acked then return end
	end
	local info = db.forget[chatId] or {}
	db.lastSeq = db.lastSeq + 1
	run.outbound[db.lastSeq] = { chat = chatId, cwd = info.cwd or "", flags = "d", name = info.name or "", text = "", sentAt = GetTime(), forget = chatId }
	NoteSpent(db.lastSeq)
	RefreshStrip()
end

local function ForgetOnBridge(c)
	if not c or not c.id then return end
	db.forget[c.id] = { name = c.name, cwd = c.cwd }
	SendForget(c.id)
end

-- Hello: a record with no text that just announces our session token. The bridge
-- acks it, offers a restore if our saved data is fresh, and refreshes the slots,
-- so the status light and any lost chats come back before the first message.
-- The game context always rides on it (empty when turned off), so the bridge's
-- copy is brought in line at every login and Connect.
function WoWAI.SayHello()
	if db.settings.mode ~= "pixel" then return end
	local now = GetTime()
	if run.lastHelloAt and now - run.lastHelloAt < 60 then return end
	run.lastHelloAt = now
	db.lastSeq = db.lastSeq + 1
	local c = ActiveChat()
	local ctx = db.settings.context and WoWAI.GameContext() or ""
	run.outbound[db.lastSeq] = { chat = c and c.id or "", cwd = c and c.cwd or "", flags = "h", name = c and c.name or "", text = "", ctx = ctx, sentAt = now, hello = true }
	NoteSpent(db.lastSeq)
	run.helloPollAt = now + 5
	-- Deletions the bridge never confirmed ride along with the hello.
	for id in pairs(db.forget) do SendForget(id) end
	-- Fresh saved data: show "restoring" instead of an empty panel until we hear back.
	if not db.restored then
		local empty = true
		for _, ch in ipairs(db.chats) do
			if #ch.history > 0 then empty = false end
		end
		if empty then run.restoring = now end
	end
	RefreshStrip()
	WoWAI.Render()
end

-- Put the active chat's pending message back on the strip.
function WoWAI.Resend()
	local c = ActiveChat()
	if not c or not c.pendingId then return end
	local text
	for i = #c.history, 1, -1 do
		if c.history[i].id == c.pendingId and c.history[i].role == "user" then
			text = c.history[i].text
			break
		end
	end
	if not text then return end
	run.outbound[c.pendingId] = { chat = c.id, cwd = c.cwd, flags = table.concat(ChatFlagTokens(c), ";"), name = c.name, text = text, sentAt = GetTime() }
	run.sentAt = GetTime()
	run.polls = 0
	ScheduleNextPoll()
	RefreshStrip()
	WoWAI.UpdateStatus()
end

function WoWAI.SendFromInput()
	if not ui.input then return end
	local text = ui.input:GetText()
	ui.input:SetText("")
	ui.input:ClearFocus() -- hand the keyboard back to the game after sending
	WoWAI.Send(text)
end

-- Stop: give up on a chat's reply (the active chat when no id is given) and,
-- when the bridge knows how (protocol 2), tell it to end the agent run, so the
-- agent actually stops working and frees its slot. An older bridge is not told:
-- it would take the record for a message. The record's text names the message,
-- so a stop that arrives late can never hit the chat's next run.
function WoWAI.StopChat(id)
	local c = (id and FindChat(id)) or ActiveChat()
	if not c or not c.pendingId then return false end
	local pid = c.pendingId
	local onBridge = db.settings.mode == "pixel" and (run.bridgeV or 0) >= 2
	if onBridge then
		db.lastSeq = db.lastSeq + 1
		run.outbound[db.lastSeq] = { chat = c.id, cwd = c.cwd, flags = "x", name = c.name, text = tostring(pid), sentAt = GetTime(), stop = true }
		NoteSpent(db.lastSeq)
	end
	AddHistory(c, "system", onBridge and ("Stopped #" .. pid .. ". The bridge is ending the agent run.")
		or ("Gave up waiting on #" .. pid .. " (the agent may still be running on the bridge)"))
	run.outbound[pid] = nil
	if run.act then run.act[c.id] = nil end
	c.pendingId, c.progress, c.queued = nil, nil, nil
	c.last = "stopped"
	RefreshStrip()
	if not AnyPending() then keyCatcher:Hide() end
	WoWAI.Render()
	return true
end

-- The Allow button: grant the rules a reply asked for, then tell the agent to carry on.
function WoWAI.Allow(chatId, rules)
	local c = FindChat(chatId)
	if not c or c.pendingId or not rules or #rules == 0 then return end
	if db.activeChat ~= c.id then WoWAI.SwitchChat(c.id) end
	for _, m in ipairs(c.history) do m.denied = nil end
	AddHistory(c, "system", "Allowed: " .. table.concat(rules, ", "))
	WoWAI.Send("Those actions are allowed now. Continue from where you left off.", rules)
end

---------------------------------------------------------------------------
-- Chats
---------------------------------------------------------------------------

function WoWAI.SwitchChat(id)
	local c = FindChat(id)
	if not c then return end
	local prev = ActiveChat()
	if prev and prev ~= c and ui.input then
		local typed = Trim(ui.input:GetText() or "")
		prev.draft = typed ~= "" and typed or nil
	end
	db.activeChat = c.id
	c.unread = 0
	if ui.input then
		ui.input:SetText(c.draft or "")
		c.draft = nil
	end
	WoWAI.Render()
	WoWAI.RenderChatList()
end

function WoWAI.NewChat(name)
	local c = AddChat(name and name ~= "" and name or nil)
	if not c then
		local a = ActiveChat()
		AddHistory(a, "system", "Chat limit reached (" .. MAX_CHATS .. "). Delete one first with /wow-ai delete.")
		WoWAI.Render()
		return
	end
	WoWAI.SwitchChat(c.id)
	WoWAI.Toggle(true)
end

-- Folder this chat's agent works in. Empty (or "-" / "default") = the bridge's
-- default. Relative paths are resolved by the bridge against that default.
function WoWAI.SetFolder(rest, c)
	c = c or ActiveChat()
	if not c then return end
	rest = Trim(rest or "")
	if rest == "-" or rest == "default" then rest = "" end
	local base = run.bridgeCwd or "the bridge's default folder"
	if rest ~= "" then
		local changed = rest ~= c.cwd
		c.cwd = rest
		local absolute = rest:match("^%a:[\\/]") or rest:match("^[\\/~]")
		local note = absolute and "" or (" (relative to " .. base .. ")")
		AddHistory(c, "system", "cwd set to " .. rest .. note .. (changed and #c.history > 1 and ("; the next message starts a fresh " .. ChatAgentName(c) .. " session there") or ""))
	elseif c.cwd ~= "" then
		c.cwd = ""
		AddHistory(c, "system", "cwd reset to the bridge's default: " .. base)
	else
		AddHistory(c, "system", "cwd is the bridge's default: " .. base .. " (/wow-ai cd <folder>, or right-click the chat and pick Folder, to change)")
	end
	WoWAI.Render()
end

StaticPopupDialogs["WOWAI_FOLDER"] = {
	text = "Folder for this chat\n\nRelative to the bridge's folder (%s), ~, or a full path.\nEmpty = the bridge's default. Changing it starts a fresh agent session.",
	button1 = OKAY,
	button2 = CANCEL,
	hasEditBox = 1,
	editBoxWidth = 320,
	maxLetters = 250,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	OnShow = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		if box then
			box:SetText(data and data.cwd or "")
			box:HighlightText()
			box:SetFocus()
		end
	end,
	OnAccept = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		local chat = data and FindChat(data.id)
		if chat and box then WoWAI.SetFolder(box:GetText(), chat) end
	end,
	EditBoxOnEnterPressed = function(box)
		local dialog = box:GetParent()
		StaticPopupDialogs["WOWAI_FOLDER"].OnAccept(dialog, dialog.data)
		dialog:Hide()
	end,
	EditBoxOnEscapePressed = function(box)
		box:GetParent():Hide()
	end,
}

-- Folder dialog for a chat (the active one when no id is given).
function WoWAI.FolderPrompt(id)
	local c = (id and FindChat(id)) or ActiveChat()
	if not c then return end
	StaticPopup_Show("WOWAI_FOLDER", run.bridgeCwd or "unknown until connected", nil, { id = c.id, cwd = c.cwd })
end

-- The agent this chat talks to, by id. Empty (or
-- "-" / "default") = the bridge's default. The bridge starts a fresh session
-- when a chat changes agent, since a session belongs to the agent that made it.
local function AgentList()
	return run.bridgeAgents and table.concat(run.bridgeAgents, ", ") or "claude, codex, grok, agy, hermes"
end

function WoWAI.SetAgent(rest, c)
	c = c or ActiveChat()
	if not c then return end
	rest = Trim(rest or ""):lower()
	if rest == "-" or rest == "default" then rest = "" end
	if rest ~= "" and run.bridgeAgents and not Contains(run.bridgeAgents, rest) then
		AddHistory(c, "system", "Unknown agent \"" .. rest .. "\". The bridge knows: " .. AgentList())
		WoWAI.Render()
		return
	end
	local changed = rest ~= (c.agent or "")
	c.agent = rest
	if rest ~= "" then
		AddHistory(c, "system", "agent set to " .. AgentName(rest) .. (changed and #c.history > 1 and "; the next message starts a fresh session with it" or ""))
	elseif changed then
		AddHistory(c, "system", "agent reset to the bridge's default: " .. (run.bridgeAgent and AgentName(run.bridgeAgent) or "unknown until connected"))
	else
		AddHistory(c, "system", "agent is the bridge's default: " .. (run.bridgeAgent and AgentName(run.bridgeAgent) or "unknown until connected") .. " (/wow-ai agent <name>, or right-click the chat and pick Agent, to change; agents: " .. AgentList() .. ")")
	end
	WoWAI.Render()
end

StaticPopupDialogs["WOWAI_AGENT"] = {
	text = "Agent for this chat\n\nOne of: %s.\nEmpty = the bridge's default (%s). Changing it starts a fresh session.",
	button1 = OKAY,
	button2 = CANCEL,
	hasEditBox = 1,
	editBoxWidth = 200,
	maxLetters = 32,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	OnShow = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		if box then
			box:SetText(data and data.agent or "")
			box:HighlightText()
			box:SetFocus()
		end
	end,
	OnAccept = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		local chat = data and FindChat(data.id)
		if chat and box then WoWAI.SetAgent(box:GetText(), chat) end
	end,
	EditBoxOnEnterPressed = function(box)
		local dialog = box:GetParent()
		StaticPopupDialogs["WOWAI_AGENT"].OnAccept(dialog, dialog.data)
		dialog:Hide()
	end,
	EditBoxOnEscapePressed = function(box)
		box:GetParent():Hide()
	end,
}

-- Agent dialog for a chat (the active one when no id is given).
function WoWAI.AgentPrompt(id)
	local c = (id and FindChat(id)) or ActiveChat()
	if not c then return end
	StaticPopup_Show("WOWAI_AGENT", AgentList(), run.bridgeAgent and AgentName(run.bridgeAgent) or "unknown until connected", { id = c.id, agent = c.agent or "" })
end

-- The model this chat's agent runs on: an alias the agent's CLI knows ("fable",
-- "opus") or a full model id. Empty (or "-" / "default") = whatever the bridge
-- has for that agent. The session carries on: only the next runs change.
-- `quiet` (the chips) skips the note in the transcript; the chip shows it.
function WoWAI.SetModel(rest, c, quiet)
	c = c or ActiveChat()
	if not c then return end
	rest = Trim(rest or "")
	if rest == "-" or rest:lower() == "default" then rest = "" end
	if rest ~= "" and (#rest > 80 or not rest:match("^%w[%w%._:/%[%]%-]*$")) then
		AddHistory(c, "system", "\"" .. rest .. "\" does not look like a model name (letters, digits, . _ : / - only).")
		WoWAI.Render()
		return
	end
	local changed = rest ~= (c.model or "")
	c.model = rest
	if not quiet then
		local info = AgentInfo(ChatAgent(c))
		local default = (info and info.model and info.model ~= "") and info.model or (ChatAgentName(c) .. "'s own")
		local known = (info and type(info.models) == "table" and #info.models > 0) and (" Known: " .. table.concat(info.models, ", ") .. ".") or ""
		if rest ~= "" then
			AddHistory(c, "system", "model set to " .. rest .. " for this chat, from the next message on")
		elseif changed then
			AddHistory(c, "system", "model reset to the bridge's default: " .. default)
		else
			AddHistory(c, "system", "model is the bridge's default: " .. default .. " (/ai model <name>, or click the Model chip above the input box, to change)." .. known)
		end
	end
	WoWAI.Render()
end

-- How hard the agent thinks: low, medium, high, xhigh or max. Empty (or "-" /
-- "default") = the bridge's setting for that agent.
function WoWAI.SetEffort(rest, c, quiet)
	c = c or ActiveChat()
	if not c then return end
	rest = Trim(rest or ""):lower()
	if rest == "-" or rest == "default" then rest = "" end
	if rest ~= "" and not Contains(EFFORTS, rest) then
		AddHistory(c, "system", "Unknown effort \"" .. rest .. "\". One of: " .. table.concat(EFFORTS, ", ") .. ", or default.")
		WoWAI.Render()
		return
	end
	local changed = rest ~= (c.effort or "")
	c.effort = rest
	if not quiet then
		local info = AgentInfo(ChatAgent(c))
		local default = (info and info.effort and info.effort ~= "") and info.effort or (ChatAgentName(c) .. "'s own")
		local unsupported = info and type(info.efforts) == "table" and #info.efforts == 0
		if unsupported and rest ~= "" then
			AddHistory(c, "system", "effort set to " .. rest .. ", but the bridge cannot pass an effort to " .. ChatAgentName(c) .. ": it only counts if this chat moves to an agent that takes one")
		elseif rest ~= "" then
			AddHistory(c, "system", "effort set to " .. rest .. " for this chat, from the next message on")
		elseif changed then
			AddHistory(c, "system", "effort reset to the bridge's default: " .. default)
		else
			AddHistory(c, "system", "effort is the bridge's default: " .. default .. " (/ai effort <" .. table.concat(EFFORTS, "|") .. ">, or click the Effort chip above the input box, to change)")
		end
	end
	WoWAI.Render()
end

StaticPopupDialogs["WOWAI_MODEL"] = {
	text = "Model for this chat\n\nAn alias the agent knows (%s) or a full model id.\nEmpty = the bridge's default (%s).",
	button1 = OKAY,
	button2 = CANCEL,
	hasEditBox = 1,
	editBoxWidth = 260,
	maxLetters = 80,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	OnShow = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		if box then
			box:SetText(data and data.model or "")
			box:HighlightText()
			box:SetFocus()
		end
	end,
	OnAccept = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		local chat = data and FindChat(data.id)
		if chat and box then WoWAI.SetModel(box:GetText(), chat) end
	end,
	EditBoxOnEnterPressed = function(box)
		local dialog = box:GetParent()
		StaticPopupDialogs["WOWAI_MODEL"].OnAccept(dialog, dialog.data)
		dialog:Hide()
	end,
	EditBoxOnEscapePressed = function(box)
		box:GetParent():Hide()
	end,
}

-- Model dialog for a chat (the active one when no id is given): for a name the chip's list lacks.
function WoWAI.ModelPrompt(id)
	local c = (id and FindChat(id)) or ActiveChat()
	if not c then return end
	local info = AgentInfo(ChatAgent(c))
	local known = (info and type(info.models) == "table" and #info.models > 0) and table.concat(info.models, ", ") or "see the agent's own docs"
	local default = (info and info.model and info.model ~= "") and info.model or (ChatAgentName(c) .. "'s own")
	StaticPopup_Show("WOWAI_MODEL", known, default, { id = c.id, model = c.model or "" })
end

StaticPopupDialogs["WOWAI_RENAME"] = {
	text = "Rename this chat",
	button1 = OKAY,
	button2 = CANCEL,
	hasEditBox = 1,
	maxLetters = 24,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	OnShow = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		if box then
			box:SetText(data and data.name or "")
			box:HighlightText()
			box:SetFocus()
		end
	end,
	OnAccept = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		local chat = data and FindChat(data.id)
		local name = box and Trim(box:GetText() or "") or ""
		if chat and name ~= "" then
			chat.name = Trim(Utf8Head(name, 24))
			WoWAI.Render()
		end
	end,
	EditBoxOnEnterPressed = function(box)
		local dialog = box:GetParent()
		StaticPopupDialogs["WOWAI_RENAME"].OnAccept(dialog, dialog.data)
		dialog:Hide()
	end,
	EditBoxOnEscapePressed = function(box)
		box:GetParent():Hide()
	end,
}

-- Rename dialog for a chat (the active one when no id is given).
function WoWAI.RenamePrompt(id)
	local c = (id and FindChat(id)) or ActiveChat()
	if not c then return end
	StaticPopup_Show("WOWAI_RENAME", nil, nil, { id = c.id, name = c.name })
end
WoWAI.RenameActive = WoWAI.RenamePrompt

-- Delete a chat (the active one when no id is given). The last chat is cleared
-- and renamed instead of removed, so there is always one to type into. Either
-- way the bridge is told to forget it, so a restore won't bring it back.
function WoWAI.DeleteChat(id)
	local c, idx = nil, nil
	if id then c, idx = FindChat(id) end
	if not c then c, idx = ActiveChat() end
	if not c then return end
	ForgetOnBridge(c)
	if #db.chats == 1 then
		wipe(c.history)
		c.pendingId, c.progress, c.unread, c.draft = nil, nil, 0, nil
		c.name = "Chat 1"
		WoWAI.Render()
		WoWAI.RenderChatList()
		return
	end
	table.remove(db.chats, idx)
	if db.activeChat == c.id then
		WoWAI.SwitchChat(db.chats[math.min(idx, #db.chats)].id)
	else
		WoWAI.RenderChatList()
	end
end

-- The trash can on a chat row asks first; /wow-ai delete does not.
StaticPopupDialogs["WOWAI_DELETE"] = {
	text = "Delete chat \"%s\"?\n\nIts transcript goes away (the last chat is cleared instead of removed).",
	button1 = OKAY,
	button2 = CANCEL,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	OnAccept = function(dialog, data)
		if data then WoWAI.DeleteChat(data.id) end
	end,
}

function WoWAI.ConfirmDelete(id)
	local c = (id and FindChat(id)) or ActiveChat()
	if not c then return end
	StaticPopup_Show("WOWAI_DELETE", Display(c.name), nil, { id = c.id })
end

---------------------------------------------------------------------------
-- Macros
---------------------------------------------------------------------------

-- The agent can hand over ready-made macros (a ```wowmacro block the bridge turns
-- into `macros` on the reply). Each gets a button under its message that creates
-- the macro, or updates the one with that name, and puts it on the cursor to drop
-- on an action bar. The addon never runs a macro; the player's own click does.

local MACRO_ACCOUNT_MAX = (Constants and Constants.MacroConsts and Constants.MacroConsts.MAX_ACCOUNT_MACROS) or 120
local MACRO_CHAR_MAX = (Constants and Constants.MacroConsts and Constants.MacroConsts.MAX_CHARACTER_MACROS) or 30
local MACRO_DEFAULT_ICON = 134400 -- question mark: with #showtooltip the game shows the spell's icon

local function MacroSay(msg)
	print("|cff66ccff[WoW AI]|r " .. msg)
end

-- Only well-formed entries survive (the slot file is trusted, but not blindly).
function WoWAI.CleanMacros(list)
	if type(list) ~= "table" then return nil end
	local out = {}
	for _, m in ipairs(list) do
		if type(m) == "table" and type(m.name) == "string" and m.name ~= "" and type(m.body) == "string" and m.body ~= "" then
			out[#out + 1] = {
				name = m.name, body = m.body, char = m.char == true, risky = m.risky == true,
				icon = (type(m.icon) == "number" or type(m.icon) == "string") and m.icon or nil,
			}
		end
	end
	return #out > 0 and out or nil
end

-- The macro called `name` among account (1..120) or character (121..150) macros:
-- the same name may exist in both, and only the requested kind counts.
local function FindMacro(name, perCharacter)
	local first = perCharacter and MACRO_ACCOUNT_MAX + 1 or 1
	local last = perCharacter and MACRO_ACCOUNT_MAX + MACRO_CHAR_MAX or MACRO_ACCOUNT_MAX
	for i = first, last do
		local n, icon, body = Try(GetMacroInfo, i)
		if n == name then return i, icon, body end
	end
end

local function MacroIcon(icon)
	if type(icon) == "number" then return icon end
	if type(icon) == "string" then
		local id = Try(GetFileIDFromPath, "Interface\\Icons\\" .. icon)
		if type(id) == "number" and id > 0 then return id end
		return icon -- CreateMacro also takes a texture name
	end
	return MACRO_DEFAULT_ICON
end

function WoWAI.MacroLabel(m)
	local verb = FindMacro(m.name, m.char) and "Update" or "Create"
	return verb .. " macro: " .. Display(m.name) .. (m.char and " (character)" or "") .. (m.risky and "  |cffff6060(runs code)|r" or "")
end

StaticPopupDialogs["WOWAI_MACRO"] = {
	text = "%s",
	button1 = OKAY,
	button2 = CANCEL,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	OnAccept = function(dialog, data)
		if data then WoWAI.InstallMacro(data, true) end
	end,
}

-- Create or update macro `m` ({ name, body, icon, char, risky }). Asks first when it
-- would replace a different macro of yours, or when it runs code (/run, /click...).
function WoWAI.InstallMacro(m, confirmed)
	if type(m) ~= "table" then return end
	if InCombatLockdown() then
		MacroSay("macros can't be changed in combat; click the button again afterwards.")
		return
	end
	local index, _, oldBody = FindMacro(m.name, m.char)
	if not confirmed then
		local why = {}
		if m.risky then table.insert(why, "This macro runs code or clicks buttons (/run, /script, /click). Only keep it if you trust what it does.") end
		if index and oldBody ~= m.body then table.insert(why, "It replaces your existing macro \"" .. m.name .. "\" (/wow-ai macro undo brings the old one back).") end
		if #why > 0 then
			StaticPopup_Show("WOWAI_MACRO", table.concat(why, "\n\n") .. "\n\n" .. Display(m.body), nil, m)
			return
		end
	end
	-- Blizzard's macro window saves its edit box into its selected macro when it
	-- hides; close it first so that can't land on a macro we just moved.
	if MacroFrame and MacroFrame:IsShown() then
		Try(HideUIPanel, MacroFrame)
		index, _, oldBody = FindMacro(m.name, m.char)
	end
	local ok, newIndex
	if index then
		local _, oldIcon = FindMacro(m.name, m.char)
		ok, newIndex = pcall(EditMacro, index, m.name, m.icon ~= nil and MacroIcon(m.icon) or nil, m.body)
		if ok and type(newIndex) == "number" then
			db.macroUndo = { name = m.name, char = m.char, icon = oldIcon, body = oldBody }
		end
	else
		local acc, chr = Try(GetNumMacros)
		if m.char and type(chr) == "number" and chr >= MACRO_CHAR_MAX then
			MacroSay("your character macros are full (" .. MACRO_CHAR_MAX .. "); delete one in /macro first.")
			return
		elseif not m.char and type(acc) == "number" and acc >= MACRO_ACCOUNT_MAX then
			MacroSay("your account macros are full (" .. MACRO_ACCOUNT_MAX .. "); delete one in /macro first.")
			return
		end
		ok, newIndex = pcall(CreateMacro, m.name, MacroIcon(m.icon), m.body, m.char)
		if (not ok or type(newIndex) ~= "number") and m.icon ~= nil then
			ok, newIndex = pcall(CreateMacro, m.name, MACRO_DEFAULT_ICON, m.body, m.char)
		end
		if ok and type(newIndex) == "number" then
			db.macroUndo = { name = m.name, char = m.char, created = true }
		end
	end
	if not ok or type(newIndex) ~= "number" then
		MacroSay("could not save macro \"" .. m.name .. "\": " .. (ok and "the game refused it (is the list full?)" or tostring(newIndex)))
		return
	end
	-- EditMacro may move the macro (names are sorted): pick up the index it returned.
	Try(PickupMacro, newIndex)
	MacroSay("macro \"" .. m.name .. "\" " .. (index and "updated" or "created") .. " and on your cursor: click an action bar slot to place it (it is also in /macro).")
	WoWAI.Render()
end

function WoWAI.UndoMacro()
	local u = db.macroUndo
	if not u then MacroSay("nothing to undo."); return end
	if InCombatLockdown() then MacroSay("macros can't be changed in combat."); return end
	local index = FindMacro(u.name, u.char)
	if not index then MacroSay("macro \"" .. u.name .. "\" is gone already."); db.macroUndo = nil; return end
	if MacroFrame and MacroFrame:IsShown() then Try(HideUIPanel, MacroFrame); index = FindMacro(u.name, u.char) end
	if u.created then
		Try(DeleteMacro, index)
		MacroSay("removed macro \"" .. u.name .. "\".")
	else
		Try(EditMacro, index, u.name, u.icon, u.body)
		MacroSay("macro \"" .. u.name .. "\" is back to what it was.")
	end
	db.macroUndo = nil
	WoWAI.Render()
end

---------------------------------------------------------------------------
-- Rendering
---------------------------------------------------------------------------

function WoWAI.UpdateStatus()
	if not ui.status then return end
	local c = ActiveChat()
	local mode = db.settings.mode
	local s
	if c and c.pendingId then
		local id = c.pendingId
		local elapsed = run.sentAt and (GetTime() - run.sentAt) or 0
		local rec = run.outbound[id]
		if mode == "pixel" then
			if run.slotsMissing then
				s = "Reply slots are disabled or missing (" .. tostring(run.slotError or "?") .. "). Enable the WoW AI slot addons at character select; until then click Reload to fetch the reply"
			elseif run.slotsExhausted then
				s = "All " .. SLOT_COUNT .. " reply slots are used this session - click Reload (or /wow-ai reload) to free them and fetch the reply"
			elseif run.pollsPaused then
				s = "The bridge is not running - #" .. id .. " will be picked up when it is back (/wow-ai cancel to stop waiting)"
			elseif c.queued then
				local p = run.bridgeParallel
				s = "#" .. id .. " is queued on the bridge" .. ((p and (p.max or 0) > 0) and (" (" .. p.max .. " agents at once)") or "") .. " - it starts when one finishes. Stop withdraws it"
			elseif c.progress or (run.act and run.act[c.id] and run.act[c.id].count > 0) then
				s = ChatAgentName(c) .. " is working on #" .. id .. " - " .. ActivityLine(c)
			elseif rec and not rec.acked then
				s = "Sending #" .. id .. (rec.tries and rec.tries > 1 and (" (try " .. rec.tries .. "/" .. STRIP_TRIES .. ")") or "") .. "..."
				local state = WoWAI.BridgeState()
				if state == "down" then s = s .. " - bridge not seen lately, is the bridge running?" end
			else
				s = "Waiting for #" .. id .. " (checked " .. (run.polls or 0) .. "x)"
				if elapsed > 45 then
					s = s .. " - no sign of the bridge. Is the bridge running? /wow-ai resend"
				end
			end
		else
			s = "Waiting for reply #" .. id .. ". Enter or Refresh checks now"
			if db.settings.autoRefresh then
				s = s .. "; auto on next keypress after " .. db.settings.interval .. "s"
			end
		end
	elseif not WoWAI.IsConnected() then
		if run.connectingAt and run.sendOnConnect then
			s = "Connecting to the bridge... your message goes out as soon as it answers"
		elseif run.connectingAt then
			s = "Connecting to the bridge..."
		elseif run.connectFailed then
			s = "No answer from the bridge. Is it running (npm start)? Connect tries again"
		elseif WoWAI.BridgeState() == "stale" then
			s = "Bridge not seen for a while - click Reconnect"
		else
			s = "Not connected - start the bridge, then click Connect"
		end
	elseif c and c.draft and c.draft ~= "" then
		s = "Reply arrived. Your draft is back in the box - Enter to send it"
	elseif run.restoring then
		s = "Connecting to the bridge..."
	else
		s = "Ready"
	end
	ui.status:SetText(s)
	run.statusText = s
	WoWAI.UpdateDot()
	WoWAI.UpdateConnect()
	if ui.title then
		local t = c and Display(c.name) or "WoW AI"
		local folder = FolderName(ChatFolder(c))
		if folder ~= "" then t = t .. "  |cff888888" .. Display(folder) .. "|r" end
		if c and c.agent and c.agent ~= "" then t = t .. "  |cff888888" .. AgentName(c.agent) .. "|r" end
		ui.title:SetText(t)
	end
	local cwdText
	if c and c.cwd ~= "" then
		cwdText = Display(c.cwd)
	elseif run.bridgeCwd then
		cwdText = Display(run.bridgeCwd) .. " (bridge default)"
	else
		cwdText = "(bridge default - start the bridge in a folder, or right-click the chat and pick Folder)"
	end
	local agentText
	if c and c.agent and c.agent ~= "" then
		agentText = AgentName(c.agent)
	elseif run.bridgeAgent then
		agentText = AgentName(run.bridgeAgent) .. " (bridge default)"
	else
		agentText = "(bridge default)"
	end
	ui.cwd:SetText("cwd: " .. cwdText .. "   agent: " .. agentText .. "   mode: " .. mode)
	if ui.resend then ui.resend:SetShown(c and c.pendingId ~= nil and mode == "pixel") end
	if ui.stop then ui.stop:SetShown(c and c.pendingId ~= nil or false) end
	WoWAI.UpdateChips()
	if ui.refresh then ui.refresh:SetShown(mode ~= "pixel" or run.slotsExhausted or run.slotsMissing or false) end
	WoWAI.UpdateMini()
end

-- Agents answer in markdown. FontStrings have no markup of their own, so the
-- common parts are turned into colour: headings, bullets, **bold**, `code`,
-- fenced code blocks, rules and [text](url) links. Everything else is left as
-- written. Pipes are doubled first so nothing in a reply can be read as a UI
-- escape sequence.
local MD = {
	heading = "|cffffd100", bold = "|cffffffff", code = "|cff9fd6ff",
	block = "|cffa8c8a0", dim = "|cff808080", link = "|cff7ec8ff",
}

local function RichInline(line)
	line = line:gsub("`([^`]+)`", MD.code .. "%1|r")
	line = line:gsub("%*%*([^%*]+)%*%*", MD.bold .. "%1|r")
	line = line:gsub("%[([^%]]+)%]%((https?://[^%)%s]+)%)", "%1 " .. MD.link .. "(%2)|r")
	return line
end

function WoWAI.Rich(text)
	local out, inBlock = {}, false
	for line in (tostring(text or ""):gsub("\r", ""):gsub("|", "||") .. "\n"):gmatch("(.-)\n") do
		if line:match("^%s*```") then
			inBlock = not inBlock
		elseif inBlock then
			out[#out + 1] = MD.block .. "  " .. line .. "|r"
		else
			local heading = line:match("^%s*#+%s+(.+)$")
			local indent, item = line:match("^(%s*)[%-%*%+]%s+(.+)$")
			if heading then
				out[#out + 1] = MD.heading .. heading:gsub("%*%*", ""):gsub("`", "") .. "|r"
			elseif line:match("^%s*[%-%*_][%-%*_][%-%*_]+%s*$") then
				out[#out + 1] = MD.dim .. "--------------------|r"
			elseif item then
				out[#out + 1] = indent .. "  " .. MD.heading .. "-|r " .. RichInline(item)
			else
				out[#out + 1] = RichInline(line)
			end
		end
	end
	return table.concat(out, "\n")
end

-- Transcript font size: nil = the game's chat font as it is.
local function ApplyFont(fs)
	local size = db and db.settings.fontSize
	if not size or not fs or not fs.SetFont then return end
	local path, _, flags = Try(ChatFontNormal and ChatFontNormal.GetFont, ChatFontNormal)
	if type(path) == "string" then pcall(fs.SetFont, fs, path, size, flags or "") end
end

-- One message bubble: accent bar, colored label, timestamp, wrapped body.
local function GetBubble(i)
	local b = ui.bubbles[i]
	if b then return b end
	b = CreateFrame("Frame", nil, ui.content, "BackdropTemplate")
	b:SetBackdrop(RoundedBackdrop(14))
	b.who = b:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
	b.who:SetPoint("TOPLEFT", b, "TOPLEFT", 11, -7)
	b.who:SetJustifyH("LEFT")
	b.when = b:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	b.when:SetPoint("TOPRIGHT", b, "TOPRIGHT", -10, -7)
	b.body = b:CreateFontString(nil, "OVERLAY", "ChatFontNormal")
	b.body:SetPoint("TOPLEFT", b.who, "BOTTOMLEFT", 0, -4)
	b.body:SetJustifyH("LEFT")
	b.body:SetJustifyV("TOP")
	b.body:SetWordWrap(true)
	b.body:SetNonSpaceWrap(true)
	b.allow = MakeButton(b, "Allow", 160, function(self)
		WoWAI.Allow(self.chatId, self.rules)
	end)
	b.allow:SetPoint("TOPLEFT", b.body, "BOTTOMLEFT", 0, -6)
	b.allow:Hide()
	b.macroBtns = {}
	-- FontStrings can't be selected, so a click opens the message in the copy box.
	b:EnableMouse(true)
	b:SetScript("OnMouseUp", function(self, button)
		if button == "LeftButton" and self.text and self.text ~= "" then WoWAI.ShowCopy(self.text) end
	end)
	ui.bubbles[i] = b
	return b
end

function WoWAI.Render()
	local c = ActiveChat()
	-- Nothing to lay out while the window is collapsed or hidden: the status
	-- line, mini bar and chat list are cheap, the bubbles wait for the next show.
	if ui.frame and not ui.frame:IsShown() then
		run.renderPending = true
		WoWAI.UpdateStatus()
		WoWAI.RenderChatList()
		return
	end
	run.renderPending = nil
	if ui.content and c then
		local width = ui.scroll:GetWidth()
		if not width or width < 80 then width = 400 end
		ui.content:SetWidth(width)
		-- Stay at the bottom only if the reader is there (or just sent or switched
		-- chats): scrolled up to read, the transcript holds still while the agent works.
		local range = tonumber(ui.scroll:GetVerticalScrollRange()) or 0
		local pos = tonumber(ui.scroll.GetVerticalScroll and ui.scroll:GetVerticalScroll()) or 0
		local stick = run.stickBottom or run.shownChat ~= c.id or (range - pos) < 30
		run.stickBottom, run.shownChat = nil, c.id
		local y, n = 0, 0
		local function Place(role, text, when, dim, denied, agent, macros, runsOn)
			n = n + 1
			local b = GetBubble(n)
			local st = ROLE_STYLE[role] or ROLE_STYLE.system
			-- Your own messages sit to the right, like in a messenger.
			local indent = role == "user" and math.floor(width * 0.14) or 0
			b:SetWidth(width - indent)
			b:SetBackdropColor(st.bg[1], st.bg[2], st.bg[3], st.bg[4])
			b:SetBackdropBorderColor(st.color[1], st.color[2], st.color[3], dim and 0.35 or 0.75)
			-- A reply is labelled with what wrote it: the agent, then its model and effort.
			local who = st == ROLE_STYLE.assistant and ReplyAgentName(c, agent) or st.label
			if st == ROLE_STYLE.assistant and runsOn and runsOn ~= "" then who = who .. "  |cff888888" .. Display(runsOn) .. "|r" end
			b.who:SetText(who)
			b.who:SetTextColor(st.color[1], st.color[2], st.color[3])
			b.when:SetText(when or "")
			b.body:SetWidth(width - indent - 22)
			ApplyFont(b.body)
			if st == ROLE_STYLE.assistant and not dim and db.settings.markdown then
				b.body:SetText(WoWAI.Rich(text))
			else
				b.body:SetText(Display(text))
			end
			if dim then
				b.body:SetTextColor(0.72, 0.72, 0.72)
			else
				b.body:SetTextColor(0.93, 0.93, 0.93)
			end
			local h = b.body:GetStringHeight()
			if not h or h < 1 then h = 14 end
			local extra = 0
			if denied then
				local label = "Allow " .. table.concat(denied, ", ") .. " & retry"
				b.allow:SetText(label)
				b.allow:SetWidth(math.min(width - 24, math.max(160, b.allow:GetFontString():GetStringWidth() + 30)))
				b.allow.chatId = c.id
				b.allow.rules = denied
				b.allow:Show()
				extra = 28
			else
				b.allow:Hide()
			end
			-- One button per macro the agent handed over.
			local shownMacros = 0
			for k, m in ipairs(macros or {}) do
				local mb = b.macroBtns[k]
				if not mb then
					mb = MakeButton(b, "Macro", 160, function(self) WoWAI.InstallMacro(self.macro) end)
					mb:SetScript("OnEnter", function(self)
						GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
						GameTooltip:AddLine(Display(self.macro.name))
						GameTooltip:AddLine(Display(self.macro.body), 1, 1, 1, true)
						GameTooltip:Show()
					end)
					mb:SetScript("OnLeave", function() GameTooltip:Hide() end)
					b.macroBtns[k] = mb
				end
				mb.macro = m
				mb:SetText(WoWAI.MacroLabel(m))
				mb:SetWidth(math.min(width - 24, math.max(160, mb:GetFontString():GetStringWidth() + 30)))
				mb:ClearAllPoints()
				mb:SetPoint("TOPLEFT", b.body, "BOTTOMLEFT", 0, -6 - extra)
				mb:Show()
				extra = extra + 28
				shownMacros = k
			end
			for k = shownMacros + 1, #b.macroBtns do b.macroBtns[k]:Hide() end
			b:SetHeight(7 + 12 + 4 + h + 10 + extra)
			b:ClearAllPoints()
			b:SetPoint("TOPLEFT", ui.content, "TOPLEFT", indent, -y)
			b.text = text
			b:Show()
			y = y + b:GetHeight() + 6
		end
		local last = #c.history
		for i = 1, last do
			local m = c.history[i]
			-- The Allow button only makes sense on the newest reply, and only while idle.
			local denied = (i == last and not c.pendingId and type(m.denied) == "table" and #m.denied > 0) and m.denied or nil
			Place(m.role, m.text, m.t and date("%H:%M", m.t) or "", false, denied, m.agent, m.macros, RunsOn(m.model, m.effort))
		end
		if c.pendingId then
			local p = c.progress
			local head = c.queued and "queued - waiting for a free agent on the bridge" or ("working... " .. ActivityLine(c))
			if run.statusText and run.statusText ~= "" then head = head .. "\n" .. run.statusText end
			Place("assistant", (p and p ~= "") and (head .. "\n\n" .. p) or head, "", true, nil, ChatAgent(c), nil, RunsOn(ChatModel(c), ChatEffort(c)))
		elseif #c.history == 0 then
			if run.restoring then
				Place("system", "Connecting to the bridge and restoring your chats...", "", true)
			elseif not WoWAI.IsConnected() then
				Place("system", "Not connected to the bridge. Start it (npm start in the wow-ai folder, or wow-ai in your project), then click Connect below.", "", true)
			else
				Place("system", "Click the box below and type to start. Shift-click an item, spell or quest to link it into your message. /wow-ai help lists the commands; /ai <text> works from the game chat too. Enter sends, Shift+Enter is a new line, Up recalls what you sent.", "", true)
			end
		end
		for i = n + 1, #ui.bubbles do
			ui.bubbles[i]:Hide()
		end
		ui.content:SetHeight(math.max(y, 1))
		if stick then
			C_Timer.After(0.05, function()
				if ui.scroll then
					ui.scroll:SetVerticalScroll(ui.scroll:GetVerticalScrollRange())
				end
			end)
		end
	end
	-- A chat with nothing in it offers a few ways to start.
	if ui.starters then ui.starters:SetShown(c ~= nil and #c.history == 0 and not c.pendingId) end
	WoWAI.UpdateStatus()
	WoWAI.RenderChatList()
end

---------------------------------------------------------------------------
-- Chat state, the chat list's rows and the chips above the input box
---------------------------------------------------------------------------

-- What a chat is doing, for its row in the chat list and its tooltip:
-- a key, a colour and a few words.
local function ChatState(c)
	if c.pendingId then
		local rec = run.outbound[c.pendingId]
		local a = run.act and run.act[c.id]
		local elapsed = a and a.startedAt and (" " .. FmtDur(GetTime() - a.startedAt)) or ""
		if c.queued then return "queued", 0.45, 0.70, 1.00, "queued" .. elapsed end
		if rec and not rec.acked then return "sending", 0.80, 0.80, 0.55, "sending" end
		return "working", 1.00, 0.82, 0.00, "working" .. elapsed
	end
	if (c.unread or 0) > 0 then return "unread", 0.33, 1.00, 0.33, c.unread == 1 and "new reply" or (c.unread .. " new replies") end
	if c.last == "error" then return "error", 0.90, 0.25, 0.25, "error" end
	if c.last == "stopped" then return "stopped", 0.80, 0.50, 0.25, "stopped" end
	return "idle", 0.45, 0.45, 0.45, "idle"
end

-- "Claude · fable · high": what a chat's next message runs on.
local function ChatRunsOn(c)
	local on = RunsOn(ChatModel(c), ChatEffort(c))
	return ChatAgentName(c) .. (on ~= "" and (" · " .. on) or "")
end

-- One line saying what last happened in a chat: the agent's newest action
-- while it works, else the start of the last message.
local function LastAction(c)
	if c.pendingId and c.progress and c.progress ~= "" then
		local line
		for l in (c.progress .. "\n"):gmatch("(.-)\n") do
			if l:match("%S") then line = l end
		end
		if line then return line end
	end
	local m = c.history[#c.history]
	if not m or not m.text then return "" end
	local who = m.role == "user" and "You: " or m.role == "assistant" and (ReplyAgentName(c, m.agent) .. ": ") or ""
	local flat = (m.text:gsub("%s+", " "))
	if #flat > 160 then flat = flat:sub(1, 160) .. "..." end
	return who .. flat
end

-- The details tooltip of a chat row.
function WoWAI.ChatTooltip(owner, chatId)
	local c = FindChat(chatId)
	if not c then return end
	local _, r, g, b, state = ChatState(c)
	GameTooltip:SetOwner(owner, "ANCHOR_RIGHT")
	GameTooltip:SetText(Display(c.name), 1, 1, 1)
	GameTooltip:AddLine(Display(ChatRunsOn(c)), 0.75, 0.75, 0.75)
	local folder = ChatFolder(c)
	if folder ~= "" then GameTooltip:AddLine("Folder: " .. Display(folder), 0.75, 0.75, 0.75, true) end
	GameTooltip:AddLine("Status: " .. state .. (c.pendingId and (" (#" .. c.pendingId .. ")") or ""), r, g, b)
	if c.pendingId and not c.queued then GameTooltip:AddLine(ActivityLine(c), 0.75, 0.75, 0.75, true) end
	local last = LastAction(c)
	if last ~= "" then GameTooltip:AddLine(Display(last), 0.9, 0.9, 0.9, true) end
	GameTooltip:AddLine(#c.history .. (#c.history == 1 and " message" or " messages") .. ". Right-click: rename, folder, agent.", 0.5, 0.5, 0.5, true)
	GameTooltip:Show()
end

-- Open a chat (a click on its row in the list).
function WoWAI.OpenChat(id)
	WoWAI.SwitchChat(id)
end

-- A small pick list of our own (like the chat menu): a title and up to
-- PICK_MAX rows, opened above the chip that owns it.
local PICK_MAX = 12
local PICK_W = 190

function WoWAI.ShowPick(anchor, title, items)
	local menu = ui.pick
	if not menu then return end
	if menu:IsShown() and menu.owner == anchor then
		menu:Hide()
		return
	end
	menu.owner, menu.away = anchor, 0
	menu.title:SetText(title)
	local n = 0
	for i, it in ipairs(items) do
		local b = menu.items[i]
		if not b then break end
		n = i
		b.label:SetText((it.checked and "|cffffd100>|r " or "   ") .. Display(it.label))
		b.fn = it.fn
		b:Show()
	end
	for i = n + 1, #menu.items do menu.items[i]:Hide() end
	menu.count = n
	menu:SetHeight(24 + n * 20 + 8)
	menu:ClearAllPoints()
	menu:SetPoint("BOTTOMLEFT", anchor, "TOPLEFT", 0, 2)
	menu:Show()
end

-- What each chip offers for the active chat.
local function AgentItems(c)
	local items = { { label = "Default" .. (run.bridgeAgent and (" (" .. AgentName(run.bridgeAgent) .. ")") or ""), checked = (c.agent or "") == "", fn = function() WoWAI.SetAgent("", c) end } }
	for _, id in ipairs(run.bridgeAgents or { "claude", "codex", "grok", "agy", "hermes" }) do
		items[#items + 1] = { label = AgentName(id), checked = c.agent == id, fn = function() WoWAI.SetAgent(id, c) end }
	end
	return items
end

local function ModelItems(c)
	local info = AgentInfo(ChatAgent(c))
	local default = info and info.model and info.model ~= "" and info.model or nil
	local items = { { label = "Default" .. (default and (" (" .. default .. ")") or ""), checked = (c.model or "") == "", fn = function() WoWAI.SetModel("", c, true) end } }
	local listed = false
	for _, m in ipairs((info and type(info.models) == "table" and info.models) or {}) do
		if m == c.model then listed = true end
		items[#items + 1] = { label = m, checked = c.model == m, fn = function() WoWAI.SetModel(m, c, true) end }
	end
	if c.model and c.model ~= "" and not listed then
		items[#items + 1] = { label = c.model, checked = true, fn = function() end }
	end
	items[#items + 1] = { label = "Other...", fn = function() WoWAI.ModelPrompt(c.id) end }
	return items
end

local function EffortItems(c)
	local info = AgentInfo(ChatAgent(c))
	local list = (info and type(info.efforts) == "table") and info.efforts or EFFORTS
	if #list == 0 then
		return { { label = ChatAgentName(c) .. " takes no effort setting", fn = function() end } }
	end
	local default = info and info.effort and info.effort ~= "" and info.effort or nil
	local items = { { label = "Default" .. (default and (" (" .. default .. ")") or ""), checked = (c.effort or "") == "", fn = function() WoWAI.SetEffort("", c, true) end } }
	for _, e in ipairs(list) do
		items[#items + 1] = { label = e, checked = c.effort == e, fn = function() WoWAI.SetEffort(e, c, true) end }
	end
	return items
end

-- Repaint the chips from the active chat: a value the chat chose itself is
-- gold, one it takes from the bridge is plain.
function WoWAI.UpdateChips()
	if not ui.chips then return end
	local c = ActiveChat()
	if not c then return end
	local function Paint(key, name, value, own)
		local chip = ui.chips[key]
		if value == "" then value = "default" end
		chip.label:SetText("|cff888888" .. name .. "|r " .. (own and "|cffffd100" or "|cffffffff") .. Display(value) .. "|r")
		chip:SetWidth(chip.label:GetStringWidth() + 16)
	end
	Paint("agent", "Agent", ChatAgentName(c), c.agent ~= nil and c.agent ~= "")
	local model, ownModel = ChatModel(c)
	Paint("model", "Model", ShortModel(model), ownModel)
	local effort, ownEffort = ChatEffort(c)
	local info = AgentInfo(ChatAgent(c))
	if info and type(info.efforts) == "table" and #info.efforts == 0 then effort, ownEffort = "n/a", false end
	Paint("effort", "Effort", effort, ownEffort)
	local folder = FolderName(ChatFolder(c))
	Paint("folder", "Folder", folder, c.cwd ~= "")
end

-- The row of chips between the transcript and the input box, and their pick list.
function WoWAI.BuildChips(f, inputBg)
	local menu = CreateFrame("Frame", "WoWAIPickMenu", f, "BackdropTemplate")
	menu:SetSize(PICK_W, 60)
	menu:SetFrameStrata("DIALOG")
	Skin(menu, "window", 0.96, "frame", 12)
	menu:EnableMouse(true)
	menu.title = menu:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	menu.title:SetPoint("TOPLEFT", menu, "TOPLEFT", 10, -8)
	menu.title:SetPoint("RIGHT", menu, "RIGHT", -8, 0)
	menu.title:SetJustifyH("LEFT")
	menu.title:SetWordWrap(false)
	menu.items = {}
	for i = 1, PICK_MAX do
		local it = CreateFrame("Button", nil, menu)
		it:SetSize(PICK_W - 12, 20)
		it:SetPoint("TOPLEFT", menu, "TOPLEFT", 6, -4 - i * 20)
		local hl = it:CreateTexture(nil, "HIGHLIGHT")
		hl:SetAllPoints()
		Glow(hl, THEME.gold[1], THEME.gold[2], THEME.gold[3], 0.45)
		it.label = it:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		it.label:SetPoint("LEFT", it, "LEFT", 6, 0)
		it.label:SetPoint("RIGHT", it, "RIGHT", -4, 0)
		it.label:SetJustifyH("LEFT")
		it.label:SetWordWrap(false)
		it:SetScript("OnClick", function(self)
			menu:Hide()
			if self.fn then self.fn() end
		end)
		it:Hide()
		menu.items[i] = it
	end
	-- Close once the mouse has wandered away from the list and its chip.
	menu:SetScript("OnUpdate", function(self, dt)
		if not MouseIsOver then return end
		if MouseIsOver(self) or (self.owner and MouseIsOver(self.owner)) then
			self.away = 0
		else
			self.away = (self.away or 0) + dt
			if self.away > 0.6 then self:Hide() end
		end
	end)
	menu:Hide()
	ui.pick = menu

	ui.chips = {}
	local prev
	local function Chip(key, tipTitle, tipText, onClick)
		local b = CreateFrame("Button", nil, f, "BackdropTemplate")
		b:SetSize(80, 20)
		Skin(b, "raised", 0.70, "edge", 9)
		local hl = b:CreateTexture(nil, "HIGHLIGHT")
		hl:SetPoint("TOPLEFT", b, "TOPLEFT", 2, -2)
		hl:SetPoint("BOTTOMRIGHT", b, "BOTTOMRIGHT", -2, 2)
		hl:SetColorTexture(1, 1, 1, 0.12)
		hl:SetBlendMode("ADD")
		b.label = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		b.label:SetPoint("LEFT", b, "LEFT", 8, 0)
		b:SetScript("OnClick", onClick)
		b:SetScript("OnEnter", function(self)
			if menu:IsShown() then return end
			GameTooltip:SetOwner(self, "ANCHOR_TOP")
			GameTooltip:SetText(tipTitle)
			GameTooltip:AddLine(tipText, 0.8, 0.8, 0.8, true)
			GameTooltip:Show()
		end)
		b:SetScript("OnLeave", function() GameTooltip:Hide() end)
		if prev then
			b:SetPoint("LEFT", prev, "RIGHT", 4, 0)
			prev = b
		else
			b:SetPoint("BOTTOMLEFT", inputBg, "TOPLEFT", 0, 4)
			prev = b
		end
		ui.chips[key] = b
		return b
	end
	Chip("agent", "Agent", "Which coding agent this chat talks to. Changing it starts a fresh session.", function(self)
		local c = ActiveChat()
		if c then GameTooltip:Hide() WoWAI.ShowPick(self, "Agent for this chat", AgentItems(c)) end
	end)
	Chip("model", "Model", "The model this chat runs on, from its next message. The session carries on.", function(self)
		local c = ActiveChat()
		if c then GameTooltip:Hide() WoWAI.ShowPick(self, "Model for this chat", ModelItems(c)) end
	end)
	Chip("effort", "Effort", "How hard the agent thinks: higher is slower and more thorough.", function(self)
		local c = ActiveChat()
		if c then GameTooltip:Hide() WoWAI.ShowPick(self, "Effort for this chat", EffortItems(c)) end
	end)
	Chip("folder", "Folder", "The folder this chat's agent works in. Changing it starts a fresh session.", function()
		menu:Hide()
		WoWAI.FolderPrompt()
	end)
end

-- Copy box (/wow-ai copy): a selectable EditBox with the last reply pre-highlighted for Ctrl+C.
function WoWAI.ShowCopy(text)
	if not ui.copy then
		local cf = CreateFrame("Frame", "WoWAICopy", UIParent, "BackdropTemplate")
		cf:SetSize(560, 320)
		cf:SetPoint("CENTER")
		cf:SetFrameStrata("DIALOG")
		cf:SetMovable(true)
		cf:SetClampedToScreen(true)
		cf:EnableMouse(true)
		cf:RegisterForDrag("LeftButton")
		cf:SetScript("OnDragStart", cf.StartMoving)
		cf:SetScript("OnDragStop", cf.StopMovingOrSizing)
		Skin(cf, "window", 0.96, "frame", 16)
		tinsert(UISpecialFrames, "WoWAICopy")

		local t = cf:CreateFontString(nil, "OVERLAY", "GameFontNormal")
		t:SetPoint("TOPLEFT", cf, "TOPLEFT", 14, -12)
		t:SetText("Text is selected - press Ctrl+C, then Esc")

		local x = CreateFrame("Button", nil, cf, "UIPanelCloseButton")
		x:SetPoint("TOPRIGHT", cf, "TOPRIGHT", -4, -4)

		local sc = CreateFrame("ScrollFrame", "WoWAICopyScroll", cf, "UIPanelScrollFrameTemplate")
		sc:SetPoint("TOPLEFT", cf, "TOPLEFT", 14, -36)
		sc:SetPoint("BOTTOMRIGHT", cf, "BOTTOMRIGHT", -32, 14)
		local eb = CreateFrame("EditBox", "WoWAICopyBox", sc)
		eb:SetMultiLine(true)
		eb:SetAutoFocus(false)
		eb:SetFontObject(ChatFontNormal)
		eb:SetMaxLetters(0)
		eb:SetSize(500, 260)
		eb:SetScript("OnEscapePressed", function() cf:Hide() end)
		sc:SetScrollChild(eb)
		sc:HookScript("OnSizeChanged", function(self, w) eb:SetWidth(w) end)
		ui.copy, ui.copyBox = cf, eb
	end
	ui.copyBox:SetText(text)
	ui.copy:Show()
	ui.copyBox:SetFocus()
	ui.copyBox:HighlightText()
end

local CHAT_ROW_H = 38 -- a chat's row in the list: two lines

function WoWAI.RenderChatList()
	if not ui.chatButtons then return end
	-- As many rows as the panel has room for; the wheel moves the window over the list.
	local room = (ui.panel and ui.panel:GetHeight() or 400) - 38 - 24
	local visible = math.max(1, math.min(#ui.chatButtons, math.floor(room / (CHAT_ROW_H + 2))))
	local offset = math.max(0, math.min(run.chatOffset or 0, #db.chats - visible))
	run.chatOffset = offset
	local working, waiting = 0, 0
	for _, c in ipairs(db.chats) do
		if c.pendingId then
			if c.queued then waiting = waiting + 1 else working = working + 1 end
		end
	end
	for i, btn in ipairs(ui.chatButtons) do
		local c = i <= visible and db.chats[offset + i] or nil
		if c then
			local key, r, g, b, state = ChatState(c)
			btn.chatId, btn.key = c.id, key
			btn.label:SetText(Display(c.name))
			btn.dot:SetColorTexture(r, g, b, 1)
			btn.state:SetText(key == "idle" and "" or state)
			btn.state:SetTextColor(r, g, b)
			btn.state:SetWidth(key == "idle" and 1 or (btn.state:GetStringWidth() + 2))
			-- While it works the second line is the live action; otherwise what answers here and where.
			local sub
			if c.pendingId then
				sub = LastAction(c)
			else
				local folder = FolderName(ChatFolder(c))
				sub = RunsOn(ChatModel(c), ChatEffort(c))
				if sub == "" then sub = ChatAgentName(c) end
				if folder ~= "" then sub = folder .. " · " .. sub end
			end
			btn.sub:SetPoint("RIGHT", btn, "RIGHT", c.pendingId and -48 or -26, 0)
			btn.sub:SetText(Display(sub))
			btn.stop:SetShown(c.pendingId ~= nil)
			if c.pendingId then btn.del:Hide() end
			btn.selected:SetShown(c.id == db.activeChat)
			btn:Show()
		else
			btn:Hide()
		end
	end
	if ui.panelFoot then
		local p = run.bridgeParallel
		local foot = working .. " working" .. (waiting > 0 and (", " .. waiting .. " queued") or "")
		if p and (p.max or 0) > 0 then foot = foot .. "  (max " .. p.max .. ")" end
		if #db.chats > visible then foot = foot .. "  -  scroll for more" end
		ui.panelFoot:SetText(foot)
	end
end

function WoWAI.UpdateMini()
	if not ui.miniBadge then return end
	local unread, working = 0, 0
	for _, c in ipairs(db.chats) do
		unread = unread + (c.unread or 0)
		if c.pendingId then working = working + 1 end
	end
	local t
	if working > 0 and unread > 0 then
		t = "|cff55ff55" .. unread .. " new|r |cffffd100" .. working .. " working|r"
	elseif working > 0 then
		t = "|cffffd100" .. (working == 1 and "working..." or (working .. " working...")) .. "|r"
	elseif unread > 0 then
		t = "|cff55ff55" .. unread .. (unread == 1 and " new reply" or " new replies") .. "|r"
	else
		t = "|cff999999idle|r"
	end
	ui.miniBadge:SetText(t)
	if ui.miniPulse then
		if unread > 0 then
			if not ui.miniPulse:IsPlaying() then ui.miniPulse:Play() end
		else
			ui.miniPulse:Stop()
			ui.miniBadge:SetAlpha(1)
		end
	end
end

local ECHO_DEFAULT = 4000 -- characters of a reply to print into the game chat ("/wow-ai echo <n>")

local function ChatLinks(chat)
	return "  |Hwowai:reply:" .. chat.id .. "|h|cff55ff55[reply]|r|h |Hwowai:open:" .. chat.id .. "|h|cff7ec8ff[open]|r|h"
end

local SUMMARY_LINES = 3 -- lines of the agent's TL;DR block printed in "summary" mode
local SUMMARY_FALLBACK_LINES = 2 -- lines of the reply shown when it came without one

-- Print a reply into the game chat: prefix on the first line, then the text line
-- by line up to the limit, then clickable links. `short` prints one preview line.
-- `summary` (the default) prints the TL;DR block the bridge split off the reply,
-- or the first lines of the reply when the agent didn't write one; the full text
-- is in the window, behind [open].
local function EchoToChat(chat, text, agent, summary)
	local mode = db.settings.echo
	if mode == "off" then return end
	local prefix = "|cff7ec8ff[" .. ReplyAgentName(chat, agent) .. " · " .. Display(chat.name) .. "]|r "
	local body = Display(text)
	if mode == "short" then
		local flat = (body:gsub("%s+", " "))
		if #flat > 200 then flat = Utf8CutBytes(flat, 200) .. " ..." end
		print(prefix .. flat .. ChatLinks(chat))
		return
	end
	if mode == "summary" then
		local source, max = Display(summary or ""), SUMMARY_LINES
		if not source:match("%S") then source, max = body, SUMMARY_FALLBACK_LINES end
		local lines, total = {}, 0
		for line in (source .. "\n"):gmatch("(.-)\n") do
			if line:match("%S") then
				total = total + 1
				if total <= max then table.insert(lines, line) end
			end
		end
		for i, line in ipairs(lines) do
			print((i == 1 and prefix or "    ") .. line)
		end
		if total > max then
			print("    |cff888888... click [open] to read it all|r")
		end
		print("    " .. ChatLinks(chat):sub(3))
		return
	end
	local limit = tonumber(mode) or ECHO_DEFAULT
	local first, shown = true, 0
	for line in (body .. "\n"):gmatch("(.-)\n") do
		if line:match("%S") then
			if shown + #line > limit then
				print("    |cff888888... " .. (#body - shown) .. " more characters, click [open] to read it all|r")
				break
			end
			print((first and prefix or "    ") .. line)
			first = false
			shown = shown + #line
		end
	end
	print("    " .. ChatLinks(chat):sub(3))
end

-- A reply landed. Always play the sound and echo it to the game chat; if that
-- chat isn't on screen, also flash the screen text and light up the mini bar.
function WoWAI.Notify(chat, text, agent, summary)
	pcall(PlaySound, 3081)
	WoWAI.UpdateMini()
	-- Until a real whisper arrives, /r replies to this chat (with /wow-ai rkey on).
	run.lastMessenger = "agent"
	run.lastReplyChat = chat.id
	EchoToChat(chat, text, agent, summary)
	if ui.frame and ui.frame:IsShown() and db.activeChat == chat.id then return end
	if UIErrorsFrame then
		UIErrorsFrame:AddMessage(ReplyAgentName(chat, agent) .. " replied in " .. Display(chat.name), 0.5, 0.8, 1, 1)
	end
end

-- /r goes to the agent when it was the last one to message you, exactly like
-- whisper reply, and the box shows a "To Codex [chat]:" header while you type.
--
-- The chat type underneath is left alone (a custom type would leak into chat
-- settings); instead the box remembers an agent target, the header is repainted
-- over the game's own, and the send entry points are intercepted. Any other chat
-- type, Tab, Esc or a cleared box drops the target again.
local AGENT_R, AGENT_G, AGENT_B = 0.49, 0.78, 1.0

local function PaintAgentHeader(eb, chat)
	local header = _G[eb:GetName() .. "Header"]
	local suffix = _G[eb:GetName() .. "HeaderSuffix"]
	if not header then return end
	eb.agentPainting = true
	eb:UpdateHeader() -- lay out normally first, then repaint
	eb.agentPainting = nil
	header:SetWidth(0)
	header:SetText("To " .. ChatAgentName(chat) .. " [" .. Display(chat.name) .. "]: ")
	header:SetTextColor(AGENT_R, AGENT_G, AGENT_B)
	if suffix then suffix:Hide() end
	eb:SetTextInsets(15 + header:GetWidth(), 13, 0, 0)
	eb:SetTextColor(AGENT_R, AGENT_G, AGENT_B)
end

local function SendBoxToAgent(eb)
	local chat = FindChat(eb.agentTarget)
	local text = Trim(eb:GetText() or "")
	eb.agentTarget = nil
	eb:ClearChat()
	if chat and db.activeChat ~= chat.id then WoWAI.SwitchChat(chat.id) end
	if text ~= "" then
		WoWAI.Send(text)
	else
		WoWAI.Toggle(true)
		if ui.input then ui.input:SetFocus() end
	end
end

function WoWAI.HookReplyCommand()
	if not (db and db.settings.replyHook) then return end
	for i = 1, (NUM_CHAT_WINDOWS or 10) do
		local eb = _G["ChatFrame" .. i .. "EditBox"]
		if eb and eb.ProcessChatType and not eb.agentReplyHooked then
			eb.agentReplyHooked = true

			local origProcess = eb.ProcessChatType
			eb.ProcessChatType = function(self, msg, index, send, ...)
				if index ~= "REPLY" then
					self.agentTarget = nil
					return origProcess(self, msg, index, send, ...)
				end
				if not (db and run.lastMessenger == "agent") then
					return origProcess(self, msg, index, send, ...)
				end
				local chat = FindChat(run.lastReplyChat) or ActiveChat()
				if send == 1 then
					self:SetText(msg or "")
					self.agentTarget = chat and chat.id
					SendBoxToAgent(self)
					return true
				end
				self.agentTarget = chat and chat.id
				self:SetText(msg or "")
				if chat then PaintAgentHeader(self, chat) end
				return true
			end

			-- Enter arrives here; nothing below us ever sees an agent-targeted box.
			for _, name in ipairs({ "SendMessage", "SendText" }) do
				local orig = eb[name]
				if orig then
					eb[name] = function(self, ...)
						if self.agentTarget then
							SendBoxToAgent(self)
							return
						end
						return orig(self, ...)
					end
				end
			end

			-- Anything that repaints the header normally (Tab, /s, sticky reset) ends agent mode.
			hooksecurefunc(eb, "UpdateHeader", function(self)
				if not self.agentPainting then self.agentTarget = nil end
			end)
			hooksecurefunc(eb, "ClearChat", function(self)
				self.agentTarget = nil
			end)
		end
	end
end

-- Clicks on our [reply] / [open] links in the chat frame.
hooksecurefunc("SetItemRef", function(link)
	local action, chatId = tostring(link):match("^wowai:(%a+):(%w+)")
	if not action or not db then return end
	if FindChat(chatId) then WoWAI.SwitchChat(chatId) end
	WoWAI.Toggle(true)
	if action == "reply" and ui.input then ui.input:SetFocus() end
end)

-- Shift-clicking an item, spell, quest or name puts its link into the chat box
-- being typed in. Blizzard's insert function only knows its own boxes, so when
-- ours has the keyboard, take the link too. With no box focused the shift-click
-- keeps its normal meaning (splitting a stack, for one).
--
-- On this client (modern UI code, Blizzard_ChatFrameUtil) every shift-click
-- ends in ChatFrameUtil.InsertLink; ChatEdit_InsertLink is the older global
-- name, hooked only where the new one is missing so one click inserts once.
local function TakeLink(text)
	if text and text ~= "" and ui.input and ui.input:HasFocus() then
		ui.input:Insert(text)
	end
end
if type(ChatFrameUtil) == "table" and type(ChatFrameUtil.InsertLink) == "function" then
	hooksecurefunc(ChatFrameUtil, "InsertLink", TakeLink)
elseif type(ChatEdit_InsertLink) == "function" then
	hooksecurefunc("ChatEdit_InsertLink", TakeLink)
end

---------------------------------------------------------------------------
-- UI
---------------------------------------------------------------------------

local PANEL_W = 214

local function BuildUI()
	if ui.frame then return end
	local s = db.settings

	local f = CreateFrame("Frame", "WoWAIFrame", UIParent, "BackdropTemplate")
	ui.frame = f
	f:SetSize(s.width, s.height)
	if s.point then
		f:SetPoint(s.point, UIParent, s.relPoint or s.point, s.x or 0, s.y or 0)
	else
		f:SetPoint("CENTER")
	end
	-- MEDIUM and toplevel, like Blizzard's own panels: a panel opened later (an
	-- NPC's gossip, a vendor, the quest log) comes up in front, and clicking this
	-- window brings it forward again. DIALOG would sit on top of all of them.
	f:SetFrameStrata("MEDIUM")
	f:SetToplevel(true)
	if s.scale then f:SetScale(s.scale) end
	f:SetMovable(true)
	f:SetResizable(true)
	f:SetClampedToScreen(true)
	f:SetResizeBounds(640, 340)
	f:EnableMouse(true)
	f:RegisterForDrag("LeftButton")
	f:SetScript("OnDragStart", f.StartMoving)
	f:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		local point, _, relPoint, x, y = self:GetPoint()
		s.point, s.relPoint, s.x, s.y = point, relPoint, x, y
	end)
	ApplyFaction()
	f:SetBackdrop(DIALOG_BACKDROP)
	f:SetBackdropColor(1, 1, 1, s.alpha or 0.92)
	ui.solid = f:CreateTexture(nil, "BACKGROUND")
	ui.solid:SetPoint("TOPLEFT", f, "TOPLEFT", 11, -12)
	ui.solid:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -12, 11)
	ui.solid:SetColorTexture(0.035, 0.025, 0.025, (s.alpha or 0.92) * 0.85)
	-- The header plate with the addon's name, as on every Blizzard dialog.
	local plate = f:CreateTexture(nil, "OVERLAY")
	plate:SetTexture("Interface\\DialogFrame\\UI-DialogBox-Header")
	plate:SetSize(300, 64)
	plate:SetPoint("TOP", f, "TOP", 0, 12)
	local plateText = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	plateText:SetPoint("TOP", plate, "TOP", 0, -14)
	plateText:SetText("WoW AI")
	-- Light in the faction's colour falls on the header from above...
	local band = f:CreateTexture(nil, "BORDER")
	band:SetPoint("TOPLEFT", f, "TOPLEFT", 11, -12)
	band:SetPoint("TOPRIGHT", f, "TOPRIGHT", -12, -12)
	band:SetHeight(46)
	-- Everything painted in the faction's colours repaints from this list when
	-- the crest is clicked (WoWAI.SetFaction).
	ui.painters = {}
	local function Paint(fn) ui.painters[#ui.painters + 1] = fn; fn() end
	Paint(function() Gradient(band, "VERTICAL", THEME.accent[1], THEME.accent[2], THEME.accent[3], 0, 0.38) end)
	-- ...and a gold hairline closes it.
	local rule = f:CreateTexture(nil, "ARTWORK")
	rule:SetPoint("TOPLEFT", f, "TOPLEFT", 14, -58)
	rule:SetPoint("TOPRIGHT", f, "TOPRIGHT", -14, -58)
	rule:SetHeight(1)
	rule:SetColorTexture(THEME.gold[1], THEME.gold[2], THEME.gold[3], 0.35)
	-- The faction crest next to the chat's name.
	-- A click on it swaps the window to the other faction's colours.
	local crestButton = CreateFrame("Button", nil, f)
	crestButton:SetSize(30, 30)
	crestButton:SetPoint("TOPLEFT", f, "TOPLEFT", 18, -20)
	local emblem = crestButton:CreateTexture(nil, "ARTWORK")
	emblem:SetAllPoints()
	emblem:SetTexCoord(0.02, 0.62, 0.02, 0.62)
	Paint(function() emblem:SetTexture(THEME.crest) end)
	local emblemGlow = crestButton:CreateTexture(nil, "HIGHLIGHT")
	emblemGlow:SetAllPoints()
	emblemGlow:SetTexCoord(0.02, 0.62, 0.02, 0.62)
	emblemGlow:SetBlendMode("ADD")
	emblemGlow:SetAlpha(0.35)
	Paint(function() emblemGlow:SetTexture(THEME.crest) end)
	crestButton:SetScript("OnClick", function(self)
		WoWAI.SetFaction(ThemeFaction() == "Alliance" and "Horde" or "Alliance")
		if self:IsMouseOver() then self:GetScript("OnEnter")(self) end
	end)
	crestButton:SetScript("OnEnter", function(self)
		local now = ThemeFaction()
		GameTooltip:SetOwner(self, "ANCHOR_BOTTOMRIGHT")
		GameTooltip:SetText(now .. " colours")
		GameTooltip:AddLine("Click for " .. (now == "Alliance" and "Horde" or "Alliance") .. " colours.", 0.8, 0.8, 0.8, true)
		GameTooltip:Show()
	end)
	crestButton:SetScript("OnLeave", function() GameTooltip:Hide() end)
	ui.crest = crestButton
	f:Hide()
	tinsert(UISpecialFrames, "WoWAIFrame")

	-- Status light: green = bridge seen recently, yellow = stale, red = gone.
	local function MakeDot(parent)
		local holder = CreateFrame("Frame", nil, parent)
		holder:SetSize(16, 16)
		local dot = holder:CreateTexture(nil, "OVERLAY")
		dot:SetAllPoints()
		dot:SetTexture("Interface\\FriendsFrame\\StatusIcon-Offline")
		holder:EnableMouse(true)
		holder:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
			GameTooltip:SetText(dot.tip or "Bridge status", 0.9, 0.9, 0.9, 1, true)
			GameTooltip:Show()
		end)
		holder:SetScript("OnLeave", function() GameTooltip:Hide() end)
		return holder, dot
	end

	local dotHolder, dot = MakeDot(f)
	dotHolder:SetPoint("TOPLEFT", f, "TOPLEFT", 52, -22)
	ui.dot = dot

	local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
	title:SetPoint("LEFT", dotHolder, "RIGHT", 6, 0)
	title:SetText("WoW AI")
	ui.title = title

	local status = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	status:SetPoint("TOPLEFT", f, "TOPLEFT", 52, -40)
	status:SetPoint("RIGHT", f, "RIGHT", -122, 0)
	status:SetJustifyH("LEFT")
	ui.status = status

	-- Minimize button in the corner where a close X would be: this window is never
	-- closed from here, only collapsed to the mini bar (Esc does the same, see OnHide).
	-- The mini bar's own X is the one that hides everything.
	local mini
	if C_Texture and C_Texture.GetAtlasExists and C_Texture.GetAtlasExists("RedButton-MiniCondense") then
		-- Blizzard's own minimize button: the close button's chrome with a "condense" glyph.
		local ok, b = pcall(CreateFrame, "Button", nil, f, "UIPanelHideButtonNoScripts")
		if ok and b then mini = b end
	end
	if not mini then
		-- Older art: draw a dash on a plain button.
		mini = CreateFrame("Button", nil, f)
		mini:SetSize(24, 24)
		local dash = mini:CreateTexture(nil, "ARTWORK")
		dash:SetSize(10, 2)
		dash:SetPoint("CENTER", mini, "CENTER", 0, -3)
		dash:SetColorTexture(0.9, 0.9, 0.9, 1)
		local hl = mini:CreateTexture(nil, "HIGHLIGHT")
		hl:SetAllPoints()
		hl:SetColorTexture(1, 1, 1, 0.15)
	end
	-- Both header buttons are 22 px squares centred in the header band (46 px
	-- tall, 12 px inside the frame): 12 px above and below, 12 px from the edge
	-- and 8 px between them.
	mini:SetSize(22, 22)
	mini:SetPoint("TOPRIGHT", f, "TOPRIGHT", -24, -24)

	-- Settings: the gear next to it opens a panel of sliders and switches (BuildSettings).
	local gear = CreateFrame("Button", nil, f)
	gear:SetSize(22, 22)
	gear:SetPoint("RIGHT", mini, "LEFT", -8, 0)
	gear:SetNormalTexture("Interface\\Buttons\\UI-OptionsButton")
	gear:SetHighlightTexture("Interface\\Buttons\\UI-OptionsButton", "ADD")
	gear:SetScript("OnClick", function() WoWAI.ToggleSettings() end)
	gear:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_LEFT")
		GameTooltip:SetText("Settings")
		GameTooltip:AddLine("Opacity, size, text size and how the window behaves.", 0.8, 0.8, 0.8, true)
		GameTooltip:Show()
	end)
	gear:SetScript("OnLeave", function() GameTooltip:Hide() end)
	ui.gear = gear
	WoWAI.BuildSettings(f, gear)
	-- About: the "i" beside the gear says who made this and what else they make.
	local info = CreateFrame("Button", nil, f)
	info:SetSize(22, 22)
	info:SetPoint("RIGHT", gear, "LEFT", -8, 0)
	info:SetNormalTexture("Interface\\FriendsFrame\\InformationIcon")
	info:SetHighlightTexture("Interface\\FriendsFrame\\InformationIcon", "ADD")
	info:SetScript("OnClick", function() WoWAI.ToggleAbout() end)
	info:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_BOTTOMRIGHT")
		GameTooltip:SetText("About WoW AI")
		GameTooltip:AddLine("Who made this, and the other addons by the same author.", 0.8, 0.8, 0.8, true)
		GameTooltip:Show()
	end)
	info:SetScript("OnLeave", function() GameTooltip:Hide() end)
	ui.info = info
	WoWAI.BuildAbout(f, gear)
	mini:SetScript("OnClick", function() WoWAI.Minimize(true) end)
	mini:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_LEFT")
		GameTooltip:SetText("Minimize to the small bar  (Esc)")
		GameTooltip:AddLine("The agent keeps working; the bar shows when a reply lands.", 0.8, 0.8, 0.8, true)
		GameTooltip:Show()
	end)
	mini:SetScript("OnLeave", function() GameTooltip:Hide() end)

	-- Esc (via UISpecialFrames) just calls Hide(); treat that as a minimize unless
	-- we're hiding on purpose. Ignore hides caused by the whole UI going away.
	f:SetScript("OnHide", function()
		if ui.quitting then
			ui.quitting = nil
			return
		end
		if not db or not db.settings.shown or not UIParent:IsShown() then return end
		db.settings.minimized = true
		if ui.mini then ui.mini:Show() end
		WoWAI.UpdateMini()
	end)

	-- Left panel: chat list
	local panel = CreateFrame("Frame", nil, f, "BackdropTemplate")
	panel:SetPoint("TOPLEFT", f, "TOPLEFT", 20, -66)
	panel:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 20, 48)
	panel:SetWidth(PANEL_W)
	Skin(panel, "well", 0.45, "edge", 14)

	local newBtn = MakeButton(panel, "+ New chat", PANEL_W - 16, function() WoWAI.NewChat() end)
	newBtn:SetPoint("TOP", panel, "TOP", 0, -8)

	-- Per-chat menu: Rename, Folder and Agent, opened by right-clicking a chat
	-- row. A plain frame of our own rather than a Blizzard dropdown, so it looks
	-- the same on every client.
	local menu = CreateFrame("Frame", "WoWAIChatMenu", f, "BackdropTemplate")
	menu:SetSize(110, 4 * 20 + 12)
	menu:SetFrameStrata("DIALOG")
	Skin(menu, "window", 0.96, "frame", 12)
	menu:EnableMouse(true)
	menu.title = menu:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	menu.title:SetPoint("TOPLEFT", menu, "TOPLEFT", 10, -8)
	menu.title:SetPoint("RIGHT", menu, "RIGHT", -8, 0)
	menu.title:SetJustifyH("LEFT")
	menu.title:SetWordWrap(false)
	local function MenuItem(label, order, onClick)
		local it = CreateFrame("Button", nil, menu)
		it:SetSize(110 - 12, 20)
		it:SetPoint("TOPLEFT", menu, "TOPLEFT", 6, -6 - order * 20)
		local hl = it:CreateTexture(nil, "HIGHLIGHT")
		hl:SetAllPoints()
		Glow(hl, THEME.gold[1], THEME.gold[2], THEME.gold[3], 0.45)
		it.label = it:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		it.label:SetPoint("LEFT", it, "LEFT", 6, 0)
		it.label:SetText(label)
		it:SetScript("OnClick", function()
			menu:Hide()
			onClick(menu.chatId)
		end)
		return it
	end
	MenuItem("Rename...", 1, WoWAI.RenamePrompt)
	MenuItem("Folder...", 2, WoWAI.FolderPrompt)
	MenuItem("Agent...", 3, WoWAI.AgentPrompt)
	-- Close once the mouse has wandered away from the menu and the row it came from.
	menu:SetScript("OnUpdate", function(self, dt)
		if not MouseIsOver then return end
		if MouseIsOver(self) or (self.owner and MouseIsOver(self.owner)) then
			self.away = 0
		else
			self.away = (self.away or 0) + dt
			if self.away > 0.5 then self:Hide() end
		end
	end)
	menu:Hide()
	ui.chatMenu = menu

	function WoWAI.ShowChatMenu(chatId, anchor)
		local c = FindChat(chatId)
		if not c then return end
		if menu:IsShown() and menu.chatId == chatId then
			menu:Hide()
			return
		end
		menu.chatId = chatId
		menu.owner = anchor
		menu.away = 0
		menu.title:SetText(Display(c.name))
		menu:ClearAllPoints()
		menu:SetPoint("TOPLEFT", anchor, "BOTTOMLEFT", 8, 2)
		menu:Show()
	end

	-- One row per chat, each a small agent card: a status dot, the name and what
	-- the chat is doing on the first line, its last action (or what it runs on)
	-- on the second, Stop while it works, the trash can under the mouse. A click
	-- opens the chat; the mouse wheel scrolls the list when it is longer than the panel.
	ui.chatButtons = {}
	for i = 1, MAX_CHATS do
		local b = CreateFrame("Button", nil, panel)
		b:SetSize(PANEL_W - 12, CHAT_ROW_H)
		b:SetPoint("TOP", newBtn, "BOTTOM", 0, -6 - (i - 1) * (CHAT_ROW_H + 2))
		b.selected = b:CreateTexture(nil, "BACKGROUND")
		b.selected:SetAllPoints()
		Paint(function() Glow(b.selected, THEME.accent[1], THEME.accent[2], THEME.accent[3], 0.85) end)
		b.selected:Hide()
		local hl = b:CreateTexture(nil, "HIGHLIGHT")
		hl:SetAllPoints()
		Glow(hl, THEME.gold[1], THEME.gold[2], THEME.gold[3], 0.35)

		-- Status dot: grey idle, yellow working, blue queued, green new reply, red error.
		b.dot = b:CreateTexture(nil, "ARTWORK")
		b.dot:SetSize(8, 8)
		b.dot:SetPoint("TOPLEFT", b, "TOPLEFT", 6, -8)
		b.dot:SetColorTexture(0.45, 0.45, 0.45, 1)
		Round(b.dot)

		-- What it is doing, at the right of the first line: "working 2m10s", "2 new".
		b.state = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		b.state:SetPoint("TOPRIGHT", b, "TOPRIGHT", -6, -5)
		b.state:SetJustifyH("RIGHT")

		b.label = b:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
		b.label:SetPoint("TOPLEFT", b, "TOPLEFT", 19, -5)
		b.label:SetPoint("RIGHT", b.state, "LEFT", -6, 0)
		b.label:SetJustifyH("LEFT")
		b.label:SetWordWrap(false)

		-- Stop: ends this chat's agent run, whichever chat is open.
		b.stop = MakeButton(b, "Stop", 40, function() WoWAI.StopChat(b.chatId) end)
		b.stop:SetHeight(16)
		b.stop:SetPoint("BOTTOMRIGHT", b, "BOTTOMRIGHT", -4, 3)
		b.stop:Hide()

		-- Trash can: delete this chat (asks first). Blizzard's red delete button
		-- where the client has it, a plain X elsewhere.
		b.del = CreateFrame("Button", nil, b)
		b.del:SetSize(16, 16)
		b.del:SetPoint("BOTTOMRIGHT", b, "BOTTOMRIGHT", -4, 3)
		if C_Texture and C_Texture.GetAtlasExists and C_Texture.GetAtlasExists("128-RedButton-Delete") then
			b.del:SetNormalAtlas("128-RedButton-Delete")
			b.del:SetPushedAtlas("128-RedButton-Delete-Pressed")
			b.del:SetHighlightAtlas("128-RedButton-Delete-Highlight")
		else
			b.del:SetNormalTexture("Interface\\Buttons\\UI-GroupLoot-Pass-Up")
			b.del:SetHighlightTexture("Interface\\Buttons\\UI-GroupLoot-Pass-Highlight")
		end
		b.del:SetAlpha(0.6)
		b.del:SetScript("OnClick", function() WoWAI.ConfirmDelete(b.chatId) end)
		b.del:SetScript("OnEnter", function(self)
			self:SetAlpha(1)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
			GameTooltip:SetText("Delete this chat")
			GameTooltip:Show()
		end)
		b.del:SetScript("OnLeave", function(self)
			self:SetAlpha(0.6)
			GameTooltip:Hide()
		end)
		-- It leaves with the mouse. Checked each frame it is up, because the
		-- enter and leave events of a row and its child button do not pair up
		-- reliably (and MouseIsOver is not a function on every client).
		b.del:SetScript("OnUpdate", function(self)
			if not b:IsMouseOver() then self:Hide() end
		end)
		b.del:Hide() -- shown while the mouse is on an idle row (see OnEnter below)

		-- Second line: the agent's last action while it works, else what the chat runs on.
		b.sub = b:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
		b.sub:SetPoint("BOTTOMLEFT", b, "BOTTOMLEFT", 19, 6)
		b.sub:SetPoint("RIGHT", b, "RIGHT", -26, 0)
		b.sub:SetJustifyH("LEFT")
		b.sub:SetWordWrap(false)

		-- Left-click opens the chat; right-click opens its menu (Rename, Folder,
		-- Agent). A second right-click on the same row closes the menu again.
		b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
		b:SetScript("OnClick", function(self, button)
			if button == "RightButton" then
				GameTooltip:Hide()
				WoWAI.ShowChatMenu(self.chatId, self)
			else
				WoWAI.OpenChat(self.chatId)
			end
		end)
		-- Hovering a row says what that chat is doing.
		b:SetScript("OnEnter", function(self)
			if not self.stop:IsShown() then self.del:Show() end
			WoWAI.ChatTooltip(self, self.chatId)
		end)
		b:SetScript("OnLeave", function(self)
			GameTooltip:Hide()
		end)
		b:SetScript("OnDoubleClick", function(self)
			WoWAI.SwitchChat(self.chatId)
			WoWAI.RenamePrompt(self.chatId)
		end)
		b:Hide()
		ui.chatButtons[i] = b
	end

	-- How busy the bridge is, at the foot of the list.
	ui.panelFoot = panel:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	ui.panelFoot:SetPoint("BOTTOMLEFT", panel, "BOTTOMLEFT", 10, 8)
	ui.panelFoot:SetPoint("RIGHT", panel, "RIGHT", -8, 0)
	ui.panelFoot:SetJustifyH("LEFT")
	ui.panelFoot:SetWordWrap(false)
	ui.panel = panel
	panel:EnableMouseWheel(true)
	panel:SetScript("OnMouseWheel", function(self, delta)
		run.chatOffset = math.max(0, (run.chatOffset or 0) - delta)
		WoWAI.RenderChatList()
	end)

	-- Transcript: a scrolling stack of message bubbles
	local scroll = CreateFrame("ScrollFrame", "WoWAIScroll", f, "UIPanelScrollFrameTemplate")
	scroll:SetPoint("TOPLEFT", panel, "TOPRIGHT", 8, 0)
	scroll:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -40, 132)
	-- The crest again, large and faint, behind the conversation.
	local mark = f:CreateTexture(nil, "BORDER")
	mark:SetSize(230, 230)
	mark:SetPoint("CENTER", scroll, "CENTER", 0, 0)
	Paint(function() mark:SetTexture(THEME.crest) end)
	mark:SetTexCoord(0.02, 0.62, 0.02, 0.62)
	mark:SetAlpha(0.10)
	ui.scroll = scroll
	WoWAI.BuildStarters(scroll)

	local content = CreateFrame("Frame", "WoWAIContent", scroll)
	content:SetSize(500, 1)
	scroll:SetScrollChild(content)
	ui.content = content
	ui.bubbles = {}
	scroll:HookScript("OnSizeChanged", function(self, w, h)
		if ui.frame:IsShown() then WoWAI.Render() end
	end)
	-- Ctrl + mouse wheel over the transcript changes the text size.
	scroll:HookScript("OnMouseWheel", function(self, delta)
		if IsControlKeyDown and IsControlKeyDown() then
			WoWAI.SetFontSize((db.settings.fontSize or 14) + (delta > 0 and 1 or -1))
		end
	end)

	-- Input box, with Send docked at its right end like a messaging app.
	local SEND_W = 84
	local inputBg = CreateFrame("Frame", nil, f, "BackdropTemplate")
	inputBg:SetPoint("BOTTOMLEFT", panel, "BOTTOMRIGHT", 8, 0)
	inputBg:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -22 - SEND_W - 6, 48)
	inputBg:SetHeight(54)
	Skin(inputBg, "well", 0.55, "edge", 14)

	local inScroll = CreateFrame("ScrollFrame", "WoWAIInputScroll", inputBg, "UIPanelScrollFrameTemplate")
	inScroll:SetPoint("TOPLEFT", inputBg, "TOPLEFT", 8, -6)
	inScroll:SetPoint("BOTTOMRIGHT", inputBg, "BOTTOMRIGHT", -24, 6)

	local input = CreateFrame("EditBox", "WoWAIInput", inScroll)
	input:SetMultiLine(true)
	input:SetAutoFocus(false)
	input:SetFontObject(ChatFontNormal)
	input:SetMaxLetters(0)
	input:SetSize(500, 40)
	-- Enter sends; Shift+Enter starts a new line.
	input:SetScript("OnEnterPressed", function(self)
		if self and IsShiftKeyDown and IsShiftKeyDown() then
			self:Insert("\n")
			return
		end
		WoWAI.SendFromInput()
	end)
	input:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
	-- Up / Down in an empty box walk back through what was sent in this chat.
	input:SetScript("OnArrowPressed", function(self, key)
		if key ~= "UP" and key ~= "DOWN" then return end
		local c = ActiveChat()
		if not c or (not self.recall and Trim(self:GetText() or "") ~= "") then return end
		local sent = {}
		for _, m in ipairs(c.history) do
			if m.role == "user" and m.text then
				sent[#sent + 1] = (m.text:gsub("\n\n%-%-%- Linked from the game %-%-%-.*$", ""))
			end
		end
		if #sent == 0 then return end
		local i = (self.recall or (#sent + 1)) + (key == "UP" and -1 or 1)
		if i < 1 then i = 1 end
		if i > #sent then
			self.recall = nil
			self:SetText("")
			return
		end
		self.recall = i
		self:SetText(sent[i])
	end)
	input:SetScript("OnTextChanged", function(self, userInput)
		if userInput then self.recall = nil end
	end)
	inScroll:SetScrollChild(input)
	inScroll:HookScript("OnSizeChanged", function(self, w, h)
		input:SetWidth(w)
	end)
	inputBg:SetScript("OnMouseDown", function() input:SetFocus() end)
	ui.input = input

	-- Agent / Model / Effort / Folder chips, above the box.
	WoWAI.BuildChips(f, inputBg)

	-- Send sits to the right of the input box, vertically centred on it.
	local send = MakeButton(f, "Send", SEND_W, WoWAI.SendFromInput)
	send:SetHeight(30)
	send:SetPoint("LEFT", inputBg, "RIGHT", 6, 0)
	ui.send = send

	-- Connect stands in for Send until the bridge has been seen (see UpdateConnect).
	local connect = MakeButton(f, "Connect", SEND_W, WoWAI.Connect)
	connect:SetHeight(30)
	connect:SetPoint("LEFT", inputBg, "RIGHT", 6, 0)
	connect:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_TOP")
		GameTooltip:SetText("Connect to the bridge")
		GameTooltip:AddLine("The bridge must be running on this PC (npm start in wow-ai, or wow-ai in your project). The light turns green once it answers.", 0.8, 0.8, 0.8, true)
		GameTooltip:Show()
	end)
	connect:SetScript("OnLeave", function() GameTooltip:Hide() end)
	connect:Hide()
	ui.connect = connect

	-- Reload is the fallback transport's button; it sits apart on the right and
	-- only shows when a reload would do something (see UpdateStatus).
	local refresh = MakeButton(f, "Reload", 70, function() SafeReload() end)
	refresh:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -34, 20)
	refresh:Hide()
	ui.refresh = refresh

	-- Bottom row: Clear, plus Resend while a message is in flight. Rename, Folder
	-- and Delete live on each chat row in the left panel.
	local clear = MakeButton(f, "Clear", 60, function()
		local c = ActiveChat()
		if c then wipe(c.history) end
		WoWAI.Render()
	end)
	clear:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 20, 20)

	local resend = MakeButton(f, "Resend", 70, WoWAI.Resend)
	resend:SetPoint("LEFT", clear, "RIGHT", 6, 0)
	resend:Hide()
	ui.resend = resend

	-- Stop ends the agent run on the bridge (see StopChat); only while one is going.
	ui.stop = MakeButton(f, "Stop", 60, function() WoWAI.StopChat() end)
	ui.stop:SetPoint("LEFT", clear, "RIGHT", 82, 0)
	ui.stop:Hide()

	-- A named, always-present button so a keybinding can click it (see /wow-ai bind).
	local hotkey = CreateFrame("Button", "WoWAIRefreshButton", UIParent)
	hotkey:SetSize(1, 1)
	hotkey:SetPoint("TOPLEFT", UIParent, "TOPLEFT", -10, 10)
	hotkey:SetScript("OnClick", function()
		local c = ActiveChat()
		if c and c.pendingId then
			WoWAI.Send("")
		else
			WoWAI.Toggle()
		end
	end)

	local cwd = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	cwd:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 22, 17)
	cwd:SetPoint("RIGHT", f, "RIGHT", -34, 0)
	cwd:SetJustifyH("LEFT")
	cwd:SetWordWrap(false)
	ui.cwd = cwd
	cwd:Hide() -- the chips above the input box say this now; the full folder is in each chat row's tooltip

	-- Resize grip
	local grip = CreateFrame("Button", nil, f)
	grip:SetSize(16, 16)
	grip:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -10, 10)
	grip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
	grip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
	grip:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")
	grip:SetScript("OnMouseDown", function() f:StartSizing("BOTTOMRIGHT") end)
	grip:SetScript("OnMouseUp", function()
		f:StopMovingOrSizing()
		s.width, s.height = f:GetSize()
	end)

	-- Mini bar: what the window collapses into. Click it to expand, drag to move.
	local m = CreateFrame("Frame", "WoWAIMini", UIParent, "BackdropTemplate")
	ui.mini = m
	m:SetSize(250, 30)
	if s.miniPoint then
		m:SetPoint(s.miniPoint, UIParent, s.miniRelPoint or s.miniPoint, s.miniX or 0, s.miniY or 0)
	else
		m:SetPoint("TOP", UIParent, "TOP", 0, -40)
	end
	m:SetFrameStrata("MEDIUM")
	m:SetToplevel(true)
	m:SetMovable(true)
	m:SetClampedToScreen(true)
	m:EnableMouse(true)
	m:RegisterForDrag("LeftButton")
	m:SetScript("OnDragStart", function(self)
		self.dragging = true
		self:StartMoving()
	end)
	m:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		local point, _, relPoint, x, y = self:GetPoint()
		s.miniPoint, s.miniRelPoint, s.miniX, s.miniY = point, relPoint, x, y
		C_Timer.After(0, function() self.dragging = nil end)
	end)
	m:SetScript("OnMouseUp", function(self, button)
		if button == "LeftButton" and not self.dragging then
			WoWAI.Minimize(false)
		end
	end)
	Skin(m, "window", 0.86, "frame", 14)
	m:Hide()

	local miniDotHolder, miniDot = MakeDot(m)
	miniDotHolder:SetPoint("LEFT", m, "LEFT", 9, 0)
	ui.miniDot = miniDot

	local mlabel = m:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	mlabel:SetPoint("LEFT", miniDotHolder, "RIGHT", 6, 0)
	mlabel:SetText("WoW AI")

	local badge = m:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	badge:SetPoint("LEFT", mlabel, "RIGHT", 8, 0)
	badge:SetPoint("RIGHT", m, "RIGHT", -26, 0)
	badge:SetJustifyH("LEFT")
	badge:SetWordWrap(false)
	ui.miniBadge = badge

	local ok, pulse = pcall(function()
		local g = badge:CreateAnimationGroup()
		local a1 = g:CreateAnimation("Alpha")
		a1:SetFromAlpha(1)
		a1:SetToAlpha(0.25)
		a1:SetDuration(0.6)
		a1:SetOrder(1)
		local a2 = g:CreateAnimation("Alpha")
		a2:SetFromAlpha(0.25)
		a2:SetToAlpha(1)
		a2:SetDuration(0.6)
		a2:SetOrder(2)
		g:SetLooping("REPEAT")
		return g
	end)
	if ok then ui.miniPulse = pulse end

	local mclose = CreateFrame("Button", nil, m, "UIPanelCloseButton")
	mclose:SetSize(24, 24)
	mclose:SetPoint("RIGHT", m, "RIGHT", -2, 0)
	mclose:SetScript("OnClick", function() WoWAI.Toggle(false) end)
	mclose:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_LEFT")
		GameTooltip:SetText("Quit: hide completely (/wow-ai brings it back)")
		GameTooltip:Show()
	end)
	mclose:SetScript("OnLeave", function() GameTooltip:Hide() end)
end

function WoWAI.Toggle(show)
	if not ui.frame then return end
	if show == nil then show = not ui.frame:IsShown() end
	if show then
		db.settings.minimized = false
		local c = ActiveChat()
		if c then c.unread = 0 end
	end
	if ui.mini then ui.mini:Hide() end
	if not show then ui.quitting = true end
	ui.frame:SetShown(show)
	ui.quitting = nil
	db.settings.shown = show
	if show then
		run.stickBottom = true
		WoWAI.Render()
		-- No auto-focus: the game keeps the keyboard until you click the box.
		-- No automatic hello either: if the bridge hasn't been seen, the panel
		-- shows Connect in place of Send and waits for a click.
	end
	WoWAI.UpdateMini()
end

function WoWAI.Minimize(mini)
	if not ui.frame then return end
	if mini == nil then mini = not db.settings.minimized end
	if mini then
		db.settings.minimized = true
		db.settings.shown = true
		ui.frame:Hide() -- OnHide shows the mini bar
		if ui.mini and not ui.mini:IsShown() then ui.mini:Show() end
		WoWAI.UpdateMini()
	else
		WoWAI.Toggle(true)
	end
end

---------------------------------------------------------------------------
-- Look and manners: text size, scale, getting out of the way
---------------------------------------------------------------------------

function WoWAI.SetFontSize(size)
	size = tonumber(size)
	if size then size = math.max(9, math.min(24, math.floor(size))) end
	db.settings.fontSize = size
	run.stickBottom = true
	WoWAI.Render()
end

-- Wear a faction's colours: "Horde", "Alliance", or nil for the character's own.
function WoWAI.SetFaction(faction)
	local own = UnitFactionGroup and UnitFactionGroup("player")
	if faction ~= "Alliance" and faction ~= "Horde" then faction = nil end
	if faction == (own == "Alliance" and "Alliance" or "Horde") then faction = nil end -- back to following the character
	db.settings.faction = faction
	ApplyFaction()
	for _, paint in ipairs(ui.painters or {}) do paint() end
	if ui.frame then
		WoWAI.Render()
	end
end

function WoWAI.SetScale(scale)
	scale = tonumber(scale)
	if scale then scale = math.max(0.6, math.min(1.6, scale)) end
	db.settings.scale = scale
	if ui.frame then ui.frame:SetScale(scale or 1) end
end

function WoWAI.SetAlpha(alpha)
	alpha = tonumber(alpha)
	if alpha then alpha = math.max(0.2, math.min(1, alpha)) end
	db.settings.alpha = alpha
	if ui.frame then ui.frame:SetBackdropColor(1, 1, 1, alpha or 0.92) end
	if ui.solid then ui.solid:SetColorTexture(0.035, 0.025, 0.025, (alpha or 0.92) * 0.85) end
end

-- The window never competes with the game for attention: it collapses to the
-- mini bar when combat starts and when an NPC's panel opens underneath it, and
-- comes back when that is over. Both can be turned off (/wow-ai combat, yield).
local NPC_PANELS = {
	"GossipFrame", "QuestFrame", "MerchantFrame", "ClassTrainerFrame", "BankFrame", "TaxiFrame",
	"FlightMapFrame", "AuctionHouseFrame", "AuctionFrame", "MailFrame", "TradeFrame", "ItemTextFrame",
	"TabardFrame", "GuildRegistrarFrame", "PetStableFrame",
}

-- Screen rectangle of a frame, with its scale applied so two frames compare.
local function ScreenRect(frame)
	local l, r, t, b = frame:GetLeft(), frame:GetRight(), frame:GetTop(), frame:GetBottom()
	local sc = frame:GetEffectiveScale()
	if not (l and r and t and b and sc) then return nil end
	return l * sc, r * sc, t * sc, b * sc
end

local function OverlapsNpcPanel()
	if not ui.frame or not ui.frame:IsShown() then return false end
	local l, r, t, b = ScreenRect(ui.frame)
	if not l then return false end
	for _, name in ipairs(NPC_PANELS) do
		local p = _G[name]
		if type(p) == "table" and p.IsShown and p:IsShown() and p.GetLeft then
			local pl, pr, pt, pb = ScreenRect(p)
			if pl and pl < r and pr > l and pb < t and pt > b then return true end
		end
	end
	return false
end

local function AnyNpcPanelShown()
	for _, name in ipairs(NPC_PANELS) do
		local p = _G[name]
		if type(p) == "table" and p.IsShown and p:IsShown() then return true end
	end
	return false
end

-- why: "combat" or "npc". Remembers that it was us who collapsed the window.
local function StepAside(why)
	if not ui.frame or not ui.frame:IsShown() then return end
	run.aside = run.aside or {}
	run.aside[why] = true
	WoWAI.Minimize(true)
end

local function ComeBack(why)
	if not run.aside or not run.aside[why] then return end
	run.aside[why] = nil
	if next(run.aside) then return end -- still in combat, or a panel is still open
	run.aside = nil
	-- Only if nobody touched it meanwhile: still collapsed, not closed.
	if db.settings.shown and db.settings.minimized then WoWAI.Minimize(false) end
end

function WoWAI.OnNpcPanel(opened)
	-- An NPC is talking: the keyboard goes back to the game either way.
	if opened and ui.input and ui.input:HasFocus() then ui.input:ClearFocus() end
	if not db.settings.yield then return end
	-- The panel is positioned after its event; look a moment later.
	C_Timer.After(0.2, function()
		local ok, err = pcall(function()
			if opened then
				if OverlapsNpcPanel() then StepAside("npc") end
			elseif not AnyNpcPanelShown() then
				ComeBack("npc")
			end
		end)
		if not ok then run.yieldError = tostring(err) end
	end)
end

function WoWAI.OnCombat(entering)
	if entering then
		if ui.input and ui.input:HasFocus() then ui.input:ClearFocus() end
		if db.settings.combatHide then StepAside("combat") end
	else
		ComeBack("combat")
	end
end

-- Key Bindings > AddOns > WoW AI (Bindings.xml), and the addon compartment
-- button by the minimap (the .toc's AddonCompartmentFunc).
BINDING_HEADER_WOWAI = "WoW AI"
BINDING_NAME_WOWAI_TOGGLE = "Open / close the chat window"
BINDING_NAME_WOWAI_FOCUS = "Open the chat and start typing"

function WoWAI_ToggleBinding()
	if db and ui.frame then WoWAI.Toggle() end
end

function WoWAI_FocusBinding()
	if not (db and ui.frame) then return end
	WoWAI.Toggle(true)
	if ui.input then ui.input:SetFocus() end
end

function WoWAI_OnAddonCompartmentClick()
	if db and ui.frame then WoWAI.Toggle() end
end

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------

local HELP = table.concat({
	"/wow-ai                        toggle the window (/ai, /wowai and the old /wow-claude are the same command)",
	"/wow-ai mini                   collapse to the small bar (click the bar to expand)",
	"/wow-ai hide                   hide the window completely",
	"/ai <text>                         send <text> to the current chat straight from the game chat box (/wow-ai <text> too). A message that starts with a command word is still sent when the rest of the line doesn't fit that command",
	"/wow-ai rkey on|off            let /r in the game chat box reply to the agent when it was the last to message you. Off by default: it has to patch Blizzard's chat box, which can block /cast-style commands typed there",
	"/wow-ai font <9-24|default>    transcript text size (Ctrl + mouse wheel over the transcript does the same)",
	"/wow-ai scale <0.6-1.6>        size of the whole window",
	"/wow-ai alpha <0.2-1>          how solid the window background is",
	"/wow-ai combat on|off          collapse to the mini bar while in combat, and come back after (on by default)",
	"/wow-ai yield on|off           collapse when an NPC panel (gossip, vendor, quest...) opens underneath (on by default)",
	"/wow-ai markdown on|off        show replies with their markdown rendered (on by default) or raw",
	"/wow-ai echo summary|full|short|off|<chars>   how much of each reply to print in the game chat (summary = the agent's closing TL;DR lines)",
	"/wow-ai longchat on|off        let the game chat box take 4000 characters (for long /ai messages)",
	"/wow-ai new [name]             start a new chat (its own agent session, like a new terminal)",
	"/wow-ai chat <n|name>          switch chats (or click one in the left panel)",
	"/wow-ai rename [name]          rename the current chat (no name = dialog; right-clicking the chat in the left panel offers it too)",
	"/wow-ai delete                 delete the current chat",
	"/wow-ai cd <folder>            folder this chat's agent works in (relative to the bridge's folder; no folder = back to default). Right-clicking the chat in the left panel and picking Folder does the same",
	"/wow-ai agent [name]           which agent this chat talks to (no name = show; default = the bridge's). Right-clicking the chat and picking Agent does the same",
	"/wow-ai reset                  next message in this chat starts a fresh agent session",
	"/wow-ai context [on|off]       what the agent is told about your character and where you are (no argument = show it)",
	"/wow-ai map [...]              map layers the agent drew, the route navigator and herb/ore nodes (no argument = status and subcommands; /aimap is the same)",
	"/wow-ai mode pixel             no-reload transport (default)",
	"/wow-ai mode reload            fallback transport: a /reload per step",
	"/wow-ai resend                 show the strip again if the bridge missed it",
	"/wow-ai reload                 reload now (also frees the slot pool)",
	"/wow-ai stop                   stop this chat's agent run on the bridge (/wow-ai cancel is the same; the Stop button too)",
	"/wow-ai model [name]           the model this chat runs on (fable, opus, sonnet... or a full id; no name = show, default = the bridge's). The Model chip above the input box does the same",
	"/wow-ai effort [level]         how hard the agent thinks: low, medium, high, xhigh, max (no level = show, default = the bridge's). The Effort chip does the same",
	"/wow-ai copy                   open the last reply in a selectable box for Ctrl+C",
	"/wow-ai macro undo             undo the last macro the agent's button created or changed",
	"/wow-ai bind <key>             hotkey: checks for a reply while waiting, else toggles the window",
	"/wow-ai auto on|off            reload-mode only: auto-reload on your next keypress after the interval",
	"/wow-ai signal on|off          the cheap sound-file readiness check (off if it spams errors)",
	"/wow-ai slots                  how many reply slots are still free this session",
	"/wow-ai diag                   transport diagnostics (is the cheap sound-file channel working?)",
	"/wow-ai clear                  clear this chat's transcript",
}, "\n")

-- What each subcommand accepts, so that free text which happens to start with
-- one of these words ("delete the unused imports", "help me with this macro")
-- is sent as a message instead of run as a command. 0 = no arguments, 1 = at
-- most one word, a table = one of those words, a function decides, true = anything.
local function OnOffOrNumber(rest)
	return rest == "" or rest == "on" or rest == "off" or tonumber(rest) ~= nil
end

local function ChatArgument(rest)
	if rest == "" or tonumber(rest) or not rest:find("%s") then return true end
	for _, ch in ipairs(db.chats) do
		if ch.name:lower() == rest:lower() then return true end
	end
	return false
end

local COMMAND_ARGS = {
	mini = 0, min = 0, hide = 0, quit = 0, help = 0, clear = 0, delete = 0, reset = 0, copy = 0,
	cancel = 0, stop = 0, board = 0, agents = 0, resend = 0, reload = 0, refresh = 0, slots = 0, diag = 0,
	model = 1,
	effort = { [""] = true, low = true, medium = true, high = true, xhigh = true, max = true, default = true, ["-"] = true },
	context = { [""] = true, on = true, off = true }, ctx = { [""] = true, on = true, off = true },
	mode = { [""] = true, pixel = true, reload = true },
	signal = { [""] = true, on = true, off = true }, longchat = { [""] = true, on = true, off = true },
	rkey = { [""] = true, on = true, off = true }, combat = { [""] = true, on = true, off = true },
	yield = { [""] = true, on = true, off = true }, markdown = { [""] = true, on = true, off = true },
	font = function(rest) return rest == "" or rest == "default" or tonumber(rest) ~= nil end,
	scale = function(rest) return rest == "" or rest == "default" or tonumber(rest) ~= nil end,
	alpha = function(rest) return rest == "" or rest == "default" or tonumber(rest) ~= nil end,
	auto = OnOffOrNumber,
	echo = function(rest) return rest == "" or rest == "summary" or rest == "full" or rest == "short" or rest == "off" or tonumber(rest) ~= nil end,
	bind = 1, agent = 1,
	chat = ChatArgument, chats = ChatArgument,
	cd = true, new = true, rename = true,
	map = true, -- /wow-ai map ...: Map.lua (layers, navigator, herb/ore nodes)
	macro = { undo = true }, -- /wow-ai macro undo; "/ai macro for my warrior" still goes to the agent
}

local function IsCommand(cmd, rest)
	local spec = COMMAND_ARGS[cmd]
	if spec == nil then return false end
	if spec == true then return true end
	if spec == 0 then return rest == "" end
	if spec == 1 then return not rest:find("%s") end
	if type(spec) == "table" then return spec[rest:lower()] == true end
	return spec(rest) == true
end

local function ApplyLongChat()
	local box = ChatFrame1EditBox
	if not box or not box.SetMaxLetters then return end
	box:SetMaxLetters(db.settings.longchat and 4000 or 255)
end

---------------------------------------------------------------------------
-- Settings panel
---------------------------------------------------------------------------

-- The gear in the window's corner opens this: sliders for opacity, size and
-- text size, switches for how the window behaves, and what the game chat gets
-- of each reply. Every control has a slash command twin (/wow-ai help).
local ECHO_MODES = { "summary", "full", "short", "off" }
local ECHO_LABEL = { summary = "The summary (the agent's TL;DR)", full = "The full reply", short = "One preview line", off = "Nothing" }

function WoWAI.ToggleSettings(show)
	local p = ui.settings
	if not p then return end
	if show == nil then show = not p:IsShown() end
	if show then p.Refresh() end
	if show and ui.about then ui.about:Hide() end -- one corner panel at a time
	p:SetShown(show)
end

-- What an empty chat offers: a click writes the opening of a message into the
-- input box (never sends it), so the sentence can be finished or changed first.
WoWAI.STARTERS = {
	{ icon = "Interface\\Icons\\INV_Misc_Map_01", label = "What should I do next?",
	  text = "Look at my character, my zone and my quest log. What should I do next, and why?" },
	{ icon = "Interface\\Icons\\INV_Chest_Plate16", label = "Review my gear",
	  text = "Review what I have equipped. Which slots are weakest, and where do I get upgrades at my level?" },
	{ icon = "Interface\\Icons\\INV_Misc_Note_01", label = "Make me a macro",
	  text = "Make me a macro that " },
	{ icon = "Interface\\Icons\\INV_Misc_Coin_01", label = "How do I make gold here?",
	  text = "What are good ways to make gold at my level with my professions, starting from where I am?" },
	{ icon = "Interface\\Icons\\INV_Gizmo_01", label = "Build me an addon",
	  text = "Build me a small addon that " },
}

function WoWAI.BuildStarters(scroll)
	local box = CreateFrame("Frame", "WoWAIStarters", scroll)
	box:SetSize(290, 60 + #WoWAI.STARTERS * 34)
	box:SetPoint("CENTER", scroll, "CENTER", 0, 0)
	box:SetFrameLevel((scroll:GetFrameLevel() or 0) + 5)
	box:Hide()
	ui.starters = box
	local name = UnitName and UnitName("player")
	local head = box:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
	head:SetPoint("TOP", box, "TOP", 0, 0)
	head:SetText(name and ("What do you need, " .. name .. "?") or "What do you need?")
	local sub = box:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	sub:SetPoint("TOP", head, "BOTTOM", 0, -6)
	sub:SetText("Type below, or start from one of these.")
	box.buttons = {}
	for i, st in ipairs(WoWAI.STARTERS) do
		local b = CreateFrame("Button", nil, box, "BackdropTemplate")
		b:SetSize(290, 30)
		b:SetPoint("TOP", box, "TOP", 0, -46 - (i - 1) * 34)
		Skin(b, "raised", 0.8, "edge", 10)
		local icon = b:CreateTexture(nil, "ARTWORK")
		icon:SetSize(20, 20)
		icon:SetPoint("LEFT", b, "LEFT", 8, 0)
		icon:SetTexture(st.icon)
		icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
		local label = b:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
		label:SetPoint("LEFT", icon, "RIGHT", 8, 0)
		label:SetText(st.label)
		local hover = b:CreateTexture(nil, "HIGHLIGHT")
		hover:SetPoint("TOPLEFT", b, "TOPLEFT", 3, -3)
		hover:SetPoint("BOTTOMRIGHT", b, "BOTTOMRIGHT", -3, 3)
		ui.painters[#ui.painters + 1] = function() Glow(hover, THEME.accent[1], THEME.accent[2], THEME.accent[3], 0.7) end
		Glow(hover, THEME.accent[1], THEME.accent[2], THEME.accent[3], 0.7)
		b:SetScript("OnClick", function()
			pcall(PlaySound, 856) -- the click of a panel button
			if not ui.input then return end
			ui.input:SetText(st.text)
			ui.input:SetFocus()
			if ui.input.SetCursorPosition then ui.input:SetCursorPosition(#st.text) end
		end)
		b.starter = st
		box.buttons[i] = b
	end
end

-- Everything by the same author, shown on the About panel of each of them.
-- One line here adds an addon to the list.
WoWAI.ABOUT = {
	author = "Hadrian Maarlowe",
	line = "Horde warrior of <Blood n Honor>. I build addons for WoW: Forever. Ideas and bug reports are welcome: whisper or mail me in game.",
	addons = {
		{ name = "WoW AI", folder = "WoWAI", command = "/ai", url = "github.com/ledercap/wow-ai",
		  blurb = "Talk to Claude and other coding agents from inside the game: ask about your character, make macros, build addons." },
		{ name = "Warpath", folder = "Warpath", command = "/wp", url = "github.com/ledercap/wow-wp",
		  blurb = "PvP rank and gear guide: what to buy and in what order, caps, battleground maps, reputation plans." },
	},
}

function WoWAI.ToggleAbout(show)
	local p = ui.about
	if not p then return end
	if show == nil then show = not p:IsShown() end
	if show and ui.settings then ui.settings:Hide() end
	p:SetShown(show)
end

-- The "i" in the window's corner opens this: the author, and each of their
-- addons with whether it is installed and an address to copy (links cannot be
-- clicked in the game).
function WoWAI.BuildAbout(f, gear)
	local A = WoWAI.ABOUT
	local W = 280
	local p = CreateFrame("Frame", "WoWAIAbout", f, "BackdropTemplate")
	p:SetFrameStrata("DIALOG")
	p:SetPoint("TOPRIGHT", gear, "BOTTOMRIGHT", 30, -10)
	Skin(p, "window", 1, "frame", 16)
	p:SetToplevel(true)
	p:SetFrameLevel((f:GetFrameLevel() or 0) + 60)
	local solid = p:CreateTexture(nil, "BACKGROUND", nil, -8)
	solid:SetPoint("TOPLEFT", p, "TOPLEFT", 4, -4)
	solid:SetPoint("BOTTOMRIGHT", p, "BOTTOMRIGHT", -4, 4)
	solid:SetColorTexture(0.05, 0.035, 0.035, 1)
	p:EnableMouse(true)
	p:Hide()
	ui.about = p

	local head = p:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	head:SetPoint("TOPLEFT", p, "TOPLEFT", 16, -14)
	head:SetText("About")
	local close = CreateFrame("Button", nil, p, "UIPanelCloseButton")
	close:SetSize(24, 24)
	close:SetPoint("TOPRIGHT", p, "TOPRIGHT", -4, -4)
	close:SetScript("OnClick", function() p:Hide() end)
	local crest = p:CreateTexture(nil, "ARTWORK")
	crest:SetSize(34, 34)
	crest:SetPoint("TOPRIGHT", p, "TOPRIGHT", -18, -34)
	crest:SetTexCoord(0.02, 0.62, 0.02, 0.62)
	-- The author's own colours, whichever side the window is wearing.
	crest:SetTexture("Interface\\TargetingFrame\\UI-PVP-Horde")

	local y = 40
	local function Text(template, str, gap)
		local fs = p:CreateFontString(nil, "OVERLAY", template)
		fs:SetPoint("TOPLEFT", p, "TOPLEFT", 16, -y)
		fs:SetWidth(W - 32)
		fs:SetJustifyH("LEFT")
		fs:SetWordWrap(true)
		fs:SetText(str)
		y = y + math.max(fs:GetStringHeight() or 0, 12) + (gap or 6)
		return fs
	end
	local getMeta = (C_AddOns and C_AddOns.GetAddOnMetadata) or GetAddOnMetadata
	local isLoaded = (C_AddOns and C_AddOns.IsAddOnLoaded) or IsAddOnLoaded
	p.title = Text("GameFontNormalLarge", "WoW AI |cff999999" .. ((getMeta and getMeta("WoWAI", "Version")) or "") .. "|r", 2)
	p.by = Text("GameFontHighlightSmall", "by |cffffd100" .. A.author .. "|r, built on wow-ai by chelinho139", 8)
	p.line = Text("GameFontDisableSmall", A.line, 10)
	local rule = p:CreateTexture(nil, "ARTWORK")
	rule:SetPoint("TOPLEFT", p, "TOPLEFT", 16, -y)
	rule:SetSize(W - 32, 1)
	rule:SetColorTexture(THEME.gold[1], THEME.gold[2], THEME.gold[3], 0.3)
	y = y + 10
	Text("GameFontNormalSmall", "ADDONS BY " .. A.author:upper(), 8)

	p.entries = {}
	for _, a in ipairs(A.addons) do
		local here = isLoaded and isLoaded(a.folder)
		local name = Text("GameFontHighlight", a.name .. "  " .. (here and ("|cff40ff40installed|r  |cff999999" .. a.command .. "|r") or "|cff999999not installed|r"), 2)
		Text("GameFontDisableSmall", a.blurb, 4)
		local box = CreateFrame("EditBox", nil, p, "BackdropTemplate")
		box:SetPoint("TOPLEFT", p, "TOPLEFT", 16, -y)
		box:SetSize(W - 32, 20)
		Skin(box, "well", 0.6, "edge", 10)
		box:SetFontObject("GameFontHighlightSmall")
		box:SetTextInsets(8, 8, 0, 0)
		box:SetAutoFocus(false)
		box:SetText(a.url)
		box:SetCursorPosition(0)
		-- Read-only: whatever is typed, the address comes back.
		box:SetScript("OnTextChanged", function(self, user)
			if user then self:SetText(a.url); self:HighlightText() end
		end)
		box:SetScript("OnEditFocusGained", function(self) self:HighlightText() end)
		box:SetScript("OnEditFocusLost", function(self) self:HighlightText(0, 0) end)
		box:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
		box:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_LEFT")
			GameTooltip:SetText("Click, then Ctrl+C to copy the address")
			GameTooltip:Show()
		end)
		box:SetScript("OnLeave", function() GameTooltip:Hide() end)
		y = y + 30
		p.entries[#p.entries + 1] = { name = name, box = box, addon = a }
	end
	p:SetSize(W, y + 4)
end

function WoWAI.BuildSettings(f, gear)
	local s = db.settings
	local W = 270
	local p = CreateFrame("Frame", "WoWAISettings", f, "BackdropTemplate")
	p:SetFrameStrata("DIALOG")
	p:SetPoint("TOPRIGHT", gear, "BOTTOMRIGHT", 30, -10)
	Skin(p, "window", 1, "frame", 16)
	p:SetToplevel(true)
	p:SetFrameLevel((f:GetFrameLevel() or 0) + 60)
	-- Solid whatever the window's own opacity: nothing behind it reads through.
	local solid = p:CreateTexture(nil, "BACKGROUND", nil, -8)
	solid:SetPoint("TOPLEFT", p, "TOPLEFT", 4, -4)
	solid:SetPoint("BOTTOMRIGHT", p, "BOTTOMRIGHT", -4, 4)
	solid:SetColorTexture(0.05, 0.035, 0.035, 1)
	p:EnableMouse(true)
	p:Hide()
	ui.settings = p
	local refreshers = {}
	function p.Refresh()
		for _, fn in ipairs(refreshers) do fn() end
	end

	local head = p:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	head:SetPoint("TOPLEFT", p, "TOPLEFT", 16, -14)
	head:SetText("Settings")
	local close = CreateFrame("Button", nil, p, "UIPanelCloseButton")
	close:SetSize(24, 24)
	close:SetPoint("TOPRIGHT", p, "TOPRIGHT", -4, -4)
	close:SetScript("OnClick", function() p:Hide() end)
	local y = 40

	-- live = false applies when the mouse lets go (the window scale: resizing the
	-- window under the cursor mid-drag would move the slider away from it).
	local function AddSlider(label, min, max, step, get, set, fmt, live)
		local name = p:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		name:SetPoint("TOPLEFT", p, "TOPLEFT", 16, -y)
		name:SetText(label)
		local value = p:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
		value:SetPoint("TOPRIGHT", p, "TOPRIGHT", -16, -y)
		local sl = CreateFrame("Slider", nil, p, "BackdropTemplate")
		sl:SetOrientation("HORIZONTAL")
		sl:SetSize(W - 32, 16)
		sl:SetPoint("TOPLEFT", p, "TOPLEFT", 16, -y - 15)
		sl:SetBackdrop({
			bgFile = "Interface\\Buttons\\UI-SliderBar-Background",
			edgeFile = "Interface\\Buttons\\UI-SliderBar-Border",
			tile = true, tileSize = 8, edgeSize = 8,
			insets = { left = 3, right = 3, top = 6, bottom = 6 },
		})
		sl:SetThumbTexture("Interface\\Buttons\\UI-SliderBar-Button-Horizontal")
		sl:SetMinMaxValues(min, max)
		sl:SetValueStep(step)
		if sl.SetObeyStepOnDrag then sl:SetObeyStepOnDrag(true) end
		sl:EnableMouse(true)
		sl:SetScript("OnValueChanged", function(self, v)
			if not v then return end
			v = math.floor(v / step + 0.5) * step
			value:SetText(fmt(v))
			if self.loading then return end
			if live then set(v) else self.pending = v end
		end)
		sl:SetScript("OnMouseUp", function(self)
			if self.pending then
				set(self.pending)
				self.pending = nil
			end
		end)
		refreshers[#refreshers + 1] = function()
			sl.loading = true
			sl:SetValue(get())
			value:SetText(fmt(get()))
			sl.loading = nil
		end
		y = y + 42
		return sl
	end

	local function AddCheck(label, tip, get, set)
		local cb = CreateFrame("CheckButton", nil, p, "UICheckButtonTemplate")
		cb:SetSize(24, 24)
		cb:SetPoint("TOPLEFT", p, "TOPLEFT", 12, -y + 4)
		local text = p:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		text:SetPoint("LEFT", cb, "RIGHT", 2, 0)
		text:SetPoint("RIGHT", p, "RIGHT", -12, 0)
		text:SetJustifyH("LEFT")
		text:SetWordWrap(false)
		text:SetText(label)
		-- From the setting, not the button: the click then always means "the other one".
		cb:SetScript("OnClick", function(self)
			local v = not get()
			set(v)
			self:SetChecked(v)
		end)
		cb:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_LEFT")
			GameTooltip:SetText(label)
			GameTooltip:AddLine(tip, 0.8, 0.8, 0.8, true)
			GameTooltip:Show()
		end)
		cb:SetScript("OnLeave", function() GameTooltip:Hide() end)
		refreshers[#refreshers + 1] = function() cb:SetChecked(get() and true or false) end
		y = y + 24
		return cb
	end

	local function Percent(v) return math.floor(v * 100 + 0.5) .. "%" end
	p.opacity = AddSlider("Background opacity", 0.2, 1, 0.05,
		function() return s.alpha or 0.92 end, WoWAI.SetAlpha, Percent, true)
	p.scale = AddSlider("Window size", 0.6, 1.6, 0.05,
		function() return s.scale or 1 end, WoWAI.SetScale, Percent, false)
	p.font = AddSlider("Text size", 9, 24, 1,
		function() return s.fontSize or 14 end, WoWAI.SetFontSize, function(v) return tostring(v) end, true)
	y = y + 2

	p.checks = {
		markdown = AddCheck("Render markdown in replies", "Headings, bullets, bold and code shown as formatting instead of raw symbols.",
			function() return s.markdown end,
			function(v) s.markdown = v; run.stickBottom = true; WoWAI.Render() end),
		combat = AddCheck("Collapse in combat", "The window shrinks to the mini bar when a fight starts and comes back after.",
			function() return s.combatHide end, function(v) s.combatHide = v end),
		yield = AddCheck("Step aside for NPC panels", "Collapse when a vendor, quest or gossip panel opens underneath.",
			function() return s.yield end, function(v) s.yield = v end),
		context = AddCheck("Tell the agent about my character", "Send your character, zone and quest log with messages, so answers fit your situation.",
			function() return s.context end,
			function(v)
				s.context = v
				run.contextSent, run.lastHelloAt = nil, nil
				if WoWAI.IsConnected() then WoWAI.SayHello() end
			end),
		longchat = AddCheck("Long messages in the game chat box", "Let the chat box take 4000 characters, for long /ai messages.",
			function() return s.longchat end, function(v) s.longchat = v; ApplyLongChat() end),
	}
	y = y + 8

	-- What the game chat gets of each reply: every choice on show, one ticked.
	local echoName = p:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
	echoName:SetPoint("TOPLEFT", p, "TOPLEFT", 16, -y)
	echoName:SetText("Game chat shows, of each reply")
	y = y + 18
	p.echo = {}
	for _, mode in ipairs(ECHO_MODES) do
		local cb = CreateFrame("CheckButton", nil, p, "UIRadioButtonTemplate")
		cb:SetSize(16, 16)
		cb:SetPoint("TOPLEFT", p, "TOPLEFT", 18, -y)
		local text = p:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		text:SetPoint("LEFT", cb, "RIGHT", 6, 0)
		text:SetText(ECHO_LABEL[mode])
		cb:SetScript("OnClick", function()
			s.echo = mode
			p.Refresh()
		end)
		-- The label is part of the target, like any radio button.
		local hit = CreateFrame("Button", nil, p)
		hit:SetPoint("TOPLEFT", cb, "TOPRIGHT", 0, 2)
		hit:SetPoint("BOTTOMRIGHT", text, "BOTTOMRIGHT", 4, -2)
		hit:SetScript("OnClick", function() cb:GetScript("OnClick")(cb) end)
		p.echo[mode] = cb
		y = y + 20
	end
	refreshers[#refreshers + 1] = function()
		for mode, cb in pairs(p.echo) do cb:SetChecked(s.echo == mode) end
	end
	y = y + 10
	local credit = p:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	credit:SetPoint("TOPLEFT", p, "TOPLEFT", 16, -y)
	credit:SetPoint("RIGHT", p, "RIGHT", -16, 0)
	credit:SetJustifyH("LEFT")
	credit:SetWordWrap(true)
	credit:SetText("|cffffd100WoW AI|r by Hadrian Maarlowe\nbuilt on wow-ai by chelinho139")
	p.credit = credit
	y = y + 26 + 14
	p:SetSize(W, y)
end

SLASH_WOWAI1 = "/wow-ai"
SLASH_WOWAI2 = "/wowai"
SLASH_WOWAI3 = "/wow-claude" -- the project's old name, kept so old habits and macros still work
SLASH_WOWAI4 = "/ai" -- the short form: /ai <text> sends, /ai agent codex and the rest work too
SLASH_WOWAI5 = "/ask"
SlashCmdList["WOWAI"] = function(msg)
	msg = Trim(msg or "")
	local cmd, rest = msg:match("^(%S+)%s*(.-)$")
	cmd = cmd and cmd:lower() or ""
	local s = db.settings
	local c = ActiveChat()

	-- Anything that isn't a command, or a command word followed by something it
	-- doesn't take, is a message for the agent.
	if cmd ~= "" and not IsCommand(cmd, rest) then
		WoWAI.Send(msg)
		return
	end
	if cmd == "" then
		WoWAI.Toggle()
	elseif cmd == "mini" or cmd == "min" then
		WoWAI.Minimize(true)
	elseif cmd == "new" then
		WoWAI.NewChat(rest)
	elseif cmd == "chat" or cmd == "chats" then
		local n = tonumber(rest)
		local target = n and db.chats[n]
		if not target and rest ~= "" then
			for _, ch in ipairs(db.chats) do
				if ch.name:lower() == rest:lower() then target = ch end
			end
		end
		if target then
			WoWAI.SwitchChat(target.id)
		else
			local lines = {}
			for i, ch in ipairs(db.chats) do
				table.insert(lines, i .. ". " .. ch.name .. (ch.id == db.activeChat and "  (current)" or "") .. (ch.pendingId and "  working" or "") .. ((ch.unread or 0) > 0 and ("  " .. ch.unread .. " new") or ""))
			end
			AddHistory(c, "system", "Chats:\n" .. table.concat(lines, "\n"))
			WoWAI.Render()
		end
		WoWAI.Toggle(true)
	elseif cmd == "rename" then
		if rest ~= "" then
			c.name = Trim(Utf8Head(rest, 24))
			WoWAI.Render()
		else
			WoWAI.RenameActive()
		end
		WoWAI.Toggle(true)
	elseif cmd == "delete" then
		WoWAI.DeleteChat()
	elseif cmd == "cd" then
		WoWAI.SetFolder(rest, c)
		WoWAI.Toggle(true)
	elseif cmd == "map" then
		if WoWAIMap then WoWAIMap.Command(rest) else print("|cff66ccff[WoW AI]|r the map module did not load") end
	elseif cmd == "agent" then
		WoWAI.SetAgent(rest, c)
		WoWAI.Toggle(true)
	elseif cmd == "model" then
		WoWAI.SetModel(rest, c)
		WoWAI.Toggle(true)
	elseif cmd == "effort" then
		WoWAI.SetEffort(rest, c)
		WoWAI.Toggle(true)
	elseif cmd == "board" or cmd == "agents" then
		-- The agents board is the chat list now: every chat's row shows what its agent is doing.
		WoWAI.Toggle(true)
	elseif cmd == "reset" then
		c.resetNext = true
		local where = ChatFolder(c)
		AddHistory(c, "system", "Next message starts a fresh " .. ChatAgentName(c) .. " session" .. (where ~= "" and (" in " .. where) or ""))
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "context" or cmd == "ctx" then
		rest = rest:lower()
		if rest == "on" or rest == "off" then
			s.context = rest == "on"
			-- Make sure the next record carries the change, hello throttle or not.
			run.contextSent = nil
			run.lastHelloAt = nil
			if WoWAI.IsConnected() then WoWAI.SayHello() end
		end
		local ctx = WoWAI.GameContext()
		AddHistory(c, "system", (s.context
			and "Game context is ON: the agent is told this with each message (it goes into its system prompt, so unrelated projects are unaffected by anything but a few lines). /wow-ai context off to stop.\n\n"
			or "Game context is OFF: the agent is told nothing about the game. /wow-ai context on to send this:\n\n") .. ctx
			.. "\n\nTip: click the input box, then shift-click an item, spell or quest to link it into your message; the agent gets its tooltip.")
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "mode" then
		if rest == "pixel" or rest == "reload" then
			s.mode = rest
			AddHistory(c, "system", "mode set to " .. rest)
		else
			AddHistory(c, "system", "mode is " .. s.mode .. " (pixel or reload)")
		end
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "resend" then
		WoWAI.Resend()
	elseif cmd == "auto" then
		local n = tonumber(rest)
		if n then
			s.interval = math.max(5, math.floor(n))
			s.autoRefresh = true
		elseif rest == "on" then
			s.autoRefresh = true
		elseif rest == "off" then
			s.autoRefresh = false
		end
		WoWAI.UpdateStatus()
		WoWAI.ArmAutoRefresh()
	elseif cmd == "hide" or cmd == "quit" then
		WoWAI.Toggle(false)
	elseif cmd == "macro" and rest == "undo" then
		WoWAI.UndoMacro()
	elseif cmd == "copy" then
		for i = #c.history, 1, -1 do
			if c.history[i].role == "assistant" then
				WoWAI.ShowCopy(c.history[i].text)
				break
			end
		end
	elseif cmd == "echo" then
		if rest == "summary" or rest == "full" or rest == "short" or rest == "off" then
			s.echo = rest
		elseif tonumber(rest) then
			s.echo = tostring(math.max(200, math.floor(tonumber(rest))))
		end
		AddHistory(c, "system", "replies in game chat: " .. s.echo .. " (summary = the agent's TL;DR lines, full = " .. ECHO_DEFAULT .. " chars, short, off, or a number of characters)")
		WoWAI.Render()
	elseif cmd == "longchat" then
		if rest == "on" then s.longchat = true elseif rest == "off" then s.longchat = false end
		ApplyLongChat()
		AddHistory(c, "system", "game chat box limit: " .. (s.longchat and "4000 characters (fine for /ai; real chat over 255 may be rejected by the server)" or "255 (default)"))
		WoWAI.Render()
	elseif cmd == "rkey" then
		rest = rest:lower()
		if rest == "on" then
			s.replyHook = true
			WoWAI.HookReplyCommand()
		elseif rest == "off" then
			s.replyHook = false
		end
		local note
		if s.replyHook then
			note = "ON. Slash commands typed in the chat box that cast or target (/cast, /use, /target) may be blocked while it is on; macros and keybinds are not affected."
		elseif rest == "off" then
			note = "off (fully undone after the next /reload)."
		else
			note = "off. /ai <text> sends from the game chat box either way."
		end
		AddHistory(c, "system", "/r reply to the agent is " .. note)
		WoWAI.Render()
	elseif cmd == "combat" or cmd == "yield" or cmd == "markdown" then
		local key = cmd == "combat" and "combatHide" or cmd
		rest = rest:lower()
		if rest == "on" then s[key] = true elseif rest == "off" then s[key] = false end
		local what = cmd == "combat" and "collapse to the mini bar in combat"
			or cmd == "yield" and "collapse when an NPC panel opens underneath"
			or "render markdown in replies"
		AddHistory(c, "system", what .. ": " .. (s[key] and "on" or "off"))
		run.stickBottom = true
		WoWAI.Render()
	elseif cmd == "font" then
		if rest ~= "" then WoWAI.SetFontSize(tonumber(rest)) end
		AddHistory(c, "system", "text size: " .. tostring(s.fontSize or "default") .. (rest == "default" and " (back to the game's chat font after /reload)" or ""))
		WoWAI.Render()
	elseif cmd == "scale" then
		if rest ~= "" then WoWAI.SetScale(tonumber(rest)) end
		AddHistory(c, "system", "window scale: " .. tostring(s.scale or 1))
		WoWAI.Render()
	elseif cmd == "alpha" then
		if rest ~= "" then WoWAI.SetAlpha(tonumber(rest)) end
		AddHistory(c, "system", "background opacity: " .. tostring(s.alpha or 0.92))
		WoWAI.Render()
	elseif cmd == "signal" then
		if rest == "on" then s.signal = true elseif rest == "off" then s.signal = false end
		AddHistory(c, "system", "signal check is " .. (s.signal and "on" or "off"))
		WoWAI.Render()
	elseif cmd == "slots" then
		local free = 0
		for i = 1, SLOT_COUNT do
			if not C_AddOns.IsAddOnLoaded(SlotName(i)) then free = free + 1 end
		end
		AddHistory(c, "system", free .. " of " .. SLOT_COUNT .. " reply slots free this session (a reload frees all)")
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "refresh" or cmd == "reload" then
		SafeReload()
	elseif cmd == "bind" then
		local key = rest:upper()
		if key ~= "" and not InCombatLockdown() then
			SetBinding(key, "CLICK WoWAIRefreshButton:LeftButton")
			SaveBindings(GetCurrentBindingSet())
			AddHistory(c, "system", key .. " is now bound: checks for a reply while waiting, otherwise toggles this window")
		end
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "diag" then
		local free = 0
		for i = 1, SLOT_COUNT do
			if not C_AddOns.IsAddOnLoaded(SlotName(i)) then free = free + 1 end
		end
		local lines = {
			"sound channel: " .. (not signalAvailable and "UNUSABLE" or run.signalsArmed and "usable" or "not armed yet") .. " (self-test: " .. tostring(signalStats.selftest) .. ")" .. (signalStats.error and (" error: " .. signalStats.error) or ""),
			"armed by the bridge this session: " .. (run.signalsArmed and ("yes (" .. run.signalsArmed .. ")") or "no"),
			"signal setting: " .. tostring(s.signal) .. ", marked unreliable this session: " .. tostring(run.signalUnreliable or false),
			"sound checks: " .. signalStats.checks .. ", valid hits: " .. signalStats.hits .. (signalStats.lastHit and (", last hit " .. FmtDur(GetTime() - signalStats.lastHit) .. " ago") or ""),
			"slot polls this session: " .. (run.polls or 0) .. ", free slots: " .. free .. "/" .. SLOT_COUNT,
			"presence: head at " .. tostring(run.presence and run.presence.last or "?") .. ", beats seen: " .. tostring(run.presence and run.presence.beats or 0),
			select(5, WoWAI.BridgeState()),
			"mode: " .. s.mode .. ", session token: " .. tostring(db.session),
		}
		for _, ch in ipairs(db.chats) do
			local a = run.act and run.act[ch.id]
			if ch.pendingId then
				table.insert(lines, ch.name .. ": pending #" .. ch.pendingId .. (a and (", heartbeat " .. (a.unreliable and "unreliable" or (a.count .. " beats"))) or ", no heartbeat state"))
			end
		end
		AddHistory(c, "system", "Diagnostics:\n" .. table.concat(lines, "\n"))
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "cancel" or cmd == "stop" then
		if not WoWAI.StopChat(c.id) then WoWAI.Render() end
	elseif cmd == "clear" then
		wipe(c.history)
		WoWAI.Render()
	elseif cmd == "help" then
		AddHistory(c, "system", HELP)
		WoWAI.Render()
		WoWAI.Toggle(true)
	end
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("PLAYER_REGEN_ENABLED")
ev:RegisterEvent("PLAYER_REGEN_DISABLED")
-- NPC panels opening and closing. Not every client has every event, and
-- registering an unknown one is an error, so each is tried on its own.
local NPC_OPEN = {
	GOSSIP_SHOW = true, QUEST_GREETING = true, QUEST_DETAIL = true, QUEST_PROGRESS = true, QUEST_COMPLETE = true,
	MERCHANT_SHOW = true, TRAINER_SHOW = true, BANKFRAME_OPENED = true, TAXIMAP_OPENED = true,
	AUCTION_HOUSE_SHOW = true, MAIL_SHOW = true, TRADE_SHOW = true, PLAYER_INTERACTION_MANAGER_FRAME_SHOW = true,
}
local NPC_CLOSE = {
	GOSSIP_CLOSED = true, QUEST_FINISHED = true, MERCHANT_CLOSED = true, TRAINER_CLOSED = true,
	BANKFRAME_CLOSED = true, TAXIMAP_CLOSED = true, AUCTION_HOUSE_CLOSED = true, MAIL_CLOSED = true,
	TRADE_CLOSED = true, PLAYER_INTERACTION_MANAGER_FRAME_HIDE = true,
}
for _, set in ipairs({ NPC_OPEN, NPC_CLOSE }) do
	for name in pairs(set) do pcall(ev.RegisterEvent, ev, name) end
end
ev:RegisterEvent("UPDATE_MACROS")
ev:RegisterEvent("CHAT_MSG_WHISPER")
ev:RegisterEvent("CHAT_MSG_BN_WHISPER")
ev:SetScript("OnEvent", function(self, event, arg1)
	if event == "ADDON_LOADED" then
		if arg1 == ADDON_NAME then
			InitDB()
		end
	elseif NPC_OPEN[event] or NPC_CLOSE[event] then
		if db and ui.frame then WoWAI.OnNpcPanel(NPC_OPEN[event] == true) end
	elseif event == "PLAYER_REGEN_DISABLED" then
		if db and ui.frame then WoWAI.OnCombat(true) end
	elseif event == "CHAT_MSG_WHISPER" or event == "CHAT_MSG_BN_WHISPER" then
		-- A real person whispered: /r belongs to them again.
		run.lastMessenger = "player"
	elseif event == "PLAYER_LOGIN" then
		if not db then InitDB() end
		BuildUI()
		run = { outbound = {}, loginAt = time() }
		signalStats.selftest = "waiting for the bridge to arm the files"
		ProcessInbox()
		if AnyPending() then
			-- Still waiting after a reload: resume polling with a fresh slot pool.
			run.sentAt = GetTime()
			run.polls = 0
			run.act = {}
			for _, ch in ipairs(db.chats) do
				if ch.pendingId then
					-- Beats already written stay valid, so the counter catches up on its own.
					run.act[ch.id] = { next = 1, count = 0, startedAt = GetTime() }
				end
			end
			ScheduleNextPoll()
		end
		local c = ActiveChat()
		if c and c.draft and c.draft ~= "" then
			ui.input:SetText(c.draft)
			if not c.pendingId then c.draft = nil end
		end
		WoWAI.Render()
		if db.settings.shown then
			if db.settings.minimized then
				WoWAI.Minimize(true)
			else
				WoWAI.Toggle(true)
			end
		end
		WoWAI.ArmAutoRefresh()
		WoWAI.UpdateDot()
		if db.settings.longchat then ApplyLongChat() end
		WoWAI.HookReplyCommand()
		C_Timer.NewTicker(TICK_SECONDS, Tick)
		C_Timer.After(3, WoWAI.SayHello)
	elseif event == "UPDATE_MACROS" then
		-- "Create" / "Update" on the macro buttons follows what exists now.
		if ui.frame and ui.frame:IsShown() then WoWAI.Render() end
	elseif event == "PLAYER_REGEN_ENABLED" then
		if WoWAI.reloadAfterCombat then
			WoWAI.reloadAfterCombat = nil
			ReloadUI()
		elseif db then
			WoWAI.ArmAutoRefresh()
			if ui.frame then WoWAI.OnCombat(false) end
		end
	end
end)
