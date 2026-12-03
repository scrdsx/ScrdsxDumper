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

