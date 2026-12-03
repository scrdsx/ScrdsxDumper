----------------------------------------------------------------------------------------------------
-- rbxlx serializer (property list comes from the live API dump: everything with Serialization CanSave+CanLoad)
----------------------------------------------------------------------------------------------------
local Ser = { classes = nil, propCache = {}, skippedTypes = {}, misplaced = {}, propsWritten = 0 }
local READ_ALIAS = { Color3uint8 = "Color", size = "Size", shape = "Shape", formFactorRaw = "FormFactor", heat_xml = "Heat",
	size_xml = "Size", xmlRead_MaxDistance_3 = "RollOffMaxDistance", MaxDistance = "RollOffMaxDistance", archivable = "Archivable",
	opacity_xml = "Opacity", riseVelocity_xml = "RiseVelocity", MaterialVariantSerialized = "MaterialVariant",
	Part0Internal = "Part0", Part1Internal = "Part1" }

-- Props Studio saves under an internal name the API dump never lists (it marks the public twin CanSave=false), from
-- rbx-dom's patches/*.yml SerializesAs entries. Without these every part loaded with the default Size and grey Color,
-- MeshParts with no InitialSize (so Studio scaled the mesh by Size/1,1,1: huge), Balls/Cylinders as blocks and welds unlinked.
local EXTRA_PROPS = {
	BasePart = { { name = "size", cat = "DataType", type = "Vector3" }, { name = "Color3uint8", cat = "DataType", type = "Color3uint8" },
		{ name = "MaterialVariantSerialized", cat = "Primitive", type = "string" } },
	FormFactorPart = { { name = "formFactorRaw", cat = "Enum", type = "FormFactor" } },
	Part = { { name = "shape", cat = "Enum", type = "PartType" } },
	MeshPart = { { name = "InitialSize", cat = "DataType", type = "Vector3" } },
	PartOperation = { { name = "InitialSize", cat = "DataType", type = "Vector3" } },
	Model = { { name = "ScaleFactor", cat = "Primitive", type = "float" } },
	Fire = { { name = "size_xml", cat = "Primitive", type = "float" }, { name = "heat_xml", cat = "Primitive", type = "float" } },
	Smoke = { { name = "size_xml", cat = "Primitive", type = "float" }, { name = "opacity_xml", cat = "Primitive", type = "float" },
		{ name = "riseVelocity_xml", cat = "Primitive", type = "float" } },
	WeldConstraint = { { name = "Part0Internal", cat = "Class", type = "BasePart" }, { name = "Part1Internal", cat = "Class", type = "BasePart" } },
}

local function httpGet(url)
	local ok, body = pcall(function() return game:HttpGet(url) end)
	if ok and type(body) == "string" and #body > 0 then return body end
	if X.request then
		local ok2, res = pcall(X.request, { Url = url, Method = "GET" })
		if ok2 and res and res.Body and (res.StatusCode or 200) < 400 then return res.Body end
	end
	return nil
end

function Ser.loadApi()
	if Ser.classes then return true end
	local body = CFG.ApiDumpJson or httpGet(CFG.ApiDumpUrl) -- ApiDumpJson: paste the dump yourself if HttpGet is blocked
	if not body then return false, "couldn't download the API dump" end
	local ok, data = pcall(HttpService.JSONDecode, HttpService, body)
	if not ok or type(data) ~= "table" or not data.Classes then return false, "API dump didn't parse" end
	local classes = {}
	for _, c in ipairs(data.Classes) do
		local props = {}
		for _, m in ipairs(c.Members or {}) do
			local s = m.Serialization
			if m.MemberType == "Property" and s and s.CanSave and s.CanLoad then
				insert(props, { name = m.Name, cat = m.ValueType.Category, type = m.ValueType.Name })
			end
		end
		local service = false
		for _, t in ipairs(c.Tags or {}) do if t == "Service" then service = true end end
		classes[c.Name] = { super = c.Superclass, props = props, service = service }
	end
	for cls, extra in pairs(EXTRA_PROPS) do
		local c = classes[cls]
		if c then
			local have = {}
			for _, p in ipairs(c.props) do have[p.name] = true end
			for _, p in ipairs(extra) do if not have[p.name] then insert(c.props, p) end end
		end
	end
	Ser.classes = classes
	return true
