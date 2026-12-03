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

local W, H = 440, 236
local main = make("Frame", { Parent = gui, Size = UDim2.fromOffset(W, H), Position = UDim2.new(0, 24, 0.5, -H / 2),
	BackgroundColor3 = C.bg, BorderSizePixel = 0 }, { corner(10), make("UIStroke", { Color = C.line, Thickness = 1 }) })
local header = make("Frame", { Parent = main, Size = UDim2.new(1, 0, 0, 34), BackgroundTransparency = 1 })
make("Frame", { Parent = main, Size = UDim2.new(0, 3, 0, 16), Position = UDim2.fromOffset(12, 9), BackgroundColor3 = C.accent,
	BorderSizePixel = 0 }, { corner(2) })
label({ Parent = header, Text = "SCRDSX DUMPER", Font = Enum.Font.GothamBold, TextSize = 13, Position = UDim2.fromOffset(22, 0),
	Size = UDim2.new(0, 140, 1, 0) })
local placeLbl = label({ Parent = header, Text = "", TextColor3 = C.muted, TextSize = 11, Position = UDim2.fromOffset(140, 0),
	Size = UDim2.new(1, -210, 1, 0), TextXAlignment = Enum.TextXAlignment.Right, TextTruncate = Enum.TextTruncate.AtEnd })
local function headerBtn(txt, x)
	return make("TextButton", { Parent = header, Text = txt, Font = Enum.Font.GothamBold, TextSize = 14, TextColor3 = C.muted,
		BackgroundTransparency = 1, Size = UDim2.fromOffset(26, 34), Position = UDim2.new(1, x, 0, 0), AutoButtonColor = false })
end
local minBtn = headerBtn("–", -58)
local closeBtn = headerBtn("×", -32)

local body = make("Frame", { Parent = main, Size = UDim2.new(1, -24, 1, -42), Position = UDim2.fromOffset(12, 36), BackgroundTransparency = 1 })
local phaseLbl = label({ Parent = body, Text = "Idle", TextSize = 13, Size = UDim2.new(1, -80, 0, 18) })
local subLbl = label({ Parent = body, Text = "press Start to dump", TextColor3 = C.muted, TextSize = 11, Position = UDim2.fromOffset(0, 18),
	Size = UDim2.new(1, -80, 0, 14), TextTruncate = Enum.TextTruncate.AtEnd })
local pctLbl = label({ Parent = body, Text = "0%", Font = Enum.Font.GothamBold, TextSize = 26, Size = UDim2.new(0, 80, 0, 32),
	Position = UDim2.new(1, -80, 0, 0), TextXAlignment = Enum.TextXAlignment.Right, TextColor3 = C.accent })
local barBg = make("Frame", { Parent = body, Size = UDim2.new(1, 0, 0, 8), Position = UDim2.fromOffset(0, 40), BackgroundColor3 = C.panel,
	BorderSizePixel = 0 }, { corner(4) })
local barFill = make("Frame", { Parent = barBg, Size = UDim2.new(0, 0, 1, 0), BackgroundColor3 = C.accent, BorderSizePixel = 0 }, { corner(4) })
local phaseBar = make("Frame", { Parent = body, Size = UDim2.new(1, 0, 0, 2), Position = UDim2.fromOffset(0, 51), BackgroundColor3 = C.panel,
	BorderSizePixel = 0 })
local phaseFill = make("Frame", { Parent = phaseBar, Size = UDim2.new(0, 0, 1, 0), BackgroundColor3 = C.muted, BorderSizePixel = 0 })

local stats = make("Frame", { Parent = body, Size = UDim2.new(1, 0, 0, 84), Position = UDim2.fromOffset(0, 60), BackgroundColor3 = C.panel,
	BorderSizePixel = 0 }, { corner(6) })
local statLbls = {}
-- one rich-text label per stat (title + value in the same label), so a bigger text size can never overlap them
local function statRow(key, title, col, row)
	local half = (W - 24) / 2
	local l = label({ Parent = stats, Text = "", RichText = true, TextSize = 11, Position = UDim2.fromOffset(col == 1 and 10 or half + 4, 6 + row * 19),
		Size = UDim2.fromOffset(half - 14, 16), TextTruncate = Enum.TextTruncate.AtEnd })
	statLbls[key] = { set = function(value, color)
		l.Text = '<font color="#8A90A0">' .. title .. "</font>  " .. value
		l.TextColor3 = color or C.text
	end }
	statLbls[key].set("-")
end
statRow("inst", "Instances", 1, 0) statRow("saved", "Saved", 2, 0)
statRow("scripts", "Scripts", 1, 1) statRow("remotes", "Remotes", 2, 1)
statRow("load", "Loading", 1, 2) statRow("time", "Elapsed", 2, 2)
statRow("decomp", "Decomp", 1, 3) statRow("props", "Props", 2, 3)

local function button(txt, x, w)
	local b = make("TextButton", { Parent = body, Text = txt, Font = Enum.Font.GothamMedium, TextSize = 12, TextColor3 = C.text,
		BackgroundColor3 = C.panel, Size = UDim2.fromOffset(w, 26), Position = UDim2.fromOffset(x, 152), AutoButtonColor = false,
		BorderSizePixel = 0 }, { corner(6), make("UIStroke", { Color = C.line, ApplyStrokeMode = Enum.ApplyStrokeMode.Border }) })
	track(b.MouseEnter:Connect(function() b.BackgroundColor3 = C.line end))
	track(b.MouseLeave:Connect(function() b.BackgroundColor3 = C.panel end))
	return b
end
local bw = math.floor((W - 24 - 12) / 3)
local startBtn = button("Start dump", 0, bw)
local spyBtn = button("Remote spy: off", bw + 6, bw)
local copyBtn = button("Copy path", (bw + 6) * 2, bw)
local noteLbl = label({ Parent = body, Text = "", TextColor3 = C.muted, TextSize = 10, Position = UDim2.fromOffset(0, 182),
	Size = UDim2.new(1, 0, 0, 14), TextTruncate = Enum.TextTruncate.AtEnd })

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
		main.Size = UDim2.fromOffset(W, collapsed and 34 or H)
	end))
	track(UIS.InputBegan:Connect(function(i, gp)
		if not gp and i.KeyCode == CFG.ToggleKey then main.Visible = not main.Visible end
	end))
end

local function note(s, color)
	noteLbl.Text = s
	noteLbl.TextColor3 = color or C.muted
end

