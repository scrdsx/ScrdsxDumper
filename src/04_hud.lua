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

