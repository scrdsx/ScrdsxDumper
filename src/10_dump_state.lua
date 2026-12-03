----------------------------------------------------------------------------------------------------
-- the dump
----------------------------------------------------------------------------------------------------
local PHASES = { { "wait", "Waiting for the game to load", 0.05 }, { "scan", "Scanning instances", 0.05 },
	{ "scripts", "Decompiling scripts", 0.35 }, { "explore", "Scripts saved: explore the map", 0 },
	{ "rescan", "Scanning instances again", 0.05 }, { "newscripts", "Decompiling newly loaded scripts", 0.05 },
	{ "rbxlx", "Saving place (.rbxlx)", 0.40 }, { "extra", "Writing remotes + info", 0.05 } }
local State = { running = false, phase = nil, phaseFrac = 0, pct = 0, t0 = nil, t1 = nil, out = nil, cancel = false,
	waiting = false, instTotal = 0, instDone = 0, scriptTotal = 0, scriptDone = 0 }

