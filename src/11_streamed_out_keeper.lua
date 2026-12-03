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

