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

