----------------------------------------------------------------------------------------------------
-- executor API (every one optional; features turn off when missing)
----------------------------------------------------------------------------------------------------
local function api(name)
	local ok, v = pcall(function() return getfenv(0)[name] end)
	if ok and v ~= nil then return v end
	return rawget(env, name)
end
local X = {
	writefile = api("writefile"), appendfile = api("appendfile"), makefolder = api("makefolder"),
	isfolder = api("isfolder"), setclipboard = api("setclipboard") or api("toclipboard"),
	decompile = api("decompile"), getscriptbytecode = api("getscriptbytecode") or api("dumpstring"),
	getscripthash = api("getscripthash"),
	hookmetamethod = api("hookmetamethod"), getnamecallmethod = api("getnamecallmethod"),
	checkcaller = api("checkcaller"), newcclosure = api("newcclosure"), getcallingscript = api("getcallingscript"),
	gethiddenproperty = api("gethiddenproperty"), getnilinstances = api("getnilinstances"),
	getloadedmodules = api("getloadedmodules"), getrunningscripts = api("getrunningscripts"),
	identifyexecutor = api("identifyexecutor"), gethui = api("gethui"), request = api("request") or api("http_request"),
	getconnections = api("getconnections"),
}

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UIS = game:GetService("UserInputService")
local HttpService = game:GetService("HttpService")
local ContentProvider = game:GetService("ContentProvider")
local LP = Players.LocalPlayer

local concat, insert, format = table.concat, table.insert, string.format
local band, rshift, lshift, bor = bit32.band, bit32.rshift, bit32.lshift, bit32.bor

local RT = { conns = {}, alive = true }
env.__ScrdsxDumperRT = RT
local function track(c) insert(RT.conns, c) return c end