end

function Ser.isA(cls, base)
	while cls do
		if cls == base then return true end
		local c = Ser.classes[cls]
		cls = c and c.super
	end
	return false
end

-- Where Studio refuses to load a class (found by deserializing every class under a Folder in Studio). Objects that end
-- up somewhere else (mostly loose nil instances put in _NilInstances) would make the whole file fail to open, so the
-- writer leaves them out. parentCls is nil for the top level of the file.
function Ser.parentOk(cls, parentCls)
	local isA = Ser.isA
	if cls == "" or not Ser.classes[cls] then return false end -- nameless/unknown engine objects: Studio drops them anyway
	if cls == "Dragger" or cls == "AdvancedDragger" or cls == "DataModel" then return false end
	if Ser.classes[cls].service or cls:sub(-7) == "Service" then return parentCls == nil end
	if isA(cls, "BaseWrap") then return isA(parentCls, "MeshPart") end -- WrapLayer, WrapTarget, WrapDeformer
	if cls == "Bone" then return parentCls == nil or isA(parentCls, "BasePart") or isA(parentCls, "Bone") end
	if cls == "Animator" then return isA(parentCls, "Humanoid") or isA(parentCls, "AnimationController") end
	if cls == "AdPortal" then return isA(parentCls, "Part") end
	if cls == "Terrain" then return parentCls == "Workspace" end
	return true
end

function Ser.propsFor(cls)
	local cached = Ser.propCache[cls]
	if cached then return cached end
	local list, seen, cur = {}, {}, cls
	while cur and Ser.classes[cur] do
		for _, p in ipairs(Ser.classes[cur].props) do
			if not seen[p.name] then seen[p.name] = true; insert(list, p) end
		end
		cur = Ser.classes[cur].super
	end
	-- Studio refuses a file holding both a legacy ContentId prop (SoundId, Texture, MeshId, ColorMap...) and its new
	-- Content-typed twin (AudioContent, TextureContent, MeshContent...) when it reads them as different, and the twins'
	-- names don't follow one pattern (SoundId <-> AudioContent). So a class that has any legacy ContentId prop writes
	-- none of its Content-typed props; Studio fills every twin from the legacy value on load.
	local hasLegacy = false
	for _, p in ipairs(list) do if p.type == "ContentId" then hasLegacy = true break end end
	if hasLegacy then
		local kept = {}
		for _, p in ipairs(list) do if p.type ~= "Content" then insert(kept, p) end end
		list = kept
	end
	Ser.propCache[cls] = list
	return list
end

