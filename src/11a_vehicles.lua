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
