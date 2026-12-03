--!nocheck
--[[
	Scrdsx Dumper
	Client-side game dumper with a live HUD:
	  * waits until the game stops streaming/loading in (shows +inst/s and the asset queue)
	  * decompiles every client-visible script (executor decompile, falls back to the built-in Luau bytecode lifter)
	  * saves the place as .rbxlx (properties from the live API dump), plus tree.txt, info.txt
	  * after the scripts it pauses: drive around so the map streams in, press "Continue to map" (streamed-out parts are kept)
	  * "Dump vehicles": only the vehicles (players' cars, templates in ReplicatedStorage, ...) as .rbxlx + one .rbxmx each
	  * remote spy: logs outgoing FireServer/InvokeServer and incoming OnClientEvent, writes replay snippets

	Config before loading (all optional):
	  getgenv().ScrdsxDumper = { AutoStart = false, SaveRbxlx = true, Decompiler = "auto", ... }
	Output: <executor workspace>/ScrdsxDumps/<Game>_<PlaceId>_<time>/

	This file is BUILT from src/*.lua by build.py: edit the parts there, then run `python build.py`.
]]

local env = getgenv and getgenv() or _G
local USER_CFG = type(env.ScrdsxDumper) == "table" and env.ScrdsxDumper or {}
if env.__ScrdsxDumperRT then pcall(env.__ScrdsxDumperRT.Destroy) end

local CFG = {
	Folder = "ScrdsxDumps",
	AutoStart = false, -- start dumping as soon as the script runs
	WaitForLoad = true, -- wait for streaming / asset queue to settle first
	SettleSeconds = 3, -- how long it has to stay quiet
	SettleRate = 20, -- new instances per second still counted as "quiet"
	MaxWait = 90, -- give up waiting after this many seconds and dump anyway
	SaveRbxlx = true,
	DumpScripts = true,
	Decompiler = "auto", -- "auto" (executor, lifter on failure) | "executor" | "lifter"
	DecompileTimeout = 12,
	DecompileWorkers = 6, -- decompiles in flight at once (set 1 if your executor's decompile breaks when overlapped)
	WriteClones = false, -- also write a .lua file for every copy of a script (the index lists them either way)
	PauseBeforeMap = true, -- after the scripts, wait for "Continue to map" so you can drive around and stream the map in
	KeepStreamedOut = true, -- while paused, copy whatever StreamingEnabled unloads behind you so the .rbxlx still has it
	KeepMinLife = 1.5, -- parts that appear and vanish faster than this (seconds) are effects/bullets, not map: not kept
	KeepMax = 100000, -- most streamed-out pieces kept
	IncludeNil = true,
	IncludeLocalPlayer = true, -- PlayerGui / Backpack / PlayerScripts into _LocalPlayer
	CaptureRemotes = true, -- remote spy runs from load, not only during the dump
	SpyIgnore = {}, -- remote names to not log (e.g. { "MouseMoved" = true })
	FrameBudget = 1 / 120, -- seconds of work per frame before yielding
	ToggleKey = Enum.KeyCode.RightControl,
	Services = {
		"Workspace", "Lighting", "MaterialService", "ReplicatedFirst", "ReplicatedStorage", "StarterGui",
		"StarterPack", "StarterPlayer", "Teams", "SoundService", "Chat", "TextChatService", "LocalizationService",
	},
	SkipClasses = { Player = true },
	-- "Dump vehicles" button: saves only vehicles (every Model with a driver seat) to vehicles.rbxlx + one .rbxmx each
	VehiclesOnly = false, -- make Start / AutoStart do the vehicles dump instead of the full one
	VehicleSearch = { "Workspace", "ReplicatedStorage", "ReplicatedFirst", "Lighting" }, -- + nil instances when IncludeNil
	VehicleSeatNames = { DriveSeat = true, DriverSeat = true, Driver = true }, -- plain Seats with these names count too
	VehicleMaxSeats = 2, -- a Model holding more driver seats than this is a container of cars, not one car
	VehicleDedupe = false, -- true: keep one copy per (name, descendant count), e.g. 30 identical police cars -> 1
	VehicleScripts = true, -- decompile the scripts inside the vehicles
	VehicleLayout = true, -- move the cars onto a baseplate in a grid (upright, wheels on the plate); false = in-game spots
	VehicleGap = 10, -- studs between cars in that grid
	ApiDumpUrl = "https://raw.githubusercontent.com/MaximumADHD/Roblox-Client-Tracker/roblox/API-Dump.json",
}
for k, v in pairs(USER_CFG) do CFG[k] = v end

----------------------------------------------------------------------------------------------------
-- executor API (every one optional; features turn off when missing)
----------------------------------------------------------------------------------------------------
local function api(name)
	local ok, v = pcall(function() return getfenv(0)[name] end)
	if ok and v ~= nil then return v end
	return rawget(env, name)
end
local X = {
	writefile = api("writefile"), appendfile = api("appendfile"), makefolder = api("makefolder"),
	isfolder = api("isfolder"), setclipboard = api("setclipboard") or api("toclipboard"),
	decompile = api("decompile"), getscriptbytecode = api("getscriptbytecode") or api("dumpstring"),
	getscripthash = api("getscripthash"),
	hookmetamethod = api("hookmetamethod"), getnamecallmethod = api("getnamecallmethod"),
	checkcaller = api("checkcaller"), newcclosure = api("newcclosure"), getcallingscript = api("getcallingscript"),
	gethiddenproperty = api("gethiddenproperty"), getnilinstances = api("getnilinstances"),
	getloadedmodules = api("getloadedmodules"), getrunningscripts = api("getrunningscripts"),
	identifyexecutor = api("identifyexecutor"), gethui = api("gethui"), request = api("request") or api("http_request"),
	getconnections = api("getconnections"),
}

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UIS = game:GetService("UserInputService")
local HttpService = game:GetService("HttpService")
local ContentProvider = game:GetService("ContentProvider")
local LP = Players.LocalPlayer

local concat, insert, format = table.concat, table.insert, string.format
local band, rshift, lshift, bor = bit32.band, bit32.rshift, bit32.lshift, bit32.bor

local RT = { conns = {}, alive = true }
env.__ScrdsxDumperRT = RT
local function track(c) insert(RT.conns, c) return c end

----------------------------------------------------------------------------------------------------
-- small helpers
----------------------------------------------------------------------------------------------------
local function fmtBytes(n)
	if n >= 1048576 then return format("%.2f MB", n / 1048576) end
	if n >= 1024 then return format("%.1f KB", n / 1024) end
	return n .. " B"
end

local function kfmt(n)
	if n >= 1e6 then return format("%.1fM", n / 1e6) end
	if n >= 1e4 then return format("%.1fk", n / 1e3) end
	return tostring(n)
end

local function safeName(s)
	s = tostring(s):gsub("[%c<>:\"/\\|%?%*]", "_"):gsub("^%s+", ""):gsub("[%s%.]+$", "")
	if s == "" then s = "_" end
	return s:sub(1, 80)
end

local function isIdent(s)
	return type(s) == "string" and s:match("^[%a_][%w_]*$") ~= nil
end

-- Luau-pasteable path to an instance (GetService for services, bracket names when needed)
local function pathCode(inst)
	if inst == game then return "game" end
	local parts, cur = {}, inst
	while cur do
		local parent = cur.Parent
		if parent == game then
			insert(parts, 1, format("game:GetService(%q)", cur.ClassName))
			return concat(parts)
		elseif parent == nil then
			insert(parts, 1, format("--[[nil]] %s", isIdent(cur.Name) and cur.Name or format("[%q]", cur.Name)))
			return concat(parts)
		end
		insert(parts, 1, isIdent(cur.Name) and ("." .. cur.Name) or format("[%q]", cur.Name))
		cur = parent
	end
	return concat(parts)
end

local function fullName(inst)
	local ok, n = pcall(inst.GetFullName, inst)
	return ok and n or tostring(inst)
end

local function numLit(n)
	if n ~= n then return "0/0" end
	if n == math.huge then return "math.huge" end
	if n == -math.huge then return "-math.huge" end
	if n == math.floor(n) and math.abs(n) < 2 ^ 53 then return format("%d", n) end
	return format("%.17g", n)
end

-- value -> Luau literal (for remote logs / replay snippets)
local function ser(v, depth, seen)
	depth = depth or 0
	local t = typeof(v)
	if t == "string" then
		local q = format("%q", #v > 2000 and v:sub(1, 2000) or v):gsub("\\\n", "\\n") -- one log line per call
		return #v > 2000 and format("%s --[[+%d chars]]", q, #v - 2000) or q
	elseif t == "number" then return numLit(v)
	elseif t == "boolean" or t == "nil" then return tostring(v)
	elseif t == "Instance" then return pathCode(v)
	elseif t == "Vector3" then return format("Vector3.new(%s, %s, %s)", numLit(v.X), numLit(v.Y), numLit(v.Z))
	elseif t == "Vector2" then return format("Vector2.new(%s, %s)", numLit(v.X), numLit(v.Y))
	elseif t == "CFrame" then
		local c = { v:GetComponents() }
		for i = 1, #c do c[i] = numLit(c[i]) end
		return "CFrame.new(" .. concat(c, ", ") .. ")"
	elseif t == "Color3" then return format("Color3.new(%s, %s, %s)", numLit(v.R), numLit(v.G), numLit(v.B))
	elseif t == "UDim2" then
		return format("UDim2.new(%s, %s, %s, %s)", numLit(v.X.Scale), numLit(v.X.Offset), numLit(v.Y.Scale), numLit(v.Y.Offset))
	elseif t == "EnumItem" then return tostring(v)
	elseif t == "BrickColor" then return format("BrickColor.new(%q)", v.Name)
	elseif t == "buffer" then return format("buffer.fromstring(%q)", buffer.tostring(v))
	elseif t == "table" then
		seen = seen or {}
		if seen[v] then return "{--[[cycle]]}" end
		if depth >= 5 then return "{--[[depth]]}" end
		seen[v] = true
		local out, n, arr = {}, 0, #v
		for i = 1, arr do
			n += 1
			if n > 64 then insert(out, "--[[...]]") break end
			insert(out, ser(v[i], depth + 1, seen))
		end
		for k, val in pairs(v) do
			if not (type(k) == "number" and k >= 1 and k <= arr and k % 1 == 0) then
				n += 1
				if n > 64 then insert(out, "--[[...]]") break end
				local key = isIdent(k) and k or ("[" .. ser(k, depth + 1, seen) .. "]")
				insert(out, key .. " = " .. ser(val, depth + 1, seen))
			end
		end
		seen[v] = nil
		return "{" .. concat(out, ", ") .. "}"
	elseif t == "function" then return "function() end --[[" .. tostring(v) .. "]]"
	end
	return format("%s --[[%s]]", t, tostring(v))
end

----------------------------------------------------------------------------------------------------
-- filesystem
----------------------------------------------------------------------------------------------------
local FS = { written = 0 }
local madeFolders = {}
function FS.folder(path)
	if madeFolders[path] or not X.makefolder then return end
	local acc = ""
	for part in path:gmatch("[^/]+") do
		acc = acc == "" and part or (acc .. "/" .. part)
		if not madeFolders[acc] then
			local exists = X.isfolder and select(2, pcall(X.isfolder, acc))
			if not exists then pcall(X.makefolder, acc) end
			madeFolders[acc] = true
		end
	end
end
function FS.write(path, data)
	FS.folder(path:match("^(.*)/[^/]*$") or "")
	local ok, err = pcall(X.writefile, path, data)
	if ok then FS.written += #data end
	return ok, err
end
-- streaming writer: big files go out in chunks through appendfile (keeps memory flat)
function FS.stream(path)
	local s = { buf = {}, size = 0, path = path, total = 0, all = not X.appendfile and {} or nil }
	FS.write(path, "")
	function s.w(str)
		local b = s.buf
		b[#b + 1] = str
		s.size += #str
		if s.size > 524288 then s.flush() end
	end
	function s.flush()
		if s.size == 0 then return end
		local chunk = concat(s.buf)
		s.buf, s.size = {}, 0
		s.total += #chunk
		if s.all then insert(s.all, chunk) else
			pcall(X.appendfile, path, chunk)
			FS.written += #chunk
		end
	end
	function s.close()
		s.flush()
		if s.all then FS.write(path, concat(s.all)) end
	end
	return s
end

----------------------------------------------------------------------------------------------------
-- HUD
----------------------------------------------------------------------------------------------------
local C = {
	bg = Color3.fromRGB(18, 20, 25), panel = Color3.fromRGB(27, 30, 37), line = Color3.fromRGB(44, 48, 58),
	text = Color3.fromRGB(230, 232, 238), muted = Color3.fromRGB(138, 144, 160), accent = Color3.fromRGB(125, 211, 252),
	good = Color3.fromRGB(74, 222, 128), warn = Color3.fromRGB(251, 191, 36), bad = Color3.fromRGB(248, 113, 113),
}
local function make(class, props, kids)
	local o = Instance.new(class)
	for k, v in pairs(props) do o[k] = v end
	for _, k in ipairs(kids or {}) do k.Parent = o end
	return o
end
local function corner(r) return make("UICorner", { CornerRadius = UDim.new(0, r) }) end
local function label(props)
	props.BackgroundTransparency = 1
	props.Font = props.Font or Enum.Font.GothamMedium
	props.TextColor3 = props.TextColor3 or C.text
	props.TextSize = props.TextSize or 13
	props.TextXAlignment = props.TextXAlignment or Enum.TextXAlignment.Left
	return make("TextLabel", props)
end

local gui = make("ScreenGui", { Name = HttpService:GenerateGUID(false):sub(1, 8), ResetOnSpawn = false,
	ZIndexBehavior = Enum.ZIndexBehavior.Sibling, IgnoreGuiInset = true, DisplayOrder = 999999 })
do
	local ok = X.gethui and pcall(function() gui.Parent = X.gethui() end)
	if not ok or not gui.Parent then
		ok = pcall(function() gui.Parent = game:GetService("CoreGui") end)
		if not ok or not gui.Parent then gui.Parent = LP:WaitForChild("PlayerGui") end
	end
end

-- layout: every value has its own label with a fixed column, so long numbers truncate inside their own box instead
-- of running into the next one (executor fonts render wider than Studio's)
local W, H, HEAD = 500, 306, 46
local IW = W - 24 -- inner width
local main = make("Frame", { Parent = gui, Size = UDim2.fromOffset(W, H), Position = UDim2.new(0, 24, 0.5, -H / 2),
	BackgroundColor3 = C.bg, BorderSizePixel = 0 }, { corner(10), make("UIStroke", { Color = C.line, Thickness = 1 }) })
local header = make("Frame", { Parent = main, Size = UDim2.new(1, 0, 0, HEAD), BackgroundTransparency = 1 })
make("Frame", { Parent = header, Size = UDim2.fromOffset(3, 22), Position = UDim2.fromOffset(12, 12), BackgroundColor3 = C.accent,
	BorderSizePixel = 0 }, { corner(2) })
label({ Parent = header, Text = "SCRDSX DUMPER", Font = Enum.Font.GothamBold, TextSize = 13, Position = UDim2.fromOffset(22, 10),
	Size = UDim2.new(1, -90, 0, 14) })
local placeLbl = label({ Parent = header, Text = "", TextColor3 = C.muted, TextSize = 11, Position = UDim2.fromOffset(22, 25),
	Size = UDim2.new(1, -90, 0, 12), TextTruncate = Enum.TextTruncate.AtEnd })
local function headerBtn(txt, x)
	return make("TextButton", { Parent = header, Text = txt, Font = Enum.Font.GothamBold, TextSize = 15, TextColor3 = C.muted,
		BackgroundTransparency = 1, Size = UDim2.fromOffset(28, HEAD), Position = UDim2.new(1, x, 0, 0), AutoButtonColor = false })
end
local minBtn = headerBtn("–", -62)
local closeBtn = headerBtn("×", -34)
make("Frame", { Parent = main, Size = UDim2.new(1, 0, 0, 1), Position = UDim2.fromOffset(0, HEAD), BackgroundColor3 = C.line,
	BorderSizePixel = 0 })

local body = make("Frame", { Parent = main, Size = UDim2.new(1, -24, 1, -(HEAD + 12)), Position = UDim2.fromOffset(12, HEAD + 10),
	BackgroundTransparency = 1 })
local phaseLbl = label({ Parent = body, Text = "Idle", TextSize = 14, Size = UDim2.new(1, -96, 0, 18),
	TextTruncate = Enum.TextTruncate.AtEnd })
local subLbl = label({ Parent = body, Text = "press Start dump", TextColor3 = C.muted, TextSize = 11, Position = UDim2.fromOffset(0, 20),
	Size = UDim2.new(1, -96, 0, 14), TextTruncate = Enum.TextTruncate.AtEnd })
local pctLbl = label({ Parent = body, Text = "0%", Font = Enum.Font.GothamBold, TextSize = 28, Size = UDim2.fromOffset(92, 34),
	Position = UDim2.new(1, -92, 0, 0), TextXAlignment = Enum.TextXAlignment.Right, TextColor3 = C.accent })
local barBg = make("Frame", { Parent = body, Size = UDim2.new(1, 0, 0, 6), Position = UDim2.fromOffset(0, 42), BackgroundColor3 = C.panel,
	BorderSizePixel = 0 }, { corner(3) })
local barFill = make("Frame", { Parent = barBg, Size = UDim2.new(0, 0, 1, 0), BackgroundColor3 = C.accent, BorderSizePixel = 0 }, { corner(3) })
local phaseBar = make("Frame", { Parent = body, Size = UDim2.new(1, 0, 0, 2), Position = UDim2.fromOffset(0, 51), BackgroundColor3 = C.panel,
	BorderSizePixel = 0 })
local phaseFill = make("Frame", { Parent = phaseBar, Size = UDim2.new(0, 0, 1, 0), BackgroundColor3 = C.muted, BorderSizePixel = 0 })

-- step row: where the dump is in the whole flow (STEP_OF maps every phase key to a step)
local STEPS = { "Load", "Scan", "Scripts", "Explore", "Map", "Finish" }
local STEP_OF = { wait = 1, scan = 2, vscan = 2, vwrite = 5, scripts = 3, explore = 4, rescan = 5, newscripts = 5, rbxlx = 5, extra = 6, done = 7 }
local stepLbls = {}
for i, name in ipairs(STEPS) do
	stepLbls[i] = label({ Parent = body, Text = name, TextSize = 11, TextColor3 = C.muted, TextXAlignment = Enum.TextXAlignment.Center,
		Position = UDim2.new((i - 1) / #STEPS, 0, 0, 58), Size = UDim2.new(1 / #STEPS, 0, 0, 14) })
end
local function paintSteps(phase)
	local cur = STEP_OF[phase] or 0
	for i, l in ipairs(stepLbls) do
		l.Font = i == cur and Enum.Font.GothamBold or Enum.Font.GothamMedium
		l.TextColor3 = i == cur and C.accent or (i < cur and C.good or C.muted)
		l.TextTransparency = i > cur and 0.35 or 0
	end
end
paintSteps(nil)

local stats = make("Frame", { Parent = body, Size = UDim2.new(1, 0, 0, 90), Position = UDim2.fromOffset(0, 80), BackgroundColor3 = C.panel,
	BorderSizePixel = 0 }, { corner(6) })
local statLbls = {}
local COL = IW / 2
local function statRow(key, title, col, row)
	local x, y = (col - 1) * COL + 12, 8 + row * 19
	label({ Parent = stats, Text = title, TextSize = 11, TextColor3 = C.muted, Position = UDim2.fromOffset(x, y), Size = UDim2.fromOffset(62, 16) })
	local v = label({ Parent = stats, Text = "-", TextSize = 12, Position = UDim2.fromOffset(x + 66, y), Size = UDim2.fromOffset(COL - 66 - 18, 16),
		TextTruncate = Enum.TextTruncate.AtEnd })
	statLbls[key] = { set = function(value, color)
		v.Text = value
		v.TextColor3 = color or C.text
	end }
end
statRow("inst", "Instances", 1, 0) statRow("saved", "Saved", 2, 0)
statRow("scripts", "Scripts", 1, 1) statRow("remotes", "Remotes", 2, 1)
statRow("decomp", "Decomp", 1, 2) statRow("props", "Props", 2, 2)
statRow("load", "Loading", 1, 3) statRow("time", "Elapsed", 2, 3)

local function button(txt, x, w)
	local b = make("TextButton", { Parent = body, Text = txt, Font = Enum.Font.GothamMedium, TextSize = 12, TextColor3 = C.text,
		BackgroundColor3 = C.panel, Size = UDim2.fromOffset(w, 30), Position = UDim2.fromOffset(x, 180), AutoButtonColor = false,
		BorderSizePixel = 0, TextTruncate = Enum.TextTruncate.AtEnd }, { corner(6), make("UIStroke", { Color = C.line,
		ApplyStrokeMode = Enum.ApplyStrokeMode.Border }) })
	b:SetAttribute("hover", false)
	track(b.MouseEnter:Connect(function() b:SetAttribute("hover", true) end))
	track(b.MouseLeave:Connect(function() b:SetAttribute("hover", false) end))
	return b
end
local bw = math.floor((IW - 18) / 4)
local startBtn = button("Start dump", 0, bw)
local vehBtn = button("Dump vehicles", bw + 6, bw)
local spyBtn = button("Remote spy: off", (bw + 6) * 2, bw)
local copyBtn = button("Copy path", (bw + 6) * 3, IW - (bw + 6) * 3)
-- the start button is the main action: filled while it starts or continues, red text while it cancels
local function paintButtons()
	for _, b in ipairs({ startBtn, vehBtn, spyBtn, copyBtn }) do
		local hover = b:GetAttribute("hover")
		local primary = b == startBtn and b.Text ~= "Cancel"
		local cancel = b.Text == "Cancel"
		b.BackgroundColor3 = primary and (hover and C.text or C.accent) or (hover and C.line or C.panel)
		if primary then b.TextColor3 = C.bg elseif cancel then b.TextColor3 = C.bad
		elseif b ~= spyBtn then b.TextColor3 = C.text end
		b.Font = primary and Enum.Font.GothamBold or Enum.Font.GothamMedium
	end
end
local noteLbl = label({ Parent = body, Text = "", TextColor3 = C.muted, TextSize = 11, Position = UDim2.fromOffset(0, 216),
	Size = UDim2.new(1, 0, 0, 28), TextWrapped = true, TextYAlignment = Enum.TextYAlignment.Top, TextTruncate = Enum.TextTruncate.AtEnd })

-- drag + toggle
do
	local dragging, start, startPos
	track(header.InputBegan:Connect(function(i)
		if i.UserInputType == Enum.UserInputType.MouseButton1 or i.UserInputType == Enum.UserInputType.Touch then
			dragging, start, startPos = true, i.Position, main.Position
		end
	end))
	track(UIS.InputChanged:Connect(function(i)
		if dragging and (i.UserInputType == Enum.UserInputType.MouseMovement or i.UserInputType == Enum.UserInputType.Touch) then
			local d = i.Position - start
			main.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
		end
	end))
	track(UIS.InputEnded:Connect(function(i)
		if i.UserInputType == Enum.UserInputType.MouseButton1 or i.UserInputType == Enum.UserInputType.Touch then dragging = false end
	end))
	local collapsed = false
	track(minBtn.MouseButton1Click:Connect(function()
		collapsed = not collapsed
		body.Visible = not collapsed
		main.Size = UDim2.fromOffset(W, collapsed and HEAD or H)
	end))
	track(UIS.InputBegan:Connect(function(i, gp)
		if not gp and i.KeyCode == CFG.ToggleKey then main.Visible = not main.Visible end
	end))
end

local function note(s, color)
	noteLbl.Text = s
	noteLbl.TextColor3 = color or C.muted
end

----------------------------------------------------------------------------------------------------
-- load monitor (runs all the time: tells you if the game is still pulling stuff in)
----------------------------------------------------------------------------------------------------
-- counts NET growth (added - removed): games that spawn and delete effects all the time would otherwise never look settled
local Load = { net = 0, rate = 0, queue = 0, snapshotAt = nil, sinceSnapshot = nil }
do
	local samples = {}
	track(game.DescendantAdded:Connect(function() Load.net += 1 end))
	track(game.DescendantRemoving:Connect(function() Load.net -= 1 end))
	task.spawn(function()
		while RT.alive do
			insert(samples, { os.clock(), Load.net })
			while #samples > 1 and os.clock() - samples[1][1] > 2 do table.remove(samples, 1) end
			local a, b = samples[1], samples[#samples]
			Load.rate = (b[1] - a[1]) > 0.2 and math.max(0, (b[2] - a[2]) / (b[1] - a[1])) or 0
			Load.sinceSnapshot = Load.snapshotAt and (Load.net - Load.snapshotAt) or nil
			Load.queue = ContentProvider.RequestQueueSize
			task.wait(0.25)
		end
	end)
end
function Load.busy()
	return not game:IsLoaded() or Load.rate > CFG.SettleRate or Load.queue > 0
end

----------------------------------------------------------------------------------------------------
-- remote spy
----------------------------------------------------------------------------------------------------
local Spy = { on = false, remotes = {}, count = 0, outN = 0, inN = 0, lines = {}, log = nil, hooked = false }
local REMOTE_CLASS = { RemoteEvent = true, UnreliableRemoteEvent = true, RemoteFunction = true }
local OUT_METHOD = { FireServer = true, InvokeServer = true, fireServer = true, invokeServer = true }

function Spy.info(r)
	local s = Spy.remotes[r]
	if not s then
		s = { inst = r, class = r.ClassName, out = 0, inc = 0, lastOut = nil, lastIn = nil, callers = {} }
		Spy.remotes[r] = s
		Spy.count += 1
	end
	return s
end

function Spy.push(dir, r, method, args, caller)
	if CFG.SpyIgnore[r.Name] then return end
	local s = Spy.info(r)
	local argStr = {}
	for i = 1, args.n do argStr[i] = ser(args[i]) end
	local a = concat(argStr, ", ")
	if dir == "OUT" then
		s.out += 1; Spy.outN += 1
		s.lastOut = format("%s:%s(%s)", pathCode(r), method, a)
		if caller then s.callers[fullName(caller)] = true end
	else
		s.inc += 1; Spy.inN += 1
		s.lastIn = a
	end
	insert(Spy.lines, format("[%s] %-3s %s:%s(%s)%s\n", os.date("%H:%M:%S"), dir, pathCode(r), method, a,
		caller and ("  -- from " .. fullName(caller)) or ""))
end

function Spy.watch(r)
	if Spy.remotes[r] and Spy.remotes[r].watching then return end
	local s = Spy.info(r)
	if s.class == "RemoteFunction" then return end -- OnClientInvoke is a callback; reading it needs getcallbackvalue
	s.watching = true
	track(r.OnClientEvent:Connect(function(...)
		if Spy.on then Spy.push("IN", r, "OnClientEvent", table.pack(...)) end
	end))
end

function Spy.hook()
	if Spy.hooked then return true end
	if not (X.hookmetamethod and X.getnamecallmethod) then return false end
	local wrap = X.newcclosure or function(f) return f end
	local old
	old = X.hookmetamethod(game, "__namecall", wrap(function(self, ...)
		if Spy.on and RT.alive then
			local m = X.getnamecallmethod()
			if OUT_METHOD[m] and typeof(self) == "Instance" and REMOTE_CLASS[self.ClassName]
				and not (X.checkcaller and X.checkcaller()) then
				local caller = X.getcallingscript and X.getcallingscript() or nil
				local args = table.pack(...)
				task.spawn(Spy.push, "OUT", self, m, args, caller)
			end
		end
		return old(self, ...)
	end))
	Spy.hooked = true
	return true
end

function Spy.scan(root)
	for _, d in ipairs(root:GetDescendants()) do
		if REMOTE_CLASS[d.ClassName] then Spy.watch(d) end
	end
end

function Spy.setOn(on)
	if on and not Spy.hook() then note("no hookmetamethod: outgoing calls won't log, incoming still will", C.warn) end
	Spy.on = on
	spyBtn.Text = on and "Remote spy: on" or "Remote spy: off"
	spyBtn.TextColor3 = on and C.good or C.text
end

-- remotes anywhere in the game, found once and as they appear
task.spawn(function()
	pcall(Spy.scan, game)
	track(game.DescendantAdded:Connect(function(d)
		if REMOTE_CLASS[d.ClassName] then Spy.watch(d) end
	end))
end)

----------------------------------------------------------------------------------------------------
-- Luau bytecode lifter (fallback "decompiler": register-level pseudo source with names, constants, calls)
----------------------------------------------------------------------------------------------------
local Lifter = {}
do
	local OPS = { [0] = "NOP", "BREAK", "LOADNIL", "LOADB", "LOADN", "LOADK", "MOVE", "GETGLOBAL", "SETGLOBAL", "GETUPVAL",
		"SETUPVAL", "CLOSEUPVALS", "GETIMPORT", "GETTABLE", "SETTABLE", "GETTABLEKS", "SETTABLEKS", "GETTABLEN", "SETTABLEN",
		"NEWCLOSURE", "NAMECALL", "CALL", "RETURN", "JUMP", "JUMPBACK", "JUMPIF", "JUMPIFNOT", "JUMPIFEQ", "JUMPIFLE",
		"JUMPIFLT", "JUMPIFNOTEQ", "JUMPIFNOTLE", "JUMPIFNOTLT", "ADD", "SUB", "MUL", "DIV", "MOD", "POW", "ADDK", "SUBK",
		"MULK", "DIVK", "MODK", "POWK", "AND", "OR", "ANDK", "ORK", "CONCAT", "NOT", "MINUS", "LENGTH", "NEWTABLE",
		"DUPTABLE", "SETLIST", "FORNPREP", "FORNLOOP", "FORGLOOP", "FORGPREP_INEXT", "FASTCALL3", "FORGPREP_NEXT",
		"NATIVECALL", "GETVARARGS", "DUPCLOSURE", "PREPVARARGS", "LOADKX", "JUMPX", "FASTCALL", "COVERAGE", "CAPTURE",
		"SUBRK", "DIVRK", "FASTCALL1", "FASTCALL2", "FASTCALL2K", "FORGPREP", "JUMPXEQKNIL", "JUMPXEQKB", "JUMPXEQKN",
		"JUMPXEQKS", "IDIV", "IDIVK",
		-- v9+ userdata atoms, v10 classes, v11 CALLFB/CMPPROTO, v14 FASTPCALL, v100 (WIP) classes
		"GETUDATAKS", "SETUDATAKS", "NAMECALLUDATA", "NEWCLASSMEMBER", "CALLFB", "CMPPROTO", "FASTPCALL", "NEWCLASS",
		"CONSTRUCT", "FINCONSTRUCT", "GETPRIVATEFIELD", "SETPRIVATEFIELD" }
	local MAXOP = 94
	local MAX_VERSION = 14 -- luau-lang/luau Common/include/Luau/Bytecode.h LBC_VERSION_MAX (100 = WIP classes, also read)
	local HAS_AUX = {}
	for _, n in ipairs({ "GETGLOBAL", "SETGLOBAL", "GETIMPORT", "GETTABLEKS", "SETTABLEKS", "NAMECALL", "JUMPIFEQ", "JUMPIFLE",
		"JUMPIFLT", "JUMPIFNOTEQ", "JUMPIFNOTLE", "JUMPIFNOTLT", "NEWTABLE", "SETLIST", "FORGLOOP", "LOADKX", "FASTCALL2",
		"FASTCALL2K", "FASTCALL3", "JUMPXEQKNIL", "JUMPXEQKB", "JUMPXEQKN", "JUMPXEQKS", "GETUDATAKS", "SETUDATAKS",
		"NAMECALLUDATA", "NEWCLASSMEMBER", "CALLFB", "CMPPROTO", "NEWCLASS", "CONSTRUCT", "GETPRIVATEFIELD",
		"SETPRIVATEFIELD" }) do HAS_AUX[n] = true end
	local ARITH = { ADD = "+", SUB = "-", MUL = "*", DIV = "/", MOD = "%", POW = "^", IDIV = "//" }
	local ARITHK = { ADDK = "+", SUBK = "-", MULK = "*", DIVK = "/", MODK = "%", POWK = "^", IDIVK = "//" }
	local CMP = { JUMPIFEQ = "==", JUMPIFLE = "<=", JUMPIFLT = "<", JUMPIFNOTEQ = "~=", JUMPIFNOTLE = ">", JUMPIFNOTLT = ">=" }
	-- NOTLE/NOTLT are rendered as their negation: not (a <= b) -> a > b (true for numbers; noted in the header)

	local function reader(s)
		local pos = 1
		local r = {}
		function r.u8()
			local b = string.byte(s, pos)
			if not b then error("unexpected end of bytecode", 0) end
			pos += 1
			return b
		end
		function r.varint()
			local result, shift = 0, 0
			repeat
				local b = r.u8()
				result = bor(result, lshift(band(b, 0x7f), shift))
				shift += 7
			until b < 128
			return result
		end
		local function un(f) local v; v, pos = string.unpack(f, s, pos) return v end
		function r.u32() return un("<I4") end
		function r.i32() return un("<i4") end
		function r.f64() return un("<d") end
		function r.f32() return un("<f") end
		function r.skip(n) pos += n end
		function r.tell() return pos end
		function r.seek(p) pos = p end
		function r.bytes(n)
			if pos + n - 1 > #s then error("unexpected end of bytecode", 0) end
			local v = string.sub(s, pos, pos + n - 1)
			pos += n
			return v
		end
		return r
	end

	function Lifter.parse(s)
		local r = reader(s)
		local version = r.u8()
		if version == 0 then error("bytecode holds a compile error: " .. s:sub(2, 200), 0) end
		if (version < 3 or version > MAX_VERSION) and version ~= 100 then error("unsupported Luau bytecode version " .. version, 0) end
		local typesVersion = version >= 4 and r.u8() or 0
		local strings = {}
		for i = 1, r.varint() do strings[i] = r.bytes(r.varint()) end
		local function str(idx) return idx > 0 and strings[idx] or nil end
		if typesVersion == 3 then
			local idx = r.u8()
			while idx ~= 0 do r.varint(); idx = r.u8() end
		end
		local protos = {}
		for id = 0, r.varint() - 1 do
			local p = { id = id }
			-- v12+: every proto starts with its byte size, so trailing data newer than this reader is skipped exactly
			local protoEnd
			if version >= 12 then
				local size = r.varint()
				protoEnd = r.tell() + size
			end
			p.maxstack, p.numparams, p.nups, p.vararg = r.u8(), r.u8(), r.u8(), r.u8() ~= 0
			if version >= 4 then
				p.flags = r.u8()
				r.skip(r.varint())
			end
			local sizecode = r.varint()
			p.code = table.create(sizecode)
			for j = 1, sizecode do p.code[j] = r.u32() end
			p.k = {}
			for j = 1, r.varint() do
				local t = r.u8()
				local c
				if t == 0 then c = { t = "nil" }
				elseif t == 1 then c = { t = "bool", v = r.u8() ~= 0 }
				elseif t == 2 then c = { t = "num", v = r.f64() }
				elseif t == 3 then c = { t = "str", v = str(r.varint()) }
				elseif t == 4 then c = { t = "import", v = r.u32() }
				elseif t == 5 then
					local keys = {}
					for q = 1, r.varint() do keys[q] = r.varint() end
					c = { t = "table", keys = keys }
				elseif t == 6 then c = { t = "closure", v = r.varint() }
				elseif t == 7 then c = { t = "vector", v = { r.f32(), r.f32(), r.f32(), r.f32() } }
				elseif t == 8 then -- v7: table template with constant values (-1 = no value)
					local keys, vals = {}, {}
					for q = 1, r.varint() do keys[q] = r.varint(); vals[q] = r.i32() end
					c = { t = "table", keys = keys, vals = vals }
				elseif t == 9 then error("integer constants (bytecode v8) aren't supported", 0)
				elseif t == 10 then -- v10 class shape: name, private counts, property + method name constants
					local nameK = r.varint()
					local privFields, privMethods = r.u8(), r.u8()
					local nProps, nMethods = r.varint(), r.varint()
					local members = {}
					for q = 1, nProps + nMethods - privMethods - privFields do members[q] = r.varint() end
					c = { t = "class", name = nameK, members = members }
				elseif t == 11 then c = { t = "vector", v = { r.f64(), r.f64(), r.f64(), r.f64() } } -- v13 double vector
				else error("unknown constant type " .. t .. " in proto " .. id, 0) end
				p.k[j] = c
			end
			p.children = {}
			for j = 1, r.varint() do p.children[j] = r.varint() end
			p.linedefined = r.varint()
			p.name = str(r.varint())
			if r.u8() ~= 0 then
				local gap = r.u8()
				local off, li = 0, table.create(sizecode)
				for j = 1, sizecode do off = (off + r.u8()) % 256; li[j] = off end
				local intervals = sizecode > 0 and rshift(sizecode - 1, gap) + 1 or 0
				local abs, ab = 0, table.create(intervals)
				for j = 1, intervals do abs += r.i32(); ab[j] = abs end
				p.lines = {}
				for j = 0, sizecode - 1 do p.lines[j] = (ab[rshift(j, gap) + 1] or 0) + li[j + 1] end
			end
			if r.u8() ~= 0 then
				p.locvars = {}
				for j = 1, r.varint() do
					p.locvars[j] = { name = str(r.varint()), startpc = r.varint(), endpc = r.varint(), reg = r.u8() }
				end
				p.upnames = {}
				for j = 1, r.varint() do p.upnames[j] = str(r.varint()) end
			end
			if protoEnd then
				r.seek(protoEnd) -- feedback vector (v11) + inline cost (v12) and anything newer
			elseif version >= 11 then
				for _ = 1, r.varint() do r.u8(); r.varint() end -- feedback slots: kind + pc/shape
			end
			protos[id] = p
		end
		return { version = version, typesVersion = typesVersion, protos = protos, main = r.varint(), nprotos = #protos + 1 }
	end

	-- Roblox ships opcodes multiplied by 227 (mod 256); decode with the inverse 203. Pick whichever decoding is valid.
	local DECODERS = {
		{ name = "plain", f = function(op) return op end },
		{ name = "x227", f = function(op) return (op * 203) % 256 end },
	}
	local function badOps(chunk, dec)
		local bad = 0
		for _, p in pairs(chunk.protos) do
			local pc, n = 1, #p.code
			while pc <= n do
				local op = dec(band(p.code[pc], 0xff))
				if op > MAXOP then bad += 1; pc += 1 else pc += HAS_AUX[OPS[op]] and 2 or 1 end
			end
		end
		return bad
	end
	local function pickDecoder(chunk)
		local best, bestBad
		for _, d in ipairs(DECODERS) do
			local b = badOps(chunk, d.f)
			local mainP = chunk.protos[chunk.main]
			if b == 0 and mainP and #mainP.code > 0 and d.f(band(mainP.code[1], 0xff)) == 65 then return d end
			if not best or b < bestBad then best, bestBad = d, b end
		end
		return best
	end

	local function kLit(p, idx)
		local c = p.k[idx + 1]
		if not c then return "K" .. idx end
		local t = c.t
		if t == "nil" then return "nil"
		elseif t == "bool" then return tostring(c.v)
		elseif t == "num" then return numLit(c.v)
		elseif t == "str" then return format("%q", c.v or "")
		elseif t == "import" then
			local id = c.v
			local n = rshift(id, 30)
			local ids = { band(rshift(id, 20), 1023), band(rshift(id, 10), 1023), band(id, 1023) }
			local names = {}
			for i = 1, n do
				local kc = p.k[ids[i] + 1]
				names[i] = kc and kc.v or "?"
			end
			return concat(names, ".")
		elseif t == "table" then
			local keys, filled = {}, false
			for i, kk in ipairs(c.keys) do
				local kc = p.k[kk + 1]
				local key = kc and kc.t == "str" and (isIdent(kc.v) and kc.v or format("[%q]", kc.v)) or "?"
				local vi = c.vals and c.vals[i]
				if vi and vi >= 0 and p.k[vi + 1] and p.k[vi + 1].t ~= "table" then
					keys[i] = key .. " = " .. kLit(p, vi); filled = true
				else keys[i] = key end
			end
			if filled then
				for i, s in ipairs(keys) do if not s:find(" = ", 1, true) then keys[i] = s .. " = nil --[[set below]]" end end
				return "{ " .. concat(keys, ", ") .. " }"
			end
			return "{ --[[" .. concat(keys, ", ") .. "]] }"
		elseif t == "class" then
			local nc = p.k[c.name + 1]
			return "class_shape(" .. format("%q", nc and nc.v or "?") .. ")"
		elseif t == "closure" then return "proto_" .. c.v
		elseif t == "vector" then return format("Vector3.new(%s, %s, %s)", numLit(c.v[1]), numLit(c.v[2]), numLit(c.v[3]))
		end
		return "K" .. idx
	end
	local function kStr(p, idx) local c = p.k[idx + 1]; return c and c.t == "str" and c.v or nil end
	local function field(p, idx)
		local s = kStr(p, idx)
		if s and isIdent(s) then return "." .. s end
		return "[" .. kLit(p, idx) .. "]"
	end

	local function liftProto(chunk, p, dec, out)
		local code = p.code
		local n = #code
		-- register names: debug locals when present, otherwise a1.. for params / r<N>
		local function R(reg, pc)
			if p.locvars then
				for _, lv in ipairs(p.locvars) do
					if lv.reg == reg and pc >= lv.startpc and pc < lv.endpc and lv.name then return lv.name end
				end
			end
			if reg < p.numparams then return "a" .. (reg + 1) end
			return "r" .. reg
		end
		local function U(i) return p.upnames and p.upnames[i + 1] or ("upv" .. i) end
		local function regList(a, count, pc)
			if count < 0 then return R(a, pc) .. ", ..." end
			local t = {}
			for i = 0, count - 1 do t[i + 1] = R(a + i, pc) end
			return concat(t, ", ")
		end

		-- decode once + find jump targets
		local ins, targets = {}, {}
		local pc = 0
		while pc < n do
			local w = code[pc + 1]
			local op = dec(band(w, 0xff))
			local name = OPS[op] or ("OP" .. op)
			local d = rshift(w, 16); if d >= 0x8000 then d -= 0x10000 end
			local e = rshift(w, 8); if e >= 0x800000 then e -= 0x1000000 end
			local it = { pc = pc, op = name, A = band(rshift(w, 8), 0xff), B = band(rshift(w, 16), 0xff), C = rshift(w, 24), D = d, E = e }
			if HAS_AUX[name] then it.aux = code[pc + 2] end
			ins[#ins + 1] = it
			if name == "JUMP" or name == "JUMPBACK" or name == "JUMPIF" or name == "JUMPIFNOT" or CMP[name]
				or name == "FORNPREP" or name == "FORNLOOP" or name:sub(1, 7) == "JUMPXEQ" or name == "CMPPROTO" then
				it.target = pc + 1 + d
			elseif name == "JUMPX" then it.target = pc + 1 + e
			elseif name == "LOADB" and it.C ~= 0 then it.target = pc + 1 + it.C
			end
			if it.target then targets[it.target] = true end
			pc += it.aux and 2 or 1
		end

		local params = {}
		for i = 0, p.numparams - 1 do params[#params + 1] = R(i, 0) end
		if p.vararg then params[#params + 1] = "..." end
		local title = p.id == chunk.main and "main chunk" or format("proto_%d", p.id)
		out[#out + 1] = format("-- %s%s | line %d | params %d | upvalues %d | stack %d", title,
			p.name and (" \"" .. p.name .. "\"") or "", p.linedefined, p.numparams, p.nups, p.maxstack)
		local fname = p.id == chunk.main and "__main" or ("proto_" .. p.id)
		out[#out + 1] = format("local function %s(%s)", fname, concat(params, ", "))

		local depth, lastLine = 1, nil
		local namecall = {}
		local closurePending
		local function emit(s, pcAt)
			local line = p.lines and p.lines[pcAt]
			local tag = ""
			if line and line ~= lastLine then tag = "  -- L" .. line; lastLine = line end
			out[#out + 1] = string.rep("\t", depth) .. s .. tag
		end

		for _, it in ipairs(ins) do
			local op, A, B, C, D, pc = it.op, it.A, it.B, it.C, it.D, it.pc
			if targets[pc] then out[#out + 1] = string.rep("\t", math.max(depth - 1, 0)) .. "::L" .. pc .. "::" end
			if op ~= "CAPTURE" and closurePending then
				out[#out] = out[#out] .. "  -- captures " .. concat(closurePending, ", ")
				closurePending = nil
			end
			local function r(x) return R(x, pc) end
			if op == "LOADNIL" then emit(r(A) .. " = nil", pc)
			elseif op == "LOADB" then emit(r(A) .. " = " .. tostring(B ~= 0) .. (C ~= 0 and ("; goto L" .. it.target) or ""), pc)
			elseif op == "LOADN" then emit(r(A) .. " = " .. D, pc)
			elseif op == "LOADK" then emit(r(A) .. " = " .. kLit(p, D), pc)
			elseif op == "LOADKX" then emit(r(A) .. " = " .. kLit(p, it.aux), pc)
			elseif op == "MOVE" then emit(r(A) .. " = " .. r(B), pc)
			elseif op == "GETGLOBAL" then emit(r(A) .. " = " .. (kStr(p, it.aux) or "?"), pc)
			elseif op == "SETGLOBAL" then emit((kStr(p, it.aux) or "?") .. " = " .. r(A), pc)
			elseif op == "GETUPVAL" then emit(r(A) .. " = " .. U(B), pc)
			elseif op == "SETUPVAL" then emit(U(B) .. " = " .. r(A), pc)
			elseif op == "CLOSEUPVALS" then -- scope end, nothing to show
			elseif op == "GETIMPORT" then emit(r(A) .. " = " .. kLit(p, D), pc)
			elseif op == "GETTABLE" then emit(r(A) .. " = " .. r(B) .. "[" .. r(C) .. "]", pc)
			elseif op == "SETTABLE" then emit(r(B) .. "[" .. r(C) .. "] = " .. r(A), pc)
			elseif op == "GETTABLEKS" then emit(r(A) .. " = " .. r(B) .. field(p, it.aux), pc)
			elseif op == "SETTABLEKS" then emit(r(B) .. field(p, it.aux) .. " = " .. r(A), pc)
			-- userdata-atom forms keep the constant index in the low 16 bits of AUX
			elseif op == "GETUDATAKS" then emit(r(A) .. " = " .. r(B) .. field(p, band(it.aux, 0xffff)), pc)
			elseif op == "SETUDATAKS" then emit(r(B) .. field(p, band(it.aux, 0xffff)) .. " = " .. r(A), pc)
			elseif op == "NAMECALLUDATA" then namecall[A] = { obj = r(B), method = kStr(p, band(it.aux, 0xffff)) or "?" }
			elseif op == "CMPPROTO" then
				emit(format("if not isclosureof(%s, proto_%d) then goto L%d end", r(A), it.aux, it.target), pc)
			elseif op == "GETTABLEN" then emit(r(A) .. " = " .. r(B) .. "[" .. (C + 1) .. "]", pc)
			elseif op == "SETTABLEN" then emit(r(B) .. "[" .. (C + 1) .. "] = " .. r(A), pc)
			elseif op == "NEWCLOSURE" then
				emit(r(A) .. " = proto_" .. tostring(p.children[D + 1]), pc); closurePending = {}
			elseif op == "DUPCLOSURE" then emit(r(A) .. " = " .. kLit(p, D), pc); closurePending = {}
			elseif op == "CAPTURE" then
				if closurePending then
					local kind = A == 0 and "val " or A == 1 and "ref " or "up "
					insert(closurePending, kind .. (A == 2 and U(B) or r(B)))
				end
			elseif op == "NAMECALL" then namecall[A] = { obj = r(B), method = kStr(p, it.aux) or "?" }
			elseif op == "CALL" or op == "CALLFB" then
				local nc = namecall[A]
				namecall[A] = nil
				local args
				if nc then
					args = B == 0 and regList(A + 2, -1, pc) or regList(A + 2, B - 2, pc)
				else
					args = B == 0 and regList(A + 1, -1, pc) or regList(A + 1, B - 1, pc)
				end
				local callee = nc and (nc.obj .. ":" .. nc.method) or r(A)
				local lhs = C == 0 and (regList(A, -1, pc) .. " = ") or (C > 1 and (regList(A, C - 1, pc) .. " = ") or "")
				emit(lhs .. callee .. "(" .. args .. ")", pc)
			elseif op == "RETURN" then
				emit("return" .. (B == 0 and (" " .. regList(A, -1, pc)) or (B > 1 and (" " .. regList(A, B - 1, pc)) or "")), pc)
			elseif op == "JUMP" or op == "JUMPBACK" or op == "JUMPX" then emit("goto L" .. it.target, pc)
			elseif op == "JUMPIF" then emit("if " .. r(A) .. " then goto L" .. it.target .. " end", pc)
			elseif op == "JUMPIFNOT" then emit("if not " .. r(A) .. " then goto L" .. it.target .. " end", pc)
			elseif CMP[op] then emit(format("if %s %s %s then goto L%d end", r(A), CMP[op], r(it.aux), it.target), pc)
			elseif op == "JUMPXEQKNIL" or op == "JUMPXEQKB" or op == "JUMPXEQKN" or op == "JUMPXEQKS" then
				local neg = rshift(it.aux, 31) == 1
				local val
				if op == "JUMPXEQKNIL" then val = "nil"
				elseif op == "JUMPXEQKB" then val = tostring(band(it.aux, 1) == 1)
				else val = kLit(p, band(it.aux, 0xffffff)) end
				emit(format("if %s %s %s then goto L%d end", r(A), neg and "~=" or "==", val, it.target), pc)
			elseif ARITH[op] then emit(format("%s = %s %s %s", r(A), r(B), ARITH[op], r(C)), pc)
			elseif ARITHK[op] then emit(format("%s = %s %s %s", r(A), r(B), ARITHK[op], kLit(p, C)), pc)
			elseif op == "SUBRK" then emit(format("%s = %s - %s", r(A), kLit(p, B), r(C)), pc)
			elseif op == "DIVRK" then emit(format("%s = %s / %s", r(A), kLit(p, B), r(C)), pc)
			elseif op == "AND" then emit(format("%s = %s and %s", r(A), r(B), r(C)), pc)
			elseif op == "OR" then emit(format("%s = %s or %s", r(A), r(B), r(C)), pc)
			elseif op == "ANDK" then emit(format("%s = %s and %s", r(A), r(B), kLit(p, C)), pc)
			elseif op == "ORK" then emit(format("%s = %s or %s", r(A), r(B), kLit(p, C)), pc)
			elseif op == "CONCAT" then
				local t = {}
				for i = B, C do t[#t + 1] = r(i) end
				emit(r(A) .. " = " .. concat(t, " .. "), pc)
			elseif op == "NOT" then emit(r(A) .. " = not " .. r(B), pc)
			elseif op == "MINUS" then emit(r(A) .. " = -" .. r(B), pc)
			elseif op == "LENGTH" then emit(r(A) .. " = #" .. r(B), pc)
			elseif op == "NEWTABLE" then emit(r(A) .. " = {}", pc)
			elseif op == "DUPTABLE" then emit(r(A) .. " = " .. kLit(p, D), pc)
			elseif op == "SETLIST" then
				local vals = C == 0 and regList(B, -1, pc) or regList(B, C - 1, pc)
				emit(format("%s[%d...] = %s", r(A), it.aux, vals), pc)
			elseif op == "FORNPREP" then
				emit(format("for %s = %s, %s, %s do  -- exit L%d", r(A + 2), r(A + 2), r(A), r(A + 1), it.target), pc)
				depth += 1
			elseif op == "FORNLOOP" then depth = math.max(1, depth - 1); emit("end  -- numeric for", pc)
			elseif op == "FORGPREP" or op == "FORGPREP_INEXT" or op == "FORGPREP_NEXT" then
				local loopPc = pc + 1 + D
				local auxW = code[loopPc + 2]
				local nvars = auxW and band(auxW, 0xff) or 1
				local iter = op == "FORGPREP_INEXT" and "ipairs-style " or op == "FORGPREP_NEXT" and "pairs-style " or ""
				emit(format("for %s in %s, %s, %s do  -- %sloop", regList(A + 3, math.max(nvars, 1), pc), r(A), r(A + 1), r(A + 2), iter), pc)
				depth += 1
			elseif op == "FORGLOOP" then depth = math.max(1, depth - 1); emit("end  -- generic for", pc)
			elseif op == "GETVARARGS" then emit((B == 0 and regList(A, -1, pc) or regList(A, B - 1, pc)) .. " = ...", pc)
			elseif op == "BREAK" then emit("-- debugger break", pc)
			elseif op == "NOP" or op == "PREPVARARGS" or op == "COVERAGE" or op == "NATIVECALL" or op:sub(1, 8) == "FASTCALL"
				or op == "FASTPCALL" then
				-- no source-level effect (fastcalls fall through to the CALL that follows)
			else
				emit(format("-- %s A=%d B=%d C=%d D=%d", op, A, B, C, D), pc)
			end
		end
		if closurePending and #closurePending > 0 then out[#out] = out[#out] .. "  -- captures " .. concat(closurePending, ", ") end
		out[#out + 1] = "end"
		out[#out + 1] = ""
	end

	function Lifter.lift(bytecode)
		local chunk = Lifter.parse(bytecode)
		local dec = pickDecoder(chunk)
		local out = {
			format("-- Scrdsx lifter | Luau bytecode v%d (types v%d) | %d functions | opcodes: %s", chunk.version,
				chunk.typesVersion, chunk.nprotos, dec.name),
			"-- Register-level listing recovered from bytecode, not the original source. Jumps are goto labels;",
			"-- '>' / '>=' come from JUMPIFNOTLE / JUMPIFNOTLT (exact for numbers). -- Lnn = source line.",
			"",
		}
		local ids = {}
		for id in pairs(chunk.protos) do if id ~= chunk.main then ids[#ids + 1] = id end end
		table.sort(ids, function(a, b) return a > b end)
		for _, id in ipairs(ids) do liftProto(chunk, chunk.protos[id], dec.f, out) end
		liftProto(chunk, chunk.protos[chunk.main], dec.f, out)
		out[#out + 1] = "return __main(...)"
		return concat(out, "\n")
	end
end

----------------------------------------------------------------------------------------------------
-- decompile one script: executor decompiler first, the lifter when that fails / is missing
----------------------------------------------------------------------------------------------------
local Dec = { cache = {}, exec = 0, lifted = 0, failed = 0, cached = 0 }
local BAD_OUTPUT = { "failed to decompile", "decompilation failed", "decompile failed", "unable to decompile", "not supported",
	"-- error", "timed out", "timeout" }

local function looksBroken(s)
	if type(s) ~= "string" or #s < 8 then return true end
	if #s < 400 then
		local low = s:lower()
		for _, b in ipairs(BAD_OUTPUT) do if low:find(b, 1, true) then return true end end
	end
	return false
end

local function withTimeout(fn, arg, t)
	local done, res, err = false, nil, nil
	local th = task.spawn(function()
		local ok, r = pcall(fn, arg)
		if ok then res = r else err = tostring(r) end
		done = true
	end)
	local t0 = os.clock()
	while not done and os.clock() - t0 < t do task.wait(0.03) end
	if not done then pcall(task.cancel, th) return nil, "timed out after " .. t .. "s" end
	return res, err
end

local function fetchBytecode(scr)
	if not X.getscriptbytecode then return nil end
	local ok, bc = pcall(X.getscriptbytecode, scr)
	return ok and type(bc) == "string" and #bc > 0 and bc or nil
end

-- identity of a script's code: the executor hash when there is one (cheap), else the bytecode itself
function Dec.key(scr)
	if X.getscripthash then
		local ok, h = pcall(X.getscripthash, scr)
		if ok and type(h) == "string" and #h > 0 then return h, nil end
	end
	local bc = fetchBytecode(scr)
	return bc, bc
end

function Dec.run(scr, bytecode)
	bytecode = bytecode or fetchBytecode(scr)
	local key = bytecode
	if key and Dec.cache[key] then Dec.cached += 1 return Dec.cache[key].src, Dec.cache[key].how end

	local src, how, why
	if CFG.Decompiler ~= "lifter" and X.decompile then
		local r, err = withTimeout(X.decompile, scr, CFG.DecompileTimeout)
		if not looksBroken(r) then src, how = r, "executor" else why = err or (type(r) == "string" and r:sub(1, 120)) or "empty output" end
	end
	if not src and CFG.Decompiler ~= "executor" and bytecode then
		local ok, r = pcall(Lifter.lift, bytecode)
		if ok then
			src, how = (why and ("-- executor decompile failed: " .. why:gsub("\n", " ") .. "\n") or "") .. r, "lifter"
		else why = (why and (why .. " | ") or "") .. "lifter: " .. tostring(r) end
	end
	if not src then
		Dec.failed += 1
		src = "-- could not recover source: " .. (why or (bytecode and "no decompiler" or "no bytecode (getscriptbytecode missing or blocked)"))
		how = "failed"
	elseif how == "executor" then Dec.exec += 1 else Dec.lifted += 1 end
	if key then Dec.cache[key] = { src = src, how = how } end
	return src, how
end

----------------------------------------------------------------------------------------------------
-- rbxlx serializer (property list comes from the live API dump: everything with Serialization CanSave+CanLoad)
----------------------------------------------------------------------------------------------------
local Ser = { classes = nil, propCache = {}, skippedTypes = {}, misplaced = {}, propsWritten = 0 }
local READ_ALIAS = { Color3uint8 = "Color", size = "Size", shape = "Shape", formFactorRaw = "FormFactor", heat_xml = "Heat",
	size_xml = "Size", xmlRead_MaxDistance_3 = "RollOffMaxDistance", MaxDistance = "RollOffMaxDistance", archivable = "Archivable",
	opacity_xml = "Opacity", riseVelocity_xml = "RiseVelocity", MaterialVariantSerialized = "MaterialVariant",
	Part0Internal = "Part0", Part1Internal = "Part1" }

-- Props Studio saves under an internal name the API dump never lists (it marks the public twin CanSave=false), from
-- rbx-dom's patches/*.yml SerializesAs entries. Without these every part loaded with the default Size and grey Color,
-- MeshParts with no InitialSize (so Studio scaled the mesh by Size/1,1,1: huge), Balls/Cylinders as blocks and welds unlinked.
local EXTRA_PROPS = {
	BasePart = { { name = "size", cat = "DataType", type = "Vector3" }, { name = "Color3uint8", cat = "DataType", type = "Color3uint8" },
		{ name = "MaterialVariantSerialized", cat = "Primitive", type = "string" } },
	FormFactorPart = { { name = "formFactorRaw", cat = "Enum", type = "FormFactor" } },
	Part = { { name = "shape", cat = "Enum", type = "PartType" } },
	MeshPart = { { name = "InitialSize", cat = "DataType", type = "Vector3" } },
	PartOperation = { { name = "InitialSize", cat = "DataType", type = "Vector3" } },
	Model = { { name = "ScaleFactor", cat = "Primitive", type = "float" } },
	Fire = { { name = "size_xml", cat = "Primitive", type = "float" }, { name = "heat_xml", cat = "Primitive", type = "float" } },
	Smoke = { { name = "size_xml", cat = "Primitive", type = "float" }, { name = "opacity_xml", cat = "Primitive", type = "float" },
		{ name = "riseVelocity_xml", cat = "Primitive", type = "float" } },
	WeldConstraint = { { name = "Part0Internal", cat = "Class", type = "BasePart" }, { name = "Part1Internal", cat = "Class", type = "BasePart" } },
}

local function httpGet(url)
	local ok, body = pcall(function() return game:HttpGet(url) end)
	if ok and type(body) == "string" and #body > 0 then return body end
	if X.request then
		local ok2, res = pcall(X.request, { Url = url, Method = "GET" })
		if ok2 and res and res.Body and (res.StatusCode or 200) < 400 then return res.Body end
	end
	return nil
end

function Ser.loadApi()
	if Ser.classes then return true end
	local body = CFG.ApiDumpJson or httpGet(CFG.ApiDumpUrl) -- ApiDumpJson: paste the dump yourself if HttpGet is blocked
	if not body then return false, "couldn't download the API dump" end
	local ok, data = pcall(HttpService.JSONDecode, HttpService, body)
	if not ok or type(data) ~= "table" or not data.Classes then return false, "API dump didn't parse" end
	local classes = {}
	for _, c in ipairs(data.Classes) do
		local props = {}
		for _, m in ipairs(c.Members or {}) do
			local s = m.Serialization
			if m.MemberType == "Property" and s and s.CanSave and s.CanLoad then
				insert(props, { name = m.Name, cat = m.ValueType.Category, type = m.ValueType.Name })
			end
		end
		local service = false
		for _, t in ipairs(c.Tags or {}) do if t == "Service" then service = true end end
		classes[c.Name] = { super = c.Superclass, props = props, service = service }
	end
	for cls, extra in pairs(EXTRA_PROPS) do
		local c = classes[cls]
		if c then
			local have = {}
			for _, p in ipairs(c.props) do have[p.name] = true end
			for _, p in ipairs(extra) do if not have[p.name] then insert(c.props, p) end end
		end
	end
	Ser.classes = classes
	return true
end

function Ser.isA(cls, base)
	while cls do
		if cls == base then return true end
		local c = Ser.classes[cls]
		cls = c and c.super
	end
	return false
end

-- Where Studio refuses to load a class (found by deserializing every class under a Folder in Studio). Objects that end
-- up somewhere else (mostly loose nil instances put in _NilInstances) would make the whole file fail to open, so the
-- writer leaves them out. parentCls is nil for the top level of the file.
function Ser.parentOk(cls, parentCls)
	local isA = Ser.isA
	if cls == "" or not Ser.classes[cls] then return false end -- nameless/unknown engine objects: Studio drops them anyway
	if cls == "Dragger" or cls == "AdvancedDragger" or cls == "DataModel" then return false end
	if Ser.classes[cls].service or cls:sub(-7) == "Service" then return parentCls == nil end
	if isA(cls, "BaseWrap") then return isA(parentCls, "MeshPart") end -- WrapLayer, WrapTarget, WrapDeformer
	if cls == "Bone" then return parentCls == nil or isA(parentCls, "BasePart") or isA(parentCls, "Bone") end
	if cls == "Animator" then return isA(parentCls, "Humanoid") or isA(parentCls, "AnimationController") end
	if cls == "AdPortal" then return isA(parentCls, "Part") end
	if cls == "Terrain" then return parentCls == "Workspace" end
	return true
end

function Ser.propsFor(cls)
	local cached = Ser.propCache[cls]
	if cached then return cached end
	local list, seen, cur = {}, {}, cls
	while cur and Ser.classes[cur] do
		for _, p in ipairs(Ser.classes[cur].props) do
			if not seen[p.name] then seen[p.name] = true; insert(list, p) end
		end
		cur = Ser.classes[cur].super
	end
	-- Studio refuses a file holding both a legacy ContentId prop (SoundId, Texture, MeshId, ColorMap...) and its new
	-- Content-typed twin (AudioContent, TextureContent, MeshContent...) when it reads them as different, and the twins'
	-- names don't follow one pattern (SoundId <-> AudioContent). So a class that has any legacy ContentId prop writes
	-- none of its Content-typed props; Studio fills every twin from the legacy value on load.
	local hasLegacy = false
	for _, p in ipairs(list) do if p.type == "ContentId" then hasLegacy = true break end end
	if hasLegacy then
		local kept = {}
		for _, p in ipairs(list) do if p.type ~= "Content" then insert(kept, p) end end
		list = kept
	end
	Ser.propCache[cls] = list
	return list
end

local function idx(i, n) return i[n] end
local function getScale(i) return i:GetScale() end
function Ser.read(inst, prop)
	local ok, v = pcall(idx, inst, prop.name)
	if ok then return true, v end
	-- the public twin first: executors' gethiddenproperty returns odd shapes for some internal props (Color3uint8 as
	-- a packed number or 0-255 Color3), while the public one is always the real typed value
	local alias = READ_ALIAS[prop.name]
	if alias then
		ok, v = pcall(idx, inst, alias)
		if ok then return true, v end
	end
	if prop.name == "ScaleFactor" then
		ok, v = pcall(getScale, inst)
		if ok then return true, v end
	end
	if X.gethiddenproperty then
		local ok2, v2 = pcall(X.gethiddenproperty, inst, prop.name)
		if ok2 and v2 ~= nil then return true, v2 end
	end
	-- InitialSize (the mesh's own size; Studio scales the mesh by Size/InitialSize) has no public twin; MeshSize holds
	-- the same bounds once the mesh has loaded. Zero means it hadn't, and writing 0,0,0 would break the part.
	if prop.name == "InitialSize" then
		ok, v = pcall(idx, inst, "MeshSize")
		if ok and typeof(v) == "Vector3" and v.Magnitude > 0 then return true, v end
	end
	return false
end

local XML_ESC = { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;" }
local function esc(s)
	s = tostring(s)
	s = s:gsub("[&<>\"]", XML_ESC)
	return (s:gsub("[%z\1-\8\11\12\14-\31]", "")) -- control chars are illegal in XML 1.0
end
local function xnum(n)
	if n ~= n then return "NAN" end
	if n == math.huge then return "INF" end
	if n == -math.huge then return "-INF" end
	if n == math.floor(n) and math.abs(n) < 2 ^ 53 then return format("%d", n) end
	return format("%.9g", n)
end
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function base64(s)
	local out = {}
	for i = 1, #s, 3 do
		local a, b, c = s:byte(i, i + 2)
		local n = a * 65536 + (b or 0) * 256 + (c or 0)
		local q = { rshift(n, 18), band(rshift(n, 12), 63), band(rshift(n, 6), 63), band(n, 63) }
		out[#out + 1] = B64:sub(q[1] + 1, q[1] + 1) .. B64:sub(q[2] + 1, q[2] + 1)
			.. (b and B64:sub(q[3] + 1, q[3] + 1) or "=") .. (c and B64:sub(q[4] + 1, q[4] + 1) or "=")
	end
	return concat(out)
end
local function xyz(v) return "<X>" .. xnum(v.X) .. "</X><Y>" .. xnum(v.Y) .. "</Y><Z>" .. xnum(v.Z) .. "</Z>" end
local function cfBody(v)
	local c = { v:GetComponents() }
	local keys = { "X", "Y", "Z", "R00", "R01", "R02", "R10", "R11", "R12", "R20", "R21", "R22" }
	local t = {}
	for i = 1, 12 do t[i] = "<" .. keys[i] .. ">" .. xnum(c[i]) .. "</" .. keys[i] .. ">" end
	return concat(t)
end
local function tag(t, name, inner) return "<" .. t .. ' name="' .. esc(name) .. '">' .. inner .. "</" .. t .. ">" end

-- returns the XML for one property, or nil when the type can't be written
function Ser.encode(prop, v, refs)
	local name, ty, tv = prop.name, prop.type, typeof(v)
	if prop.cat == "Enum" then
		if tv == "EnumItem" then return tag("token", name, tostring(v.Value)) end
		if tv == "number" then return tag("token", name, tostring(v)) end
		return nil
	end
	if prop.cat == "Class" then
		local r = tv == "Instance" and refs[v]
		return tag("Ref", name, r or "null")
	end
	if ty == "bool" then return tag("bool", name, tostring(v == true))
	elseif ty == "int" or ty == "int64" or ty == "float" or ty == "double" then
		if tv ~= "number" then return nil end
		return tag(ty, name, xnum(v))
	elseif ty == "string" then return tv == "string" and tag("string", name, esc(v)) or nil
	elseif ty == "Content" or ty == "ContentId" then
		local s = tv == "string" and v or (tv ~= "nil" and (pcall(idx, v, "Uri") and v.Uri)) or ""
		if type(s) ~= "string" or s == "" then
			-- an empty new-style Content prop (AudioContent, TextureContent...) is left out instead of written as null:
			-- executors usually read it back empty even when its legacy twin (SoundId, Texture...) has the asset, and
			-- Studio won't open a file where the pair disagrees. Left out, Studio fills it from the twin on load.
			if ty == "Content" then return nil end
			return tag("Content", name, "<null></null>")
		end
		-- legacy ContentId is <url>; the new Content type uses <uri> (only reached for classes with no legacy twin)
		local el = ty == "Content" and "uri" or "url"
		return tag("Content", name, "<" .. el .. ">" .. esc(s) .. "</" .. el .. ">")
	elseif ty == "ProtectedString" then return tv == "string" and tag("ProtectedString", name, esc(v)) or nil
	elseif ty == "BinaryString" then return tv == "string" and tag("BinaryString", name, base64(v)) or nil
	elseif tv == "Vector3" then return tag("Vector3", name, xyz(v))
	elseif tv == "Vector2" then return tag("Vector2", name, "<X>" .. xnum(v.X) .. "</X><Y>" .. xnum(v.Y) .. "</Y>")
	elseif tv == "Vector3int16" then return tag("Vector3int16", name, xyz(v))
	elseif tv == "Vector2int16" then return tag("Vector2int16", name, "<X>" .. v.X .. "</X><Y>" .. v.Y .. "</Y>")
	elseif tv == "CFrame" then
		if ty == "OptionalCoordinateFrame" then return tag("OptionalCoordinateFrame", name, "<CFrame>" .. cfBody(v) .. "</CFrame>") end
		return tag("CoordinateFrame", name, cfBody(v))
	elseif tv == "Color3" then
		if ty == "Color3uint8" then
			local function u8(c) return math.clamp(math.floor(c * 255 + 0.5), 0, 255) end
			local r, g, b = u8(v.R), u8(v.G), u8(v.B)
			return tag("Color3uint8", name, tostring(4278190080 + r * 65536 + g * 256 + b))
		end
		return tag("Color3", name, "<R>" .. xnum(v.R) .. "</R><G>" .. xnum(v.G) .. "</G><B>" .. xnum(v.B) .. "</B>")
	elseif tv == "BrickColor" then return tag("int", name, tostring(v.Number))
	elseif tv == "UDim" then return tag("UDim", name, "<S>" .. xnum(v.Scale) .. "</S><O>" .. v.Offset .. "</O>")
	elseif tv == "UDim2" then
		return tag("UDim2", name, "<XS>" .. xnum(v.X.Scale) .. "</XS><XO>" .. v.X.Offset .. "</XO><YS>" .. xnum(v.Y.Scale)
			.. "</YS><YO>" .. v.Y.Offset .. "</YO>")
	elseif tv == "Rect" then
		return tag("Rect2D", name, "<min><X>" .. xnum(v.Min.X) .. "</X><Y>" .. xnum(v.Min.Y) .. "</Y></min><max><X>"
			.. xnum(v.Max.X) .. "</X><Y>" .. xnum(v.Max.Y) .. "</Y></max>")
	elseif tv == "NumberRange" then return tag("NumberRange", name, xnum(v.Min) .. " " .. xnum(v.Max) .. " ")
	elseif tv == "NumberSequence" then
		local t = {}
		for _, k in ipairs(v.Keypoints) do t[#t + 1] = xnum(k.Time) .. " " .. xnum(k.Value) .. " " .. xnum(k.Envelope) .. " " end
		return tag("NumberSequence", name, concat(t))
	elseif tv == "ColorSequence" then
		local t = {}
		for _, k in ipairs(v.Keypoints) do
			t[#t + 1] = xnum(k.Time) .. " " .. xnum(k.Value.R) .. " " .. xnum(k.Value.G) .. " " .. xnum(k.Value.B) .. " 0 "
		end
		return tag("ColorSequence", name, concat(t))
	elseif tv == "PhysicalProperties" then
		return tag("PhysicalProperties", name, "<CustomPhysics>true</CustomPhysics><Density>" .. xnum(v.Density)
			.. "</Density><Friction>" .. xnum(v.Friction) .. "</Friction><Elasticity>" .. xnum(v.Elasticity)
			.. "</Elasticity><FrictionWeight>" .. xnum(v.FrictionWeight) .. "</FrictionWeight><ElasticityWeight>"
			.. xnum(v.ElasticityWeight) .. "</ElasticityWeight>")
	elseif ty == "PhysicalProperties" and tv == "nil" then
		return tag("PhysicalProperties", name, "<CustomPhysics>false</CustomPhysics>")
	elseif tv == "Faces" then
		local bits = (v.Right and 1 or 0) + (v.Top and 2 or 0) + (v.Back and 4 or 0) + (v.Left and 8 or 0)
			+ (v.Bottom and 16 or 0) + (v.Front and 32 or 0)
		return tag("Faces", name, "<faces>" .. bits .. "</faces>")
	elseif tv == "Axes" then
		return tag("Axes", name, "<axes>" .. ((v.X and 1 or 0) + (v.Y and 2 or 0) + (v.Z and 4 or 0)) .. "</axes>")
	elseif tv == "Ray" then
		return tag("Ray", name, "<origin>" .. xyz(v.Origin) .. "</origin><direction>" .. xyz(v.Direction) .. "</direction>")
	elseif tv == "Font" then
		return tag("Font", name, "<Family><url>" .. esc(v.Family) .. "</url></Family><Weight>" .. v.Weight.Value
			.. "</Weight><Style>" .. v.Style.Name .. "</Style>")
	end
	Ser.skippedTypes[ty] = (Ser.skippedTypes[ty] or 0) + 1
	return nil
end

----------------------------------------------------------------------------------------------------
-- the dump
----------------------------------------------------------------------------------------------------
local PHASES = { { "wait", "Waiting for the game to load", 0.05 }, { "scan", "Scanning instances", 0.05 },
	{ "scripts", "Decompiling scripts", 0.35 }, { "explore", "Scripts saved: explore the map", 0 },
	{ "rescan", "Scanning instances again", 0.05 }, { "newscripts", "Decompiling newly loaded scripts", 0.05 },
	{ "rbxlx", "Saving place (.rbxlx)", 0.40 }, { "extra", "Writing remotes + info", 0.05 } }
local VPHASES = { { "wait", "Waiting for the game to load", 0.05 }, { "vscan", "Finding vehicles", 0.10 },
	{ "scripts", "Decompiling vehicle scripts", 0.35 }, { "vwrite", "Saving vehicles", 0.45 }, { "extra", "Writing remotes + info", 0.05 } }
local State = { mode = "full", phases = PHASES, running = false, phase = nil, phaseFrac = 0, pct = 0, t0 = nil, t1 = nil, out = nil, cancel = false,
	waiting = false, instTotal = 0, instDone = 0, scriptTotal = 0, scriptDone = 0 }

----------------------------------------------------------------------------------------------------
-- streamed-out keeper: during the explore pause, anything StreamingEnabled unloads behind you is cloned so the map
-- save still has it. Signals are deferred, so by the time DescendantRemoving runs the removed piece's Parent is already
-- nil: parents are remembered ahead of time in parentOf.
----------------------------------------------------------------------------------------------------
local Keep = { on = false, byParent = {}, of = {}, clones = {}, n = 0, conns = {},
	parentOf = setmetatable({}, { __mode = "k" }), addedAt = setmetatable({}, { __mode = "k" }) }
local function keepClass(d) return (d:IsA("BasePart") and not d:IsA("Terrain")) or d:IsA("Model") end
function Keep.stop()
	Keep.on = false
	for _, c in ipairs(Keep.conns) do pcall(function() c:Disconnect() end) end
	Keep.conns = {}
end
function Keep.clear()
	Keep.stop()
	Keep.byParent, Keep.of, Keep.clones, Keep.n = {}, {}, {}, 0
	Keep.parentOf = setmetatable({}, { __mode = "k" })
	Keep.addedAt = setmetatable({}, { __mode = "k" })
end
local function keepable(d, ws)
	if not keepClass(d) then return false end
	local t = Keep.addedAt[d]
	if t and os.clock() - t < CFG.KeepMinLife then return false end -- spawned and gone again: effects, bullets, debris
	if d:IsA("Model") and d:FindFirstChildOfClass("Humanoid") and Players:FindFirstChild(d.Name) then return false end
	local cam = ws.CurrentCamera
	local p = d.Parent or Keep.parentOf[d]
	if not p then return false end
	while p and p ~= ws do
		if Keep.of[p] or p == cam then return false end -- an ancestor going out is already kept with its children
		if p:IsA("Model") and p:FindFirstChildOfClass("Humanoid") and Players:FindFirstChild(p.Name) then return false end
		p = p.Parent or Keep.parentOf[p]
	end
	return p == ws
end
function Keep.start()
	Keep.clear()
	Keep.on = true
	local ws = workspace
	insert(Keep.conns, ws.DescendantAdded:Connect(function(d)
		Keep.addedAt[d] = os.clock()
		if keepClass(d) then Keep.parentOf[d] = d.Parent end
		local k = Keep.of[d]
		if k then -- the same instance streamed back in: use the live one again
			Keep.of[d] = nil
			local set = Keep.byParent[k.parent]
			if set and set[k.clone] then set[k.clone] = nil; Keep.clones[k.clone] = nil; Keep.n -= 1 end
		end
	end))
	insert(Keep.conns, ws.DescendantRemoving:Connect(function(d)
		if not Keep.on or Keep.of[d] or Keep.n >= CFG.KeepMax then return end
		local ok, yes = pcall(keepable, d, ws)
		if not ok or not yes then return end
		local okc, c = pcall(d.Clone, d) -- nil when Archivable is off
		if not okc or not c then return end
		local parent = d.Parent or Keep.parentOf[d]
		Keep.of[d] = { clone = c, parent = parent }
		Keep.clones[c] = true
		local set = Keep.byParent[parent]
		if not set then set = {}; Keep.byParent[parent] = set end
		set[c] = true
		Keep.n += 1
	end))
	-- remember where everything already loaded sits (yields so a big map doesn't freeze the game)
	task.spawn(function()
		local ok, all = pcall(ws.GetDescendants, ws)
		if not ok then return end
		for i, d in ipairs(all) do
			if not Keep.on then return end
			if Keep.parentOf[d] == nil and keepClass(d) then Keep.parentOf[d] = d.Parent end
			if i % 4000 == 0 then task.wait() end
		end
	end)
end
function Keep.childrenOf(node)
	local set = Keep.byParent[node]
	if not set then return nil end
	local out = {}
	for c in pairs(set) do insert(out, c) end
	return out
end
function Keep.orphans() -- kept pieces whose old parent is gone too
	local out = {}
	for parent, set in pairs(Keep.byParent) do
		local ok, inGame = pcall(parent.IsDescendantOf, parent, game)
		if not (ok and inGame) then for c in pairs(set) do insert(out, c) end end
	end
	return out
end

----------------------------------------------------------------------------------------------------
-- vehicle finder: the "Dump vehicles" button saves only the cars (players' cars in Workspace, the templates the game
-- keeps in ReplicatedStorage, ...) instead of the whole map
----------------------------------------------------------------------------------------------------
local Veh = {}

-- a real Model, not Workspace / WorldModel (those inherit from Model too)
local function isPlainModel(i)
	return typeof(i) == "Instance" and i:IsA("Model") and not i:IsA("WorldRoot")
end

local function isDriverSeat(d)
	if d:IsA("VehicleSeat") then return true end
	return d:IsA("Seat") and CFG.VehicleSeatNames[d.Name] == true
end

-- outermost Model above the seat that is still one vehicle: models are climbed until the parent is not a Model, but a
-- Model holding more than VehicleMaxSeats driver seats is a container (parking lot, dealer row), so the climb stops below it
local function vehicleRoot(seat, seatCount)
	local root, cur = nil, seat.Parent
	while isPlainModel(cur) do
		if (seatCount[cur] or 0) > CFG.VehicleMaxSeats then break end
		root = cur
		cur = cur.Parent
	end
	return root
end

local function sourceName(inst)
	local ok, full = pcall(inst.GetFullName, inst)
	local top = ok and type(full) == "string" and full:match("^[^%.]+") or nil
	if inst:IsDescendantOf(game) and top then return top end
	return "_Nil"
end

-- returns { { model, source, seat, parts, descendants } ... } sorted by source then name
function Veh.find(stepFn)
	local searchRoots = {}
	for _, s in ipairs(CFG.VehicleSearch) do
		local ok, svc = pcall(game.FindService, game, s)
		if ok and svc then insert(searchRoots, svc) end
	end
	local seats = {}
	for _, root in ipairs(searchRoots) do
		local ok, all = pcall(root.GetDescendants, root)
		if ok then
			for n, d in ipairs(all) do
				if isDriverSeat(d) then insert(seats, d) end
				if n % 2000 == 0 and stepFn then stepFn() end
			end
		end
	end
	if CFG.IncludeNil and X.getnilinstances then
		local ok, list = pcall(X.getnilinstances)
		if ok and type(list) == "table" then
			for _, i in ipairs(list) do
				if typeof(i) == "Instance" and i ~= gui then
					if isDriverSeat(i) then insert(seats, i) end
					local okd, all = pcall(i.GetDescendants, i)
					if okd then for _, d in ipairs(all) do if isDriverSeat(d) then insert(seats, d) end end end
				end
				if stepFn then stepFn() end
			end
		end
	end

	-- driver seats under every model ancestor, so a container of several cars can be told apart from one car
	local seatCount = {}
	for _, s in ipairs(seats) do
		local cur = s.Parent
		while isPlainModel(cur) do
			seatCount[cur] = (seatCount[cur] or 0) + 1
			cur = cur.Parent
		end
	end

	local found, seen, dedupe = {}, {}, {}
	for _, s in ipairs(seats) do
		local m = vehicleRoot(s, seatCount)
		if m and not seen[m] then
			seen[m] = true
			local okd, desc = pcall(m.GetDescendants, m)
			desc = okd and desc or {}
			local parts = 0
			for _, d in ipairs(desc) do if d:IsA("BasePart") then parts += 1 end end
			local key = m.Name .. "#" .. #desc
			if not (CFG.VehicleDedupe and dedupe[key]) then
				dedupe[key] = true
				insert(found, { model = m, source = sourceName(m), seat = s, parts = parts, descendants = #desc })
			end
		end
		if stepFn then stepFn() end
	end
	table.sort(found, function(a, b)
		if a.source ~= b.source then return a.source < b.source end
		return a.model.Name < b.model.Name
	end)
	return found
end

-- a model's owner as games usually store it: an Owner/Player attribute or ObjectValue/StringValue, or the player whose
-- character is sitting in the driver seat right now
function Veh.owner(v)
	local m = v.model
	for _, key in ipairs({ "Owner", "owner", "OwnerName", "Player", "PlayerName", "UserId", "OwnerId" }) do
		local ok, a = pcall(m.GetAttribute, m, key)
		if ok and a ~= nil then return key .. "=" .. tostring(a) end
		local val = m:FindFirstChild(key)
		if val and val:IsA("ValueBase") then
			local okv, x = pcall(idx, val, "Value")
			if okv and x ~= nil then return key .. "=" .. (typeof(x) == "Instance" and x.Name or tostring(x)) end
		end
	end
	local okO, occ = pcall(idx, v.seat, "Occupant")
	if okO and occ and occ.Parent then
		local plr = Players:GetPlayerFromCharacter(occ.Parent)
		if plr then return "driver=" .. plr.Name end
	end
	return nil
end

-- every BasePart's CFrame (+ what layout needs) read in ONE frame, no yields: the writer yields between parts, so live
-- reads would take the body from one frame and the wheels a few frames later and a moving car comes out torn apart
function Veh.snapshot(list)
	local cfSnap = {}
	for _, v in ipairs(list) do
		v.snap = {}
		local okd, desc = pcall(v.model.GetDescendants, v.model)
		if okd then
			for _, d in ipairs(desc) do
				if d:IsA("BasePart") then
					local okc, cf = pcall(idx, d, "CFrame")
					if okc and typeof(cf) == "CFrame" then
						cfSnap[d] = cf
						local oks, size = pcall(idx, d, "Size")
						local okt, tr = pcall(idx, d, "Transparency")
						local okk, cc = pcall(idx, d, "CanCollide")
						insert(v.snap, { part = d, size = oks and size or Vector3.one,
							shown = (okt and tr < 1) or (okk and cc == true) })
					end
				end
			end
		end
	end
	return cfSnap
end

-- the cars are spread over the whole map at their in-game spots; without the map they hang in the sky kilometres
-- apart and drop into the void on Play. Layout rewrites cfSnap: each car upright (levelled by its PrimaryPart or
-- driver seat), facing -Z, in a grid on a baseplate at the origin with its lowest visible/colliding part on the plate.
-- Returns the baseplate CFrame + size.
function Veh.layout(list, cfSnap)
	local boxes, cellX = {}, 0
	for i, v in ipairs(list) do
		local okp, pp = pcall(idx, v.model, "PrimaryPart")
		local refPart = (okp and pp and cfSnap[pp]) and pp or v.seat
		local ref = cfSnap[refPart]
		if not ref then
			local okv, piv = pcall(v.model.GetPivot, v.model)
			ref = okv and piv or CFrame.new()
		end
		ref = ref.Rotation + ref.Position
		local inv = ref:Inverse()
		local lo, hi = Vector3.one * math.huge, -Vector3.one * math.huge
		for _, s in ipairs(v.snap or {}) do
			local rel = inv * cfSnap[s.part]
			cfSnap[s.part] = rel
			if s.shown then
				-- axis-aligned half extents of the rotated box in car space
				local h = s.size / 2
				local r = rel.Rotation
				local e = Vector3.new(
					math.abs(r.XVector.X) * h.X + math.abs(r.YVector.X) * h.Y + math.abs(r.ZVector.X) * h.Z,
					math.abs(r.XVector.Y) * h.X + math.abs(r.YVector.Y) * h.Y + math.abs(r.ZVector.Y) * h.Z,
					math.abs(r.XVector.Z) * h.X + math.abs(r.YVector.Z) * h.Y + math.abs(r.ZVector.Z) * h.Z)
				lo, hi = lo:Min(rel.Position - e), hi:Max(rel.Position + e)
			end
		end
		if lo.X == math.huge then lo, hi = -Vector3.one, Vector3.one end
		-- junk bounds (a part parked far away) would make every cell huge: clamp the cell, not the car
		local size = (hi - lo):Min(Vector3.one * 150)
		cellX = math.max(cellX, size.X)
		boxes[i] = { lo = lo, hi = hi, depth = size.Z }
	end
	cellX += CFG.VehicleGap
	local cols = math.max(1, math.ceil(math.sqrt(#list)))
	local x0 = -(cols - 1) * cellX / 2
	-- every row is as deep as its longest vehicle, so one bus doesn't stretch all the rows
	local rowZ, z = {}, 20 -- the first 20 studs stay free so a player spawning at the origin lands on the plate
	for i = 1, #list, cols do
		local depth = 0
		for j = i, math.min(i + cols - 1, #list) do depth = math.max(depth, boxes[j].depth) end
		rowZ[(i - 1) // cols] = z + depth / 2
		z += depth + CFG.VehicleGap
	end
	for i, v in ipairs(list) do
		local b = boxes[i]
		local col, row = (i - 1) % cols, (i - 1) // cols
		local center = (b.lo + b.hi) / 2
		local place = CFrame.new(x0 + col * cellX - center.X, 0.05 - b.lo.Y, rowZ[row] - center.Z)
		for _, s in ipairs(v.snap or {}) do cfSnap[s.part] = place * cfSnap[s.part] end
		v.snap = nil
	end
	local w, d = cols * cellX + 40, z + 20
	return CFrame.new(0, -1, d / 2 - 20), Vector3.new(w, 2, d)
end
local function setPhase(key, sub)
	State.phase, State.phaseFrac = key, 0
	for _, p in ipairs(State.phases) do if p[1] == key then phaseLbl.Text = p[2] end end
	subLbl.Text = sub or ""
end
local function overall()
	local acc = 0
	for _, p in ipairs(State.phases) do
		if p[1] == State.phase then return acc + p[3] * math.clamp(State.phaseFrac, 0, 1) end
		acc += p[3]
	end
	return State.phase == "done" and 1 or 0
end

local budgetT = os.clock()
local function step()
	if os.clock() - budgetT > CFG.FrameBudget then
		task.wait()
		budgetT = os.clock()
	end
	if State.cancel then error("cancelled", 0) end
end

local function isClientScript(inst)
	local c = inst.ClassName
	if c == "LocalScript" or c == "ModuleScript" then return true end
	if c == "Script" then
		local ok, rc = pcall(idx, inst, "RunContext")
		return ok and rc == Enum.RunContext.Client
	end
	return false
end

-- vehicles mode: Workspace > Vehicles > <where it was found> > the vehicle models (fake folders, real models)
local function vehicleRoots()
	local bySource, order = {}, {}
	for _, v in ipairs(State.vehicles or {}) do
		local f = bySource[v.source]
		if not f then
			f = { fake = true, class = "Folder", name = v.source, children = {} }
			bySource[v.source] = f
			insert(order, f)
		end
		insert(f.children, v.model)
	end
	local folder = { fake = true, class = "Folder", name = "Vehicles", children = order }
	local kids = { folder }
	if CFG.VehicleLayout then
		-- props are filled in by the writer once Veh.layout has placed the cars (roots are gathered before that)
		State.plateNode = { fake = true, class = "Part", name = "Baseplate", children = {} }
		insert(kids, 1, State.plateNode)
	end
	return { { fake = true, class = "Workspace", name = "Workspace", children = kids } }
end

local function gatherRoots()
	if State.mode == "vehicles" then return vehicleRoots() end
	local roots = {}
	for _, s in ipairs(CFG.Services) do
		local ok, svc = pcall(game.FindService, game, s)
		if ok and svc then insert(roots, svc) end
	end
	if CFG.IncludeLocalPlayer and LP then
		local kids = {}
		for _, n in ipairs({ "PlayerGui", "Backpack", "PlayerScripts" }) do
			local f = LP:FindFirstChild(n)
			if f then insert(kids, { fake = true, class = "Folder", name = n, children = f:GetChildren() }) end
		end
		insert(roots, { fake = true, class = "Folder", name = "_LocalPlayer", children = kids })
	end
	if CFG.IncludeNil and X.getnilinstances then
		local ok, list = pcall(X.getnilinstances)
		if ok and type(list) == "table" then
			local keep, seen = {}, {}
			for _, i in ipairs(list) do
				if typeof(i) == "Instance" and not seen[i] and i ~= gui and not CFG.SkipClasses[i.ClassName]
					and not Keep.clones[i] and not Keep.of[i] -- kept streamed-out pieces are placed back below
					and i ~= game and i.ClassName ~= "DataModel" and i.ClassName ~= "" then -- game has no parent either: it
					-- used to come back here and the whole game got written a second time inside _NilInstances
					seen[i] = true
					insert(keep, i)
				end
			end
			insert(roots, { fake = true, class = "Folder", name = "_NilInstances", children = keep })
		end
	end
	local orphans = Keep.orphans()
	if #orphans > 0 then insert(roots, { fake = true, class = "Folder", name = "_StreamedOut", children = orphans }) end
	return roots
end

-- live children plus any kept streamed-out pieces that used to sit here
local function childrenOf(node)
	if type(node) == "table" then return node.children end
	local ok, k = pcall(node.GetChildren, node)
	k = ok and k or {}
	local kept = Keep.childrenOf(node)
	if kept then table.move(kept, 1, #kept, #k + 1, k) end
	return k
end

local function runDump(mode)
	local vehicles = mode == "vehicles"
	State.mode, State.phases, State.vehicles = vehicles and "vehicles" or "full", vehicles and VPHASES or PHASES, nil
	State.plateNode = nil
	State.running, State.cancel, State.t0, State.t1 = true, false, os.clock(), nil
	Load.snapshotAt, Load.sinceSnapshot = nil, nil
	Dec.exec, Dec.lifted, Dec.failed, Dec.cached = 0, 0, 0, 0
	Ser.propsWritten, Ser.skippedTypes, Ser.misplaced = 0, {}, {}
	FS.written = 0
	State.instDone, State.instTotal, State.scriptDone, State.scriptTotal, State.clones = 0, 0, 0, 0, 0
	startBtn.Text = "Cancel"

	local gameName = "Place"
	pcall(function() gameName = game:GetService("MarketplaceService"):GetProductInfo(game.PlaceId).Name end)
	local out = format("%s/%s_%d_%s%s", CFG.Folder, safeName(gameName), game.PlaceId, os.date("%Y%m%d_%H%M%S"),
		vehicles and "_vehicles" or "")
	State.out = out
	if not X.writefile then error("this executor has no writefile", 0) end
	FS.folder(out)
	local notes = {}

	-- 1) wait until loading settles
	setPhase("wait")
	if CFG.WaitForLoad then
		if not game:IsLoaded() then subLbl.Text = "game:IsLoaded() is false"; game.Loaded:Wait() end
		local quiet, t0, last = 0, os.clock(), os.clock()
		while quiet < CFG.SettleSeconds do
			task.wait(0.1)
			if State.cancel then error("cancelled", 0) end
			local now = os.clock()
			if Load.busy() then quiet = 0 else quiet += now - last end
			last = now
			State.phaseFrac = quiet / CFG.SettleSeconds
			subLbl.Text = format("still loading: +%d inst/s, %d assets queued (quiet %.1f/%ds)", Load.rate, Load.queue, quiet, CFG.SettleSeconds)
			if now - t0 > CFG.MaxWait then
				insert(notes, format("gave up waiting after %ds: game was still loading (%.0f inst/s, %d assets queued)",
					CFG.MaxWait, Load.rate, Load.queue))
				break
			end
		end
	end
	Load.snapshotAt, Load.sinceSnapshot = Load.net, 0

	-- 2) scan: referents, tree.txt, script list. Runs again after the explore pause so the map save sees what streamed in.
	local roots, refs, refN, scripts
	-- Roblox's own engine scripts (CorePackages, CoreGui, RobloxReplicatedStorage) show up in getloadedmodules because
	-- core scripts require them; they aren't the game's and the lifter can't read their bytecode, so leave them out.
	local coreRoots = {}
	for _, n in ipairs({ "CorePackages", "CoreGui", "RobloxReplicatedStorage" }) do
		local ok, svc = pcall(game.FindService, game, n)
		if ok and svc then insert(coreRoots, svc) end
	end
	local function isCore(s)
		for _, root in ipairs(coreRoots) do
			local ok, under = pcall(s.IsDescendantOf, s, root)
			if ok and under then return true end
		end
		-- fallback for when FindService won't hand the core service over
		local ok, full = pcall(s.GetFullName, s)
		if ok and type(full) == "string" then
			local top = full:match("^[^%.]+")
			return top == "CorePackages" or top == "CoreGui" or top == "RobloxReplicatedStorage"
		end
		return false
	end
	local function doScan()
		roots = gatherRoots()
		refs, refN, scripts = {}, 0, {}
		local scriptSeen = {}
		State.instTotal, State.instDone = 0, 0
		local tree = FS.stream(out .. "/tree.txt")
		local function scan(node, depth)
			step()
			local isFake = type(node) == "table"
			if not isFake then
				if CFG.SkipClasses[node.ClassName] or node == gui then return end
				refN += 1
				refs[node] = "RBX" .. refN
				if isClientScript(node) and not scriptSeen[node] then scriptSeen[node] = true; insert(scripts, node) end
			end
			State.instTotal += 1
			tree.w(string.rep("  ", depth) .. (isFake and node.name or node.Name) .. "  [" .. (isFake and node.class or node.ClassName) .. "]\n")
			for _, c in ipairs(childrenOf(node)) do scan(c, depth + 1) end
			State.phaseFrac = math.min(0.95, State.instTotal / 50000)
			subLbl.Text = State.instTotal .. " instances found"
		end
		for _, r in ipairs(roots) do scan(r, 0) end
		tree.close()
		-- running / loaded scripts that live outside the dumped roots (not in vehicles mode: only the cars' own scripts)
		for _, fn in ipairs(vehicles and {} or { X.getloadedmodules, X.getrunningscripts }) do
			if fn then
				local ok, list = pcall(fn)
				if ok and type(list) == "table" then
					for _, s in ipairs(list) do
						if typeof(s) == "Instance" and not scriptSeen[s] and isClientScript(s) and not isCore(s) then
							scriptSeen[s] = true
							insert(scripts, s)
						end
					end
				end
			end
		end
	end
	if vehicles then
		setPhase("vscan", "looking for driver seats")
		State.vehicles = Veh.find(step)
		if #State.vehicles == 0 then
			error("no vehicles found (no VehicleSeat / DriveSeat in " .. concat(CFG.VehicleSearch, ", ") .. "): get closer so they stream in", 0)
		end
		subLbl.Text = #State.vehicles .. " vehicles found"
	else
		setPhase("scan", "walking the tree")
	end
	doScan()
	local streaming = game:GetService("Workspace").StreamingEnabled

	-- 3) scripts. decompileScripts only takes the ones an earlier pass hasn't done, so the second pass after exploring
	-- costs only what newly streamed in.
	local sources, scriptLog, used = {}, {}, {}
	local allScripts, allUnique = 0, 0
	local function filePath(s)
		local rel, cur = {}, s
		while cur and cur ~= game do insert(rel, 1, safeName(cur.Name)); cur = cur.Parent end
		if not cur then insert(rel, 1, "_nil") end
		local path = concat(rel, "/")
		local p2, n = path, 1
		while used[p2] do n += 1; p2 = path .. "_" .. n end
		used[p2] = true
		return p2
	end
	local function saveGroup(g, src, how)
		local first = g.list[1]
		local firstPath = filePath(first)
		local copies = #g.list > 1 and format("-- %d copies in the game (see _index.txt)\n", #g.list) or ""
		FS.write(out .. "/scripts/" .. firstPath .. ".lua",
			format("-- %s\n-- %s | decompiler: %s\n%s\n", fullName(first), first.ClassName, how, copies) .. src)
		for i, s in ipairs(g.list) do
			sources[s] = src
			if i == 1 then
				insert(scriptLog, format("%-8s %-12s %s", how, s.ClassName, fullName(s)))
			else
				if CFG.WriteClones then
					FS.write(out .. "/scripts/" .. filePath(s) .. ".lua", format("-- %s\n-- copy of %s\n\n", fullName(s), firstPath) .. src)
				end
				insert(scriptLog, format("%-8s %-12s %s  = %s", "copy", s.ClassName, fullName(s), firstPath))
			end
			if i % 200 == 0 then task.wait() end
		end
	end
	local function decompileScripts(list, phase)
		local todo = {}
		for _, s in ipairs(list) do if sources[s] == nil then insert(todo, s) end end
		-- group copies first: games clone the same script into every model, so 40k scripts are often a few hundred unique ones
		setPhase(phase, "grouping " .. #todo .. " scripts by bytecode")
		local groups, order = {}, {}
		for i, s in ipairs(todo) do
			step()
			local key, bc = Dec.key(s)
			key = key or s
			local g = groups[key]
			if not g then
				g = { list = {}, bytecode = bc }
				groups[key] = g
				insert(order, g)
			end
			insert(g.list, s)
			if i % 250 == 0 then
				State.phaseFrac = 0.05 * i / #todo
				subLbl.Text = format("grouping %d / %d  (%d unique)", i, #todo, #order)
			end
		end
		groups = nil
		local base = allUnique
		allScripts += #todo
		allUnique += #order
		State.scriptTotal, State.clones, State.scriptDone = allUnique, allScripts - allUnique, base

		-- several decompiles in flight at once: web-backed executor decompilers spend most of their time waiting
		local nextIdx, doneN, alive = 0, 0, 0
		local tStart = os.clock()
		local function worker()
			while not State.cancel do
				nextIdx += 1
				local g = order[nextIdx]
				if not g then return end
				local ok, src, how = pcall(Dec.run, g.list[1], g.bytecode)
				if not ok then src, how = "-- decompile crashed: " .. tostring(src), "failed"; Dec.failed += 1 end
				g.bytecode = nil
				saveGroup(g, src, how)
				doneN += 1
				State.scriptDone = base + doneN
				State.phaseFrac = 0.05 + 0.95 * doneN / math.max(1, #order)
			end
		end
		local workers = math.clamp(math.floor(CFG.DecompileWorkers or 1), 1, 32)
		for _ = 1, workers do
			alive += 1
			task.spawn(function()
				local ok, e = pcall(worker)
				if not ok then warn("[Scrdsx Dumper] decompile worker: " .. tostring(e)) end
				alive -= 1
			end)
		end
		while alive > 0 do
			task.wait(0.2)
			if State.cancel then error("cancelled", 0) end
			local el = os.clock() - tStart
			local eta = doneN > 0 and (el / doneN) * (#order - doneN) or nil
			subLbl.Text = format("%d / %d unique (%d copies skipped)%s", doneN, #order, #todo - #order,
				eta and format("  ~%s left", eta >= 60 and format("%dm%02ds", eta // 60, eta % 60) or format("%ds", eta)) or "")
		end
		FS.write(out .. "/scripts/_index.txt", format("-- %d scripts, %d unique, %d copies\n", allScripts, allUnique, allScripts - allUnique)
			.. concat(scriptLog, "\n"))
	end
	local wantScripts = CFG.DumpScripts and (not vehicles or CFG.VehicleScripts)
	if wantScripts then decompileScripts(scripts, "scripts") end

	-- 3b) explore pause: scripts are on disk, now you drive around so the map streams in, then press Continue
	local explored = false
	if CFG.PauseBeforeMap and CFG.SaveRbxlx and not vehicles then
		explored = true
		setPhase("explore", "drive around the map, then press Continue to map")
		if streaming and CFG.KeepStreamedOut then Keep.start() end
		local snap = Load.net
		State.waiting = true
		startBtn.Text, copyBtn.Text = "Continue to map", "Cancel"
		note("scripts saved. explore the map, then press Continue to map", C.accent)
		while State.waiting do
			task.wait(0.25)
			if State.cancel then error("cancelled", 0) end
			subLbl.Text = format("+%s instances since the scripts%s", kfmt(math.max(0, Load.net - snap)),
				Keep.on and format("  |  %s streamed-out pieces kept", kfmt(Keep.n)) or "")
		end
		startBtn.Text, copyBtn.Text = "Cancel", "Copy path"
		note("")
		Keep.stop() -- stop collecting so the scan and the write below see the same set
		setPhase("rescan", "walking the tree again")
		doScan()
		Load.snapshotAt, Load.sinceSnapshot = Load.net, 0
		if CFG.DumpScripts then decompileScripts(scripts, "newscripts") end
	end
	if streaming and vehicles then
		insert(notes, "StreamingEnabled is on: only vehicles streamed in near you (and templates in ReplicatedStorage) were found")
	elseif streaming then
		if explored and Keep.n > 0 then
			insert(notes, format("StreamingEnabled: %d streamed-out pieces were kept and put back under their old parent (or _StreamedOut)", Keep.n))
		elseif not explored then
			insert(notes, "StreamingEnabled is on: only parts streamed in around you were saved; walk around and dump again for more")
		end
	end

	-- 4) rbxlx (vehicles mode: vehicles.rbxlx with all of them + vehicles/<name>.rbxmx per vehicle for Insert from File)
	if CFG.SaveRbxlx or vehicles then
		setPhase(vehicles and "vwrite" or "rbxlx", "downloading API dump")
		local ok, err = Ser.loadApi()
		-- vehicles mode: every part's CFrame is read in ONE frame up front (see Veh.snapshot), velocities are written as
		-- zero, and with VehicleLayout the cars are moved onto a baseplate in a grid (see Veh.layout)
		local cfSnap
		if vehicles then
			cfSnap = Veh.snapshot(State.vehicles)
			if CFG.VehicleLayout then
				local plateCf, plateSize = Veh.layout(State.vehicles, cfSnap)
				if State.plateNode then
					State.plateNode.props = {
						{ { name = "CFrame", type = "CoordinateFrame" }, plateCf }, { { name = "size", type = "Vector3" }, plateSize },
						{ { name = "Anchored", type = "bool" }, true }, { { name = "Locked", type = "bool" }, true },
						{ { name = "Color3uint8", type = "Color3uint8" }, Color3.fromRGB(91, 93, 105) },
						{ { name = "Material", cat = "Enum" }, Enum.Material.Concrete } }
				end
				insert(notes, "vehicles moved out of their in-game spots onto a baseplate grid (VehicleLayout = false keeps them where they were)")
			end
		end
		if not ok then
			insert(notes, "rbxlx skipped: " .. err)
		else
			local HEAD_XML = '<roblox xmlns:xmime="http://www.w3.org/2005/05/xmlmime" version="4">\n'
			local f = FS.stream(out .. (vehicles and "/vehicles.rbxlx" or "/place.rbxlx"))
			f.w(HEAD_XML)
			local fakeRef = 0
			-- extra props a fake node carries (the vehicles baseplate): { { name, type/cat }, value } pairs
			local function fakeProps(node)
				local t = {}
				for _, pv in ipairs(node.props or {}) do t[#t + 1] = Ser.encode(pv[1], pv[2], refs) or "" end
				return concat(t)
			end
			local writeTotal = vehicles and State.instTotal * 2 or State.instTotal -- vehicles are written twice
			local function writeNode(node, parentCls)
				step()
				if type(node) ~= "table" and not Ser.parentOk(node.ClassName, parentCls) then
					Ser.misplaced[node.ClassName] = (Ser.misplaced[node.ClassName] or 0) + 1
					return
				end
				if type(node) == "table" then
					fakeRef += 1
					f.w('<Item class="' .. node.class .. '" referent="RBXF' .. fakeRef .. '"><Properties>'
						.. tag("string", "Name", esc(node.name)) .. fakeProps(node) .. "</Properties>\n")
				else
					local cls = node.ClassName
					if CFG.SkipClasses[cls] or node == gui then return end
					local ref = refs[node]
					if not ref then refN += 1; ref = "RBX" .. refN; refs[node] = ref end
					local parts = { '<Item class="', cls, '" referent="', ref, '"><Properties>' }
					for _, prop in ipairs(Ser.propsFor(cls)) do
						local x
						if prop.name == "Source" and sources[node] then
							x = tag("ProtectedString", "Source", esc(sources[node]))
						elseif prop.name == "Source" then
							x = tag("ProtectedString", "Source", isClientScript(node) and "" or "-- server script: source never reaches the client")
						else
							local okr, v
							local snap = cfSnap and cfSnap[node]
							if snap and prop.name == "CFrame" then
								okr, v = true, snap
							elseif cfSnap and (prop.name == "Velocity" or prop.name == "RotVelocity") and cfSnap[node] then
								okr, v = true, Vector3.zero
							else
								okr, v = Ser.read(node, prop)
							end
							if okr then x = Ser.encode(prop, v, refs) end
						end
						if x then parts[#parts + 1] = x; Ser.propsWritten += 1 end
					end
					parts[#parts + 1] = "</Properties>\n"
					f.w(concat(parts))
				end
				local myCls = type(node) == "table" and node.class or node.ClassName
				for _, c in ipairs(childrenOf(node)) do writeNode(c, myCls) end
				f.w("</Item>\n")
				State.instDone += 1
				State.phaseFrac = State.instDone / math.max(1, writeTotal)
				subLbl.Text = format("%d / %d instances", math.min(State.instDone, State.instTotal), State.instTotal)
			end
			for _, r in ipairs(roots) do writeNode(r, nil) end
			f.w("</roblox>\n")
			f.close()
			if vehicles then
				local names, list = {}, { format("-- %d vehicles  (file  |  path  |  driver seat  |  parts  |  owner)", #State.vehicles), "" }
				for _, v in ipairs(State.vehicles) do
					local base = safeName(v.model.Name)
					local file, n = base, 1
					while names[file:lower()] do n += 1; file = base .. "_" .. n end
					names[file:lower()] = true
					f = FS.stream(out .. "/vehicles/" .. file .. ".rbxmx")
					f.w(HEAD_XML)
					writeNode(v.model, "Workspace")
					f.w("</roblox>\n")
					f.close()
					local owner = Veh.owner(v)
					insert(list, format("%-28s %s  |  %s  |  %d parts%s", file .. ".rbxmx", fullName(v.model), v.seat.Name, v.parts,
						owner and ("  |  " .. owner) or ""))
				end
				FS.write(out .. "/vehicles.txt", concat(list, "\n"))
			end
			local sk = {}
			for t, n in pairs(Ser.skippedTypes) do insert(sk, t .. " x" .. n) end
			if #sk > 0 then insert(notes, "property types not written: " .. concat(sk, ", ")) end
			local mp = {}
			for c, n in pairs(Ser.misplaced) do insert(mp, c .. " x" .. n) end
			if #mp > 0 then insert(notes, "left out where Studio won't load them (wrong parent): " .. concat(mp, ", ")) end
		end
	end

	-- 5) remotes + info
	setPhase("extra", "remotes")
	Spy.scan(game)
	local rl, list = {}, {}
	for r, s in pairs(Spy.remotes) do insert(list, s) end
	table.sort(list, function(a, b) return fullName(a.inst) < fullName(b.inst) end)
	for _, s in ipairs(list) do
		local conns = ""
		if X.getconnections and s.class ~= "RemoteFunction" then
			local ok, c = pcall(X.getconnections, s.inst.OnClientEvent)
			if ok and type(c) == "table" then conns = " | client listeners: " .. #c end
		end
		insert(rl, format("%s  [%s]  out %d / in %d%s", pathCode(s.inst), s.class, s.out, s.inc, conns))
		if s.lastOut then insert(rl, "    last out: " .. s.lastOut) end
		if s.lastIn then insert(rl, "    last in:  (" .. s.lastIn .. ")") end
		local callers = {}
		for c in pairs(s.callers) do insert(callers, c) end
		if #callers > 0 then insert(rl, "    fired by: " .. concat(callers, ", ")) end
	end
	FS.write(out .. "/remotes.txt", format("-- %d remotes (captured %d out / %d in while the spy was on)\n\n", #list, Spy.outN, Spy.inN)
		.. concat(rl, "\n"))
	-- replay file: every distinct last outgoing call as a runnable line
	local replay = { "-- last captured outgoing call per remote; run a line to fire it again", "" }
	for _, s in ipairs(list) do if s.lastOut then insert(replay, s.lastOut) end end
	FS.write(out .. "/remote_replay.lua", concat(replay, "\n"))
	if #Spy.lines > 0 then FS.write(out .. "/remote_log.txt", concat(Spy.lines)) end

	local exec = "unknown"
	if X.identifyexecutor then pcall(function() exec = concat({ X.identifyexecutor() }, " ") end) end
	State.t1 = os.clock()
	local info = {
		"Scrdsx Dumper",
		"game:       " .. gameName,
		"PlaceId:    " .. game.PlaceId, "GameId:     " .. game.GameId, "PlaceVer:   " .. game.PlaceVersion,
		"JobId:      " .. game.JobId, "date:       " .. os.date("%Y-%m-%d %H:%M:%S"), "executor:   " .. exec,
		"streaming:  " .. tostring(game:GetService("Workspace").StreamingEnabled), "",
		"instances:  " .. State.instTotal .. (vehicles and ("  (" .. #State.vehicles .. " vehicles, see vehicles.txt)") or ""), "scripts:    " .. (CFG.DumpScripts and allScripts or #scripts) .. format(" (%d unique, %d copies | executor %d, lifter %d, failed %d)",
			State.scriptTotal, State.clones or 0, Dec.exec, Dec.lifted, Dec.failed),
		"remotes:    " .. #list, "properties: " .. Ser.propsWritten, format("time:       %.1fs", State.t1 - State.t0), "",
		"executor functions present:",
	}
	for k, v in pairs(X) do insert(info, format("  %-18s %s", k, v and "yes" or "no")) end
	if #notes > 0 then insert(info, ""); insert(info, "notes:"); for _, n in ipairs(notes) do insert(info, "  - " .. n) end end
	FS.write(out .. "/info.txt", concat(info, "\n"))
	return notes
end

----------------------------------------------------------------------------------------------------
-- HUD refresh + buttons
----------------------------------------------------------------------------------------------------
local shownPct = 0
track(RunService.RenderStepped:Connect(function(dt)
	local target = State.phase and overall() or 0
	shownPct += (target - shownPct) * math.min(1, dt * 10)
	barFill.Size = UDim2.new(shownPct, 0, 1, 0)
	phaseFill.Size = UDim2.new(math.clamp(State.phaseFrac or 0, 0, 1), 0, 1, 0)
	pctLbl.Text = math.floor(target * 100 + 0.5) .. "%"

	paintSteps(State.phase)
	paintButtons()

	statLbls.inst.set(State.instTotal == 0 and "-" or State.instDone == 0 and kfmt(State.instTotal)
		or (kfmt(State.instDone) .. " / " .. kfmt(State.instTotal)))
	statLbls.saved.set(fmtBytes(FS.written))
	local copies = State.clones or 0
	statLbls.scripts.set(State.scriptTotal == 0 and "-" or format("%s / %s%s", kfmt(State.scriptDone), kfmt(State.scriptTotal),
		copies > 0 and ("  · " .. kfmt(State.scriptTotal + copies) .. " total") or ""))
	statLbls.remotes.set(format("%d  (%s out, %s in)", Spy.count, kfmt(Spy.outN), kfmt(Spy.inN)))
	local dec = {}
	if Dec.exec > 0 then insert(dec, "exec " .. kfmt(Dec.exec)) end
	if Dec.lifted > 0 then insert(dec, "lift " .. kfmt(Dec.lifted)) end
	if Dec.failed > 0 then insert(dec, "fail " .. kfmt(Dec.failed)) end
	statLbls.decomp.set(#dec > 0 and concat(dec, " · ") or "-", Dec.failed > 0 and C.warn or nil)
	statLbls.props.set(Ser.propsWritten > 0 and kfmt(Ser.propsWritten) or "-")
	local t0 = State.t0
	local el = t0 and (State.t1 or os.clock()) - t0
	statLbls.time.set(not el and "-" or el >= 60 and format("%dm %02ds", math.floor(el / 60), math.floor(el % 60)) or format("%.1fs", el))

	if Load.sinceSnapshot and Load.sinceSnapshot > 25 then
		statLbls.load.set(format("+%s since scan", kfmt(Load.sinceSnapshot)), C.warn)
	elseif Load.busy() then
		statLbls.load.set(format("+%d/s · %d queued", math.floor(Load.rate), Load.queue), C.warn)
	else
		statLbls.load.set("settled", C.good)
	end
end))

local function start(mode)
	if State.waiting then State.waiting = false return end -- "Continue to map"
	if State.running then State.cancel = true return end
	mode = mode or (CFG.VehiclesOnly and "vehicles" or "full")
	task.spawn(function()
		note("")
		pctLbl.TextColor3, barFill.BackgroundColor3 = C.accent, C.accent
		local ok, res = xpcall(runDump, function(e) return tostring(e) .. "\n" .. debug.traceback() end, mode)
		State.running, State.waiting = false, false
		Keep.clear()
		copyBtn.Text = "Copy path"
		startBtn.Text = "Dump again"
		vehBtn.Text = "Dump vehicles"
		if ok then
			State.phase, State.phaseFrac = "done", 1
			phaseLbl.Text = "Done"
			subLbl.Text = State.out:match("[^/]+$") or State.out
			pctLbl.TextColor3 = C.good
			barFill.BackgroundColor3 = C.good
			note(#res > 0 and res[1] or "saved to workspace/" .. State.out, #res > 0 and C.warn or C.good)
		else
			local msg = tostring(res):match("^[^\n]*")
			phaseLbl.Text = msg == "cancelled" and "Cancelled" or "Failed"
			note(msg, msg == "cancelled" and C.muted or C.bad)
			if msg ~= "cancelled" then warn("[Scrdsx Dumper] " .. tostring(res)) end
		end
		task.delay(0.1, function()
			pctLbl.TextColor3 = C.accent
			barFill.BackgroundColor3 = ok and C.good or C.accent
		end)
	end)
end

track(startBtn.MouseButton1Click:Connect(function() start() end))
track(vehBtn.MouseButton1Click:Connect(function()
	if State.running then return end -- Start / Cancel owns a running dump
	vehBtn.Text = "Vehicles..."
	start("vehicles")
end))
track(spyBtn.MouseButton1Click:Connect(function() Spy.setOn(not Spy.on) end))
track(copyBtn.MouseButton1Click:Connect(function()
	if State.waiting then State.cancel = true return end -- it reads "Cancel" during the explore pause
	local p = State.out or CFG.Folder
	if X.setclipboard then pcall(X.setclipboard, p); note("copied: " .. p, C.good) else note(p) end
end))

-- live remote log flush while no dump is running
task.spawn(function()
	local flushed = 0
	while RT.alive do
		task.wait(3)
		if X.appendfile and #Spy.lines > flushed then
			FS.folder(CFG.Folder)
			pcall(X.appendfile, CFG.Folder .. "/remote_log_live.txt", concat(Spy.lines, "", flushed + 1, #Spy.lines))
			flushed = #Spy.lines
		end
		if #Spy.lines > 20000 then table.move(Spy.lines, #Spy.lines - 4999, #Spy.lines, 1, Spy.lines); for i = #Spy.lines, 5001, -1 do Spy.lines[i] = nil end; flushed = math.min(flushed, 5000) end
	end
end)

function RT.Destroy()
	RT.alive = false
	State.cancel = true
	Keep.clear()
	Spy.on = false -- the namecall hook stays installed (can't be removed safely) but goes inert
	for _, c in ipairs(RT.conns) do pcall(function() c:Disconnect() end) end
	pcall(function() gui:Destroy() end)
end
track(closeBtn.MouseButton1Click:Connect(RT.Destroy))

do
	local name = "place " .. game.PlaceId
	task.spawn(function()
		pcall(function() name = game:GetService("MarketplaceService"):GetProductInfo(game.PlaceId).Name end)
		placeLbl.Text = name
	end)
end
if not X.writefile then note("no writefile in this executor: nothing can be saved", C.bad) end
if CFG.CaptureRemotes then Spy.setOn(true) end
if CFG.AutoStart then start() end

-- reachable from other scripts / the console
RT.Lifter, RT.Decompile, RT.Start, RT.Spy, RT.Config, RT.Vehicles = Lifter, Dec.run, start, Spy, CFG, Veh
return RT
