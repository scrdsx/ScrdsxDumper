----------------------------------------------------------------------------------------------------
-- Luau bytecode lifter (fallback "decompiler": register-level pseudo source with names, constants, calls)
----------------------------------------------------------------------------------------------------
local Lifter = {}
do
	local OPS = { [0] = "NOP", "BREAK", "LOADNIL", "LOADB", "LOADN", "LOADK", "MOVE", "GETGLOBAL", "SETGLOBAL", "GETUPVAL",
		"SETUPVAL", "CLOSEUPVALS", "GETIMPORT", "GETTABLE", "SETTABLE", "GETTABLEKS", "SETTABLEKS", "GETTABLEN", "SETTABLEN",
		"NEWCLOSURE", "NAMECALL", "CALL", "RETURN", "JUMP", "JUMPBACK", "JUMPIF", "JUMPIFNOT", "JUMPIFEQ", "JUMPIFLE",
		"JUMPIFLT", "JUMPIFNOTEQ", "JUMPIFNOTLE", "JUMPIFNOTLT", "ADD", "SUB", "MUL", "DIV", "MOD", "POW", "ADDK", "SUBK",
		"MULK", "DIVK", "MODK", "POWK", "AND", "OR", "ANDK", "ORK", "CONCAT", "NOT", "MINUS", "LENGTH", "NEWTABLE",
		"DUPTABLE", "SETLIST", "FORNPREP", "FORNLOOP", "FORGLOOP", "FORGPREP_INEXT", "FASTCALL3", "FORGPREP_NEXT",
		"NATIVECALL", "GETVARARGS", "DUPCLOSURE", "PREPVARARGS", "LOADKX", "JUMPX", "FASTCALL", "COVERAGE", "CAPTURE",
		"SUBRK", "DIVRK", "FASTCALL1", "FASTCALL2", "FASTCALL2K", "FORGPREP", "JUMPXEQKNIL", "JUMPXEQKB", "JUMPXEQKN",
		"JUMPXEQKS", "IDIV", "IDIVK",
		-- v9+ userdata atoms, v10 classes, v11 CALLFB/CMPPROTO, v14 FASTPCALL, v100 (WIP) classes
		"GETUDATAKS", "SETUDATAKS", "NAMECALLUDATA", "NEWCLASSMEMBER", "CALLFB", "CMPPROTO", "FASTPCALL", "NEWCLASS",
		"CONSTRUCT", "FINCONSTRUCT", "GETPRIVATEFIELD", "SETPRIVATEFIELD" }
	local MAXOP = 94
	local MAX_VERSION = 14 -- luau-lang/luau Common/include/Luau/Bytecode.h LBC_VERSION_MAX (100 = WIP classes, also read)
	local HAS_AUX = {}
	for _, n in ipairs({ "GETGLOBAL", "SETGLOBAL", "GETIMPORT", "GETTABLEKS", "SETTABLEKS", "NAMECALL", "JUMPIFEQ", "JUMPIFLE",
		"JUMPIFLT", "JUMPIFNOTEQ", "JUMPIFNOTLE", "JUMPIFNOTLT", "NEWTABLE", "SETLIST", "FORGLOOP", "LOADKX", "FASTCALL2",
		"FASTCALL2K", "FASTCALL3", "JUMPXEQKNIL", "JUMPXEQKB", "JUMPXEQKN", "JUMPXEQKS", "GETUDATAKS", "SETUDATAKS",
		"NAMECALLUDATA", "NEWCLASSMEMBER", "CALLFB", "CMPPROTO", "NEWCLASS", "CONSTRUCT", "GETPRIVATEFIELD",
		"SETPRIVATEFIELD" }) do HAS_AUX[n] = true end
	local ARITH = { ADD = "+", SUB = "-", MUL = "*", DIV = "/", MOD = "%", POW = "^", IDIV = "//" }
	local ARITHK = { ADDK = "+", SUBK = "-", MULK = "*", DIVK = "/", MODK = "%", POWK = "^", IDIVK = "//" }
	local CMP = { JUMPIFEQ = "==", JUMPIFLE = "<=", JUMPIFLT = "<", JUMPIFNOTEQ = "~=", JUMPIFNOTLE = ">", JUMPIFNOTLT = ">=" }
	-- NOTLE/NOTLT are rendered as their negation: not (a <= b) -> a > b (true for numbers; noted in the header)

	local function reader(s)
		local pos = 1
		local r = {}
		function r.u8()
			local b = string.byte(s, pos)
			if not b then error("unexpected end of bytecode", 0) end
			pos += 1
			return b
		end
		function r.varint()
			local result, shift = 0, 0
			repeat
				local b = r.u8()
				result = bor(result, lshift(band(b, 0x7f), shift))
				shift += 7
			until b < 128
			return result
		end
		local function un(f) local v; v, pos = string.unpack(f, s, pos) return v end
		function r.u32() return un("<I4") end
		function r.i32() return un("<i4") end
		function r.f64() return un("<d") end
		function r.f32() return un("<f") end
		function r.skip(n) pos += n end
		function r.tell() return pos end
		function r.seek(p) pos = p end
		function r.bytes(n)
			if pos + n - 1 > #s then error("unexpected end of bytecode", 0) end
			local v = string.sub(s, pos, pos + n - 1)
			pos += n
			return v
		end
		return r
	end

	function Lifter.parse(s)
		local r = reader(s)
		local version = r.u8()
		if version == 0 then error("bytecode holds a compile error: " .. s:sub(2, 200), 0) end
		if (version < 3 or version > MAX_VERSION) and version ~= 100 then error("unsupported Luau bytecode version " .. version, 0) end
		local typesVersion = version >= 4 and r.u8() or 0
		local strings = {}
		for i = 1, r.varint() do strings[i] = r.bytes(r.varint()) end
		local function str(idx) return idx > 0 and strings[idx] or nil end
		if typesVersion == 3 then
			local idx = r.u8()
			while idx ~= 0 do r.varint(); idx = r.u8() end
		end
		local protos = {}
		for id = 0, r.varint() - 1 do
			local p = { id = id }
			-- v12+: every proto starts with its byte size, so trailing data newer than this reader is skipped exactly
			local protoEnd
			if version >= 12 then
				local size = r.varint()
				protoEnd = r.tell() + size
			end
			p.maxstack, p.numparams, p.nups, p.vararg = r.u8(), r.u8(), r.u8(), r.u8() ~= 0
			if version >= 4 then
				p.flags = r.u8()
				r.skip(r.varint())
			end
			local sizecode = r.varint()
			p.code = table.create(sizecode)
			for j = 1, sizecode do p.code[j] = r.u32() end
			p.k = {}
			for j = 1, r.varint() do
				local t = r.u8()
				local c
				if t == 0 then c = { t = "nil" }
				elseif t == 1 then c = { t = "bool", v = r.u8() ~= 0 }
				elseif t == 2 then c = { t = "num", v = r.f64() }
				elseif t == 3 then c = { t = "str", v = str(r.varint()) }
				elseif t == 4 then c = { t = "import", v = r.u32() }
				elseif t == 5 then
					local keys = {}
					for q = 1, r.varint() do keys[q] = r.varint() end
					c = { t = "table", keys = keys }
				elseif t == 6 then c = { t = "closure", v = r.varint() }
				elseif t == 7 then c = { t = "vector", v = { r.f32(), r.f32(), r.f32(), r.f32() } }
				elseif t == 8 then -- v7: table template with constant values (-1 = no value)
					local keys, vals = {}, {}
					for q = 1, r.varint() do keys[q] = r.varint(); vals[q] = r.i32() end
					c = { t = "table", keys = keys, vals = vals }
				elseif t == 9 then error("integer constants (bytecode v8) aren't supported", 0)
				elseif t == 10 then -- v10 class shape: name, private counts, property + method name constants
					local nameK = r.varint()
					local privFields, privMethods = r.u8(), r.u8()
					local nProps, nMethods = r.varint(), r.varint()
					local members = {}
					for q = 1, nProps + nMethods - privMethods - privFields do members[q] = r.varint() end
					c = { t = "class", name = nameK, members = members }
				elseif t == 11 then c = { t = "vector", v = { r.f64(), r.f64(), r.f64(), r.f64() } } -- v13 double vector
				else error("unknown constant type " .. t .. " in proto " .. id, 0) end
				p.k[j] = c
			end
			p.children = {}
			for j = 1, r.varint() do p.children[j] = r.varint() end
			p.linedefined = r.varint()
			p.name = str(r.varint())
			if r.u8() ~= 0 then
				local gap = r.u8()
				local off, li = 0, table.create(sizecode)
				for j = 1, sizecode do off = (off + r.u8()) % 256; li[j] = off end
				local intervals = sizecode > 0 and rshift(sizecode - 1, gap) + 1 or 0
				local abs, ab = 0, table.create(intervals)
				for j = 1, intervals do abs += r.i32(); ab[j] = abs end
				p.lines = {}
				for j = 0, sizecode - 1 do p.lines[j] = (ab[rshift(j, gap) + 1] or 0) + li[j + 1] end
			end
			if r.u8() ~= 0 then
				p.locvars = {}
				for j = 1, r.varint() do
					p.locvars[j] = { name = str(r.varint()), startpc = r.varint(), endpc = r.varint(), reg = r.u8() }
				end
				p.upnames = {}
				for j = 1, r.varint() do p.upnames[j] = str(r.varint()) end
			end
			if protoEnd then
				r.seek(protoEnd) -- feedback vector (v11) + inline cost (v12) and anything newer
			elseif version >= 11 then
				for _ = 1, r.varint() do r.u8(); r.varint() end -- feedback slots: kind + pc/shape
			end
			protos[id] = p
		end
		return { version = version, typesVersion = typesVersion, protos = protos, main = r.varint(), nprotos = #protos + 1 }
	end

	-- Roblox ships opcodes multiplied by 227 (mod 256); decode with the inverse 203. Pick whichever decoding is valid.
	local DECODERS = {
		{ name = "plain", f = function(op) return op end },
		{ name = "x227", f = function(op) return (op * 203) % 256 end },
	}
	local function badOps(chunk, dec)
		local bad = 0
		for _, p in pairs(chunk.protos) do
			local pc, n = 1, #p.code
			while pc <= n do
				local op = dec(band(p.code[pc], 0xff))
				if op > MAXOP then bad += 1; pc += 1 else pc += HAS_AUX[OPS[op]] and 2 or 1 end
			end
		end
		return bad
	end
	local function pickDecoder(chunk)
		local best, bestBad
		for _, d in ipairs(DECODERS) do
			local b = badOps(chunk, d.f)
			local mainP = chunk.protos[chunk.main]
			if b == 0 and mainP and #mainP.code > 0 and d.f(band(mainP.code[1], 0xff)) == 65 then return d end
			if not best or b < bestBad then best, bestBad = d, b end
		end
		return best
	end

	local function kLit(p, idx)
		local c = p.k[idx + 1]
		if not c then return "K" .. idx end
		local t = c.t
		if t == "nil" then return "nil"
		elseif t == "bool" then return tostring(c.v)
		elseif t == "num" then return numLit(c.v)
		elseif t == "str" then return format("%q", c.v or "")
		elseif t == "import" then
			local id = c.v
			local n = rshift(id, 30)
			local ids = { band(rshift(id, 20), 1023), band(rshift(id, 10), 1023), band(id, 1023) }
			local names = {}
			for i = 1, n do
				local kc = p.k[ids[i] + 1]
				names[i] = kc and kc.v or "?"
			end
			return concat(names, ".")
		elseif t == "table" then
			local keys, filled = {}, false
			for i, kk in ipairs(c.keys) do
				local kc = p.k[kk + 1]
				local key = kc and kc.t == "str" and (isIdent(kc.v) and kc.v or format("[%q]", kc.v)) or "?"
				local vi = c.vals and c.vals[i]
				if vi and vi >= 0 and p.k[vi + 1] and p.k[vi + 1].t ~= "table" then
					keys[i] = key .. " = " .. kLit(p, vi); filled = true
				else keys[i] = key end
			end
			if filled then
				for i, s in ipairs(keys) do if not s:find(" = ", 1, true) then keys[i] = s .. " = nil --[[set below]]" end end
				return "{ " .. concat(keys, ", ") .. " }"
			end
			return "{ --[[" .. concat(keys, ", ") .. "]] }"
		elseif t == "class" then
			local nc = p.k[c.name + 1]
			return "class_shape(" .. format("%q", nc and nc.v or "?") .. ")"
		elseif t == "closure" then return "proto_" .. c.v
		elseif t == "vector" then return format("Vector3.new(%s, %s, %s)", numLit(c.v[1]), numLit(c.v[2]), numLit(c.v[3]))
		end
		return "K" .. idx
	end
	local function kStr(p, idx) local c = p.k[idx + 1]; return c and c.t == "str" and c.v or nil end
	local function field(p, idx)
		local s = kStr(p, idx)
		if s and isIdent(s) then return "." .. s end
		return "[" .. kLit(p, idx) .. "]"
	end

	local function liftProto(chunk, p, dec, out)
		local code = p.code
		local n = #code
		-- register names: debug locals when present, otherwise a1.. for params / r<N>
		local function R(reg, pc)
			if p.locvars then
				for _, lv in ipairs(p.locvars) do
					if lv.reg == reg and pc >= lv.startpc and pc < lv.endpc and lv.name then return lv.name end
				end
			end
			if reg < p.numparams then return "a" .. (reg + 1) end
			return "r" .. reg
		end
		local function U(i) return p.upnames and p.upnames[i + 1] or ("upv" .. i) end
		local function regList(a, count, pc)
			if count < 0 then return R(a, pc) .. ", ..." end
			local t = {}
			for i = 0, count - 1 do t[i + 1] = R(a + i, pc) end
			return concat(t, ", ")
		end

		-- decode once + find jump targets
		local ins, targets = {}, {}
		local pc = 0
		while pc < n do
			local w = code[pc + 1]
			local op = dec(band(w, 0xff))
			local name = OPS[op] or ("OP" .. op)
			local d = rshift(w, 16); if d >= 0x8000 then d -= 0x10000 end
			local e = rshift(w, 8); if e >= 0x800000 then e -= 0x1000000 end
			local it = { pc = pc, op = name, A = band(rshift(w, 8), 0xff), B = band(rshift(w, 16), 0xff), C = rshift(w, 24), D = d, E = e }
			if HAS_AUX[name] then it.aux = code[pc + 2] end
			ins[#ins + 1] = it
			if name == "JUMP" or name == "JUMPBACK" or name == "JUMPIF" or name == "JUMPIFNOT" or CMP[name]
				or name == "FORNPREP" or name == "FORNLOOP" or name:sub(1, 7) == "JUMPXEQ" or name == "CMPPROTO" then
				it.target = pc + 1 + d
			elseif name == "JUMPX" then it.target = pc + 1 + e
			elseif name == "LOADB" and it.C ~= 0 then it.target = pc + 1 + it.C
			end
			if it.target then targets[it.target] = true end
			pc += it.aux and 2 or 1
		end

		local params = {}
		for i = 0, p.numparams - 1 do params[#params + 1] = R(i, 0) end
		if p.vararg then params[#params + 1] = "..." end
		local title = p.id == chunk.main and "main chunk" or format("proto_%d", p.id)
		out[#out + 1] = format("-- %s%s | line %d | params %d | upvalues %d | stack %d", title,
			p.name and (" \"" .. p.name .. "\"") or "", p.linedefined, p.numparams, p.nups, p.maxstack)
		local fname = p.id == chunk.main and "__main" or ("proto_" .. p.id)
		out[#out + 1] = format("local function %s(%s)", fname, concat(params, ", "))

		local depth, lastLine = 1, nil
		local namecall = {}
		local closurePending
		local function emit(s, pcAt)
			local line = p.lines and p.lines[pcAt]
			local tag = ""
			if line and line ~= lastLine then tag = "  -- L" .. line; lastLine = line end
			out[#out + 1] = string.rep("\t", depth) .. s .. tag
		end

		for _, it in ipairs(ins) do
			local op, A, B, C, D, pc = it.op, it.A, it.B, it.C, it.D, it.pc
			if targets[pc] then out[#out + 1] = string.rep("\t", math.max(depth - 1, 0)) .. "::L" .. pc .. "::" end
			if op ~= "CAPTURE" and closurePending then
				out[#out] = out[#out] .. "  -- captures " .. concat(closurePending, ", ")
				closurePending = nil
			end
			local function r(x) return R(x, pc) end
			if op == "LOADNIL" then emit(r(A) .. " = nil", pc)
			elseif op == "LOADB" then emit(r(A) .. " = " .. tostring(B ~= 0) .. (C ~= 0 and ("; goto L" .. it.target) or ""), pc)
			elseif op == "LOADN" then emit(r(A) .. " = " .. D, pc)
			elseif op == "LOADK" then emit(r(A) .. " = " .. kLit(p, D), pc)
			elseif op == "LOADKX" then emit(r(A) .. " = " .. kLit(p, it.aux), pc)
			elseif op == "MOVE" then emit(r(A) .. " = " .. r(B), pc)
			elseif op == "GETGLOBAL" then emit(r(A) .. " = " .. (kStr(p, it.aux) or "?"), pc)
			elseif op == "SETGLOBAL" then emit((kStr(p, it.aux) or "?") .. " = " .. r(A), pc)
			elseif op == "GETUPVAL" then emit(r(A) .. " = " .. U(B), pc)
			elseif op == "SETUPVAL" then emit(U(B) .. " = " .. r(A), pc)
			elseif op == "CLOSEUPVALS" then -- scope end, nothing to show
			elseif op == "GETIMPORT" then emit(r(A) .. " = " .. kLit(p, D), pc)
			elseif op == "GETTABLE" then emit(r(A) .. " = " .. r(B) .. "[" .. r(C) .. "]", pc)
			elseif op == "SETTABLE" then emit(r(B) .. "[" .. r(C) .. "] = " .. r(A), pc)
			elseif op == "GETTABLEKS" then emit(r(A) .. " = " .. r(B) .. field(p, it.aux), pc)
			elseif op == "SETTABLEKS" then emit(r(B) .. field(p, it.aux) .. " = " .. r(A), pc)
			-- userdata-atom forms keep the constant index in the low 16 bits of AUX
			elseif op == "GETUDATAKS" then emit(r(A) .. " = " .. r(B) .. field(p, band(it.aux, 0xffff)), pc)
			elseif op == "SETUDATAKS" then emit(r(B) .. field(p, band(it.aux, 0xffff)) .. " = " .. r(A), pc)
			elseif op == "NAMECALLUDATA" then namecall[A] = { obj = r(B), method = kStr(p, band(it.aux, 0xffff)) or "?" }
			elseif op == "CMPPROTO" then
				emit(format("if not isclosureof(%s, proto_%d) then goto L%d end", r(A), it.aux, it.target), pc)
			elseif op == "GETTABLEN" then emit(r(A) .. " = " .. r(B) .. "[" .. (C + 1) .. "]", pc)
			elseif op == "SETTABLEN" then emit(r(B) .. "[" .. (C + 1) .. "] = " .. r(A), pc)
			elseif op == "NEWCLOSURE" then
				emit(r(A) .. " = proto_" .. tostring(p.children[D + 1]), pc); closurePending = {}
			elseif op == "DUPCLOSURE" then emit(r(A) .. " = " .. kLit(p, D), pc); closurePending = {}
			elseif op == "CAPTURE" then
				if closurePending then
					local kind = A == 0 and "val " or A == 1 and "ref " or "up "
					insert(closurePending, kind .. (A == 2 and U(B) or r(B)))
				end
			elseif op == "NAMECALL" then namecall[A] = { obj = r(B), method = kStr(p, it.aux) or "?" }
			elseif op == "CALL" or op == "CALLFB" then
				local nc = namecall[A]
				namecall[A] = nil
				local args
				if nc then
					args = B == 0 and regList(A + 2, -1, pc) or regList(A + 2, B - 2, pc)
				else
					args = B == 0 and regList(A + 1, -1, pc) or regList(A + 1, B - 1, pc)
				end
				local callee = nc and (nc.obj .. ":" .. nc.method) or r(A)
				local lhs = C == 0 and (regList(A, -1, pc) .. " = ") or (C > 1 and (regList(A, C - 1, pc) .. " = ") or "")
				emit(lhs .. callee .. "(" .. args .. ")", pc)
			elseif op == "RETURN" then
				emit("return" .. (B == 0 and (" " .. regList(A, -1, pc)) or (B > 1 and (" " .. regList(A, B - 1, pc)) or "")), pc)
			elseif op == "JUMP" or op == "JUMPBACK" or op == "JUMPX" then emit("goto L" .. it.target, pc)
			elseif op == "JUMPIF" then emit("if " .. r(A) .. " then goto L" .. it.target .. " end", pc)
			elseif op == "JUMPIFNOT" then emit("if not " .. r(A) .. " then goto L" .. it.target .. " end", pc)
			elseif CMP[op] then emit(format("if %s %s %s then goto L%d end", r(A), CMP[op], r(it.aux), it.target), pc)
			elseif op == "JUMPXEQKNIL" or op == "JUMPXEQKB" or op == "JUMPXEQKN" or op == "JUMPXEQKS" then
				local neg = rshift(it.aux, 31) == 1
				local val
				if op == "JUMPXEQKNIL" then val = "nil"
				elseif op == "JUMPXEQKB" then val = tostring(band(it.aux, 1) == 1)
				else val = kLit(p, band(it.aux, 0xffffff)) end
				emit(format("if %s %s %s then goto L%d end", r(A), neg and "~=" or "==", val, it.target), pc)
			elseif ARITH[op] then emit(format("%s = %s %s %s", r(A), r(B), ARITH[op], r(C)), pc)
			elseif ARITHK[op] then emit(format("%s = %s %s %s", r(A), r(B), ARITHK[op], kLit(p, C)), pc)
			elseif op == "SUBRK" then emit(format("%s = %s - %s", r(A), kLit(p, B), r(C)), pc)
			elseif op == "DIVRK" then emit(format("%s = %s / %s", r(A), kLit(p, B), r(C)), pc)
			elseif op == "AND" then emit(format("%s = %s and %s", r(A), r(B), r(C)), pc)
			elseif op == "OR" then emit(format("%s = %s or %s", r(A), r(B), r(C)), pc)
			elseif op == "ANDK" then emit(format("%s = %s and %s", r(A), r(B), kLit(p, C)), pc)
			elseif op == "ORK" then emit(format("%s = %s or %s", r(A), r(B), kLit(p, C)), pc)
			elseif op == "CONCAT" then
				local t = {}
				for i = B, C do t[#t + 1] = r(i) end
				emit(r(A) .. " = " .. concat(t, " .. "), pc)
			elseif op == "NOT" then emit(r(A) .. " = not " .. r(B), pc)
			elseif op == "MINUS" then emit(r(A) .. " = -" .. r(B), pc)
			elseif op == "LENGTH" then emit(r(A) .. " = #" .. r(B), pc)
			elseif op == "NEWTABLE" then emit(r(A) .. " = {}", pc)
			elseif op == "DUPTABLE" then emit(r(A) .. " = " .. kLit(p, D), pc)
			elseif op == "SETLIST" then
				local vals = C == 0 and regList(B, -1, pc) or regList(B, C - 1, pc)
				emit(format("%s[%d...] = %s", r(A), it.aux, vals), pc)
			elseif op == "FORNPREP" then
				emit(format("for %s = %s, %s, %s do  -- exit L%d", r(A + 2), r(A + 2), r(A), r(A + 1), it.target), pc)
				depth += 1
			elseif op == "FORNLOOP" then depth = math.max(1, depth - 1); emit("end  -- numeric for", pc)
			elseif op == "FORGPREP" or op == "FORGPREP_INEXT" or op == "FORGPREP_NEXT" then
				local loopPc = pc + 1 + D
				local auxW = code[loopPc + 2]
				local nvars = auxW and band(auxW, 0xff) or 1
				local iter = op == "FORGPREP_INEXT" and "ipairs-style " or op == "FORGPREP_NEXT" and "pairs-style " or ""
				emit(format("for %s in %s, %s, %s do  -- %sloop", regList(A + 3, math.max(nvars, 1), pc), r(A), r(A + 1), r(A + 2), iter), pc)
				depth += 1
			elseif op == "FORGLOOP" then depth = math.max(1, depth - 1); emit("end  -- generic for", pc)
			elseif op == "GETVARARGS" then emit((B == 0 and regList(A, -1, pc) or regList(A, B - 1, pc)) .. " = ...", pc)
			elseif op == "BREAK" then emit("-- debugger break", pc)
			elseif op == "NOP" or op == "PREPVARARGS" or op == "COVERAGE" or op == "NATIVECALL" or op:sub(1, 8) == "FASTCALL"
				or op == "FASTPCALL" then
				-- no source-level effect (fastcalls fall through to the CALL that follows)
			else
				emit(format("-- %s A=%d B=%d C=%d D=%d", op, A, B, C, D), pc)
			end
		end
		if closurePending and #closurePending > 0 then out[#out] = out[#out] .. "  -- captures " .. concat(closurePending, ", ") end
		out[#out + 1] = "end"
		out[#out + 1] = ""
	end

	function Lifter.lift(bytecode)
		local chunk = Lifter.parse(bytecode)
		local dec = pickDecoder(chunk)
		local out = {
			format("-- Scrdsx lifter | Luau bytecode v%d (types v%d) | %d functions | opcodes: %s", chunk.version,
				chunk.typesVersion, chunk.nprotos, dec.name),
			"-- Register-level listing recovered from bytecode, not the original source. Jumps are goto labels;",
			"-- '>' / '>=' come from JUMPIFNOTLE / JUMPIFNOTLT (exact for numbers). -- Lnn = source line.",
			"",
		}
		local ids = {}
		for id in pairs(chunk.protos) do if id ~= chunk.main then ids[#ids + 1] = id end end
		table.sort(ids, function(a, b) return a > b end)
		for _, id in ipairs(ids) do liftProto(chunk, chunk.protos[id], dec.f, out) end
		liftProto(chunk, chunk.protos[chunk.main], dec.f, out)
		out[#out + 1] = "return __main(...)"
		return concat(out, "\n")
	end
end

