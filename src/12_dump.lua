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

