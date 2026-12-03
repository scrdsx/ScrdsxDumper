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
