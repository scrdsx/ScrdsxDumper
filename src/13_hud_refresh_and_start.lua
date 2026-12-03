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
