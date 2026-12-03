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

