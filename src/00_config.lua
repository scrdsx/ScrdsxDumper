--!nocheck
--[[
	Scrdsx Dumper
	Client-side game dumper with a live HUD:
	  * waits until the game stops streaming/loading in (shows +inst/s and the asset queue)
	  * decompiles every client-visible script (executor decompile, falls back to the built-in Luau bytecode lifter)
	  * saves the place as .rbxlx (properties from the live API dump), plus tree.txt, info.txt
	  * after the scripts it pauses: drive around so the map streams in, press "Continue to map" (streamed-out parts are kept)
	  * "Dump vehicles": only the vehicles (players' cars, templates in ReplicatedStorage, ...) as .rbxlx + one .rbxmx each
	  * remote spy: logs outgoing FireServer/InvokeServer and incoming OnClientEvent, writes replay snippets

	Config before loading (all optional):
	  getgenv().ScrdsxDumper = { AutoStart = false, SaveRbxlx = true, Decompiler = "auto", ... }
	Output: <executor workspace>/ScrdsxDumps/<Game>_<PlaceId>_<time>/

	This file is BUILT from src/*.lua by build.py: edit the parts there, then run `python build.py`.
]]

local env = getgenv and getgenv() or _G
local USER_CFG = type(env.ScrdsxDumper) == "table" and env.ScrdsxDumper or {}
if env.__ScrdsxDumperRT then pcall(env.__ScrdsxDumperRT.Destroy) end

local CFG = {
	Folder = "ScrdsxDumps",
	AutoStart = false, -- start dumping as soon as the script runs
	WaitForLoad = true, -- wait for streaming / asset queue to settle first
	SettleSeconds = 3, -- how long it has to stay quiet
	SettleRate = 20, -- new instances per second still counted as "quiet"
	MaxWait = 90, -- give up waiting after this many seconds and dump anyway
	SaveRbxlx = true,
	DumpScripts = true,
	Decompiler = "auto", -- "auto" (executor, lifter on failure) | "executor" | "lifter"
	DecompileTimeout = 12,
	DecompileWorkers = 6, -- decompiles in flight at once (set 1 if your executor's decompile breaks when overlapped)
	WriteClones = false, -- also write a .lua file for every copy of a script (the index lists them either way)
	PauseBeforeMap = true, -- after the scripts, wait for "Continue to map" so you can drive around and stream the map in
	KeepStreamedOut = true, -- while paused, copy whatever StreamingEnabled unloads behind you so the .rbxlx still has it
	KeepMinLife = 1.5, -- parts that appear and vanish faster than this (seconds) are effects/bullets, not map: not kept
	KeepMax = 100000, -- most streamed-out pieces kept
	IncludeNil = true,
	IncludeLocalPlayer = true, -- PlayerGui / Backpack / PlayerScripts into _LocalPlayer
	CaptureRemotes = true, -- remote spy runs from load, not only during the dump
	SpyIgnore = {}, -- remote names to not log (e.g. { "MouseMoved" = true })
	FrameBudget = 1 / 120, -- seconds of work per frame before yielding
	ToggleKey = Enum.KeyCode.RightControl,
	Services = {
		"Workspace", "Lighting", "MaterialService", "ReplicatedFirst", "ReplicatedStorage", "StarterGui",
		"StarterPack", "StarterPlayer", "Teams", "SoundService", "Chat", "TextChatService", "LocalizationService",
	},
	SkipClasses = { Player = true },
	-- "Dump vehicles" button: saves only vehicles (every Model with a driver seat) to vehicles.rbxlx + one .rbxmx each
	VehiclesOnly = false, -- make Start / AutoStart do the vehicles dump instead of the full one
	VehicleSearch = { "Workspace", "ReplicatedStorage", "ReplicatedFirst", "Lighting" }, -- + nil instances when IncludeNil
	VehicleSeatNames = { DriveSeat = true, DriverSeat = true, Driver = true }, -- plain Seats with these names count too
	VehicleMaxSeats = 2, -- a Model holding more driver seats than this is a container of cars, not one car
	VehicleDedupe = false, -- true: keep one copy per (name, descendant count), e.g. 30 identical police cars -> 1
	VehicleScripts = true, -- decompile the scripts inside the vehicles
	VehicleLayout = true, -- move the cars onto a baseplate in a grid (upright, wheels on the plate); false = in-game spots
	VehicleGap = 10, -- studs between cars in that grid
	ApiDumpUrl = "https://raw.githubusercontent.com/MaximumADHD/Roblox-Client-Tracker/roblox/API-Dump.json",
}
for k, v in pairs(USER_CFG) do CFG[k] = v end