local function idx(i, n) return i[n] end
local function getScale(i) return i:GetScale() end
function Ser.read(inst, prop)
	local ok, v = pcall(idx, inst, prop.name)
	if ok then return true, v end
	-- the public twin first: executors' gethiddenproperty returns odd shapes for some internal props (Color3uint8 as
	-- a packed number or 0-255 Color3), while the public one is always the real typed value
	local alias = READ_ALIAS[prop.name]
	if alias then
		ok, v = pcall(idx, inst, alias)
		if ok then return true, v end
	end
	if prop.name == "ScaleFactor" then
		ok, v = pcall(getScale, inst)
		if ok then return true, v end
	end
	if X.gethiddenproperty then
		local ok2, v2 = pcall(X.gethiddenproperty, inst, prop.name)
		if ok2 and v2 ~= nil then return true, v2 end
	end
	-- InitialSize (the mesh's own size; Studio scales the mesh by Size/InitialSize) has no public twin; MeshSize holds
	-- the same bounds once the mesh has loaded. Zero means it hadn't, and writing 0,0,0 would break the part.
	if prop.name == "InitialSize" then
		ok, v = pcall(idx, inst, "MeshSize")
		if ok and typeof(v) == "Vector3" and v.Magnitude > 0 then return true, v end
	end
	return false
end

local XML_ESC = { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;" }
local function esc(s)
	s = tostring(s)
	s = s:gsub("[&<>\"]", XML_ESC)
	return (s:gsub("[%z\1-\8\11\12\14-\31]", "")) -- control chars are illegal in XML 1.0
end
local function xnum(n)
	if n ~= n then return "NAN" end
	if n == math.huge then return "INF" end
	if n == -math.huge then return "-INF" end
	if n == math.floor(n) and math.abs(n) < 2 ^ 53 then return format("%d", n) end
	return format("%.9g", n)
end
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function base64(s)
	local out = {}
	for i = 1, #s, 3 do
		local a, b, c = s:byte(i, i + 2)
		local n = a * 65536 + (b or 0) * 256 + (c or 0)
		local q = { rshift(n, 18), band(rshift(n, 12), 63), band(rshift(n, 6), 63), band(n, 63) }
		out[#out + 1] = B64:sub(q[1] + 1, q[1] + 1) .. B64:sub(q[2] + 1, q[2] + 1)
			.. (b and B64:sub(q[3] + 1, q[3] + 1) or "=") .. (c and B64:sub(q[4] + 1, q[4] + 1) or "=")
	end
	return concat(out)
end
local function xyz(v) return "<X>" .. xnum(v.X) .. "</X><Y>" .. xnum(v.Y) .. "</Y><Z>" .. xnum(v.Z) .. "</Z>" end
local function cfBody(v)
	local c = { v:GetComponents() }
	local keys = { "X", "Y", "Z", "R00", "R01", "R02", "R10", "R11", "R12", "R20", "R21", "R22" }
	local t = {}
	for i = 1, 12 do t[i] = "<" .. keys[i] .. ">" .. xnum(c[i]) .. "</" .. keys[i] .. ">" end
	return concat(t)
end
local function tag(t, name, inner) return "<" .. t .. ' name="' .. esc(name) .. '">' .. inner .. "</" .. t .. ">" end

-- returns the XML for one property, or nil when the type can't be written
function Ser.encode(prop, v, refs)
	local name, ty, tv = prop.name, prop.type, typeof(v)
	if prop.cat == "Enum" then
		if tv == "EnumItem" then return tag("token", name, tostring(v.Value)) end
		if tv == "number" then return tag("token", name, tostring(v)) end
		return nil
	end
	if prop.cat == "Class" then
		local r = tv == "Instance" and refs[v]
		return tag("Ref", name, r or "null")
	end
	if ty == "bool" then return tag("bool", name, tostring(v == true))
	elseif ty == "int" or ty == "int64" or ty == "float" or ty == "double" then
		if tv ~= "number" then return nil end
		return tag(ty, name, xnum(v))
	elseif ty == "string" then return tv == "string" and tag("string", name, esc(v)) or nil
	elseif ty == "Content" or ty == "ContentId" then
		local s = tv == "string" and v or (tv ~= "nil" and (pcall(idx, v, "Uri") and v.Uri)) or ""
		if type(s) ~= "string" or s == "" then
			-- an empty new-style Content prop (AudioContent, TextureContent...) is left out instead of written as null:
			-- executors usually read it back empty even when its legacy twin (SoundId, Texture...) has the asset, and
			-- Studio won't open a file where the pair disagrees. Left out, Studio fills it from the twin on load.
			if ty == "Content" then return nil end
			return tag("Content", name, "<null></null>")
		end
		-- legacy ContentId is <url>; the new Content type uses <uri> (only reached for classes with no legacy twin)
		local el = ty == "Content" and "uri" or "url"
		return tag("Content", name, "<" .. el .. ">" .. esc(s) .. "</" .. el .. ">")
	elseif ty == "ProtectedString" then return tv == "string" and tag("ProtectedString", name, esc(v)) or nil
	elseif ty == "BinaryString" then return tv == "string" and tag("BinaryString", name, base64(v)) or nil
	elseif tv == "Vector3" then return tag("Vector3", name, xyz(v))
	elseif tv == "Vector2" then return tag("Vector2", name, "<X>" .. xnum(v.X) .. "</X><Y>" .. xnum(v.Y) .. "</Y>")
	elseif tv == "Vector3int16" then return tag("Vector3int16", name, xyz(v))
	elseif tv == "Vector2int16" then return tag("Vector2int16", name, "<X>" .. v.X .. "</X><Y>" .. v.Y .. "</Y>")
	elseif tv == "CFrame" then
		if ty == "OptionalCoordinateFrame" then return tag("OptionalCoordinateFrame", name, "<CFrame>" .. cfBody(v) .. "</CFrame>") end
		return tag("CoordinateFrame", name, cfBody(v))
	elseif tv == "Color3" then
		if ty == "Color3uint8" then
			local function u8(c) return math.clamp(math.floor(c * 255 + 0.5), 0, 255) end
			local r, g, b = u8(v.R), u8(v.G), u8(v.B)
			return tag("Color3uint8", name, tostring(4278190080 + r * 65536 + g * 256 + b))
		end
		return tag("Color3", name, "<R>" .. xnum(v.R) .. "</R><G>" .. xnum(v.G) .. "</G><B>" .. xnum(v.B) .. "</B>")
	elseif tv == "BrickColor" then return tag("int", name, tostring(v.Number))
	elseif tv == "UDim" then return tag("UDim", name, "<S>" .. xnum(v.Scale) .. "</S><O>" .. v.Offset .. "</O>")
	elseif tv == "UDim2" then
		return tag("UDim2", name, "<XS>" .. xnum(v.X.Scale) .. "</XS><XO>" .. v.X.Offset .. "</XO><YS>" .. xnum(v.Y.Scale)
			.. "</YS><YO>" .. v.Y.Offset .. "</YO>")
	elseif tv == "Rect" then
		return tag("Rect2D", name, "<min><X>" .. xnum(v.Min.X) .. "</X><Y>" .. xnum(v.Min.Y) .. "</Y></min><max><X>"
			.. xnum(v.Max.X) .. "</X><Y>" .. xnum(v.Max.Y) .. "</Y></max>")
	elseif tv == "NumberRange" then return tag("NumberRange", name, xnum(v.Min) .. " " .. xnum(v.Max) .. " ")
	elseif tv == "NumberSequence" then
		local t = {}
		for _, k in ipairs(v.Keypoints) do t[#t + 1] = xnum(k.Time) .. " " .. xnum(k.Value) .. " " .. xnum(k.Envelope) .. " " end
		return tag("NumberSequence", name, concat(t))
	elseif tv == "ColorSequence" then
		local t = {}
		for _, k in ipairs(v.Keypoints) do
			t[#t + 1] = xnum(k.Time) .. " " .. xnum(k.Value.R) .. " " .. xnum(k.Value.G) .. " " .. xnum(k.Value.B) .. " 0 "
		end
		return tag("ColorSequence", name, concat(t))
	elseif tv == "PhysicalProperties" then
		return tag("PhysicalProperties", name, "<CustomPhysics>true</CustomPhysics><Density>" .. xnum(v.Density)
			.. "</Density><Friction>" .. xnum(v.Friction) .. "</Friction><Elasticity>" .. xnum(v.Elasticity)
			.. "</Elasticity><FrictionWeight>" .. xnum(v.FrictionWeight) .. "</FrictionWeight><ElasticityWeight>"
			.. xnum(v.ElasticityWeight) .. "</ElasticityWeight>")
	elseif ty == "PhysicalProperties" and tv == "nil" then
		return tag("PhysicalProperties", name, "<CustomPhysics>false</CustomPhysics>")
	elseif tv == "Faces" then
		local bits = (v.Right and 1 or 0) + (v.Top and 2 or 0) + (v.Back and 4 or 0) + (v.Left and 8 or 0)
			+ (v.Bottom and 16 or 0) + (v.Front and 32 or 0)
		return tag("Faces", name, "<faces>" .. bits .. "</faces>")
	elseif tv == "Axes" then
		return tag("Axes", name, "<axes>" .. ((v.X and 1 or 0) + (v.Y and 2 or 0) + (v.Z and 4 or 0)) .. "</axes>")
	elseif tv == "Ray" then
		return tag("Ray", name, "<origin>" .. xyz(v.Origin) .. "</origin><direction>" .. xyz(v.Direction) .. "</direction>")
	elseif tv == "Font" then
		return tag("Font", name, "<Family><url>" .. esc(v.Family) .. "</url></Family><Weight>" .. v.Weight.Value
			.. "</Weight><Style>" .. v.Style.Name .. "</Style>")
	end
	Ser.skippedTypes[ty] = (Ser.skippedTypes[ty] or 0) + 1
	return nil
end

