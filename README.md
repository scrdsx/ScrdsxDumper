# Scrdsx Dumper

Client-side game dumper with a live HUD (progress bar, % per phase, still-loading detector).

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/scrdsx/ScrdsxDumper/main/ScrdsxDumper.lua"))()
```

Saves to `workspace/ScrdsxDumps/<Game>_<PlaceId>_<time>/`:

| file | what |
|---|---|
| `place.rbxlx` | the place: every saveable property from the live API dump, decompiled source in each script |
| `scripts/...` | every LocalScript / ModuleScript / client Script as `.lua`, `_index.txt` says which decompiler made each one |
| `tree.txt` | full hierarchy with class names |
| `remotes.txt` | every remote, out/in counts, last args, which scripts fired it, client listener count |
| `remote_replay.lua` | last outgoing call per remote as a runnable line |
| `remote_log.txt` | every call captured while the spy was on |
| `info.txt` | place/job ids, executor, counts, timings, which executor functions exist, warnings |

**HUD:** waits until the game stops loading (new instances/s + asset queue must stay quiet for `SettleSeconds`), then
scan -> decompile -> rbxlx -> remotes. After the snapshot it shows `+N since snapshot` if more stuff streams in. RightCtrl hides it.

**Decompiler:** executor `decompile` first; if it's missing, errors, times out or returns junk, the built-in Luau bytecode
lifter runs on `getscriptbytecode` (handles Roblox's x227 opcode encoding). The lifter gives a register-level listing with
inlined constants, imports, method calls, loops and line numbers, not the original source.

Copies of the same script (same hash / bytecode) are grouped first and decompiled once; `_index.txt` maps every copy to
the file it shares. `DecompileWorkers` (default 6) runs that many decompiles at once; set it to 1 if your executor's
`decompile` breaks when calls overlap. `WriteClones = true` also writes a file per copy.

**Remote spy:** on from load. Outgoing `FireServer`/`InvokeServer` via a `__namecall` hook (needs `hookmetamethod`),
incoming `OnClientEvent` via connections. Live log also goes to `ScrdsxDumps/remote_log_live.txt`.

Config (set before the loadstring, all optional):

```lua
getgenv().ScrdsxDumper = {
	AutoStart = false, SaveRbxlx = true, DumpScripts = true, Decompiler = "auto", -- "executor" / "lifter"
	DecompileWorkers = 6, DecompileTimeout = 12, WriteClones = false,
	SettleSeconds = 3, SettleRate = 20, MaxWait = 90, IncludeNil = true, CaptureRemotes = true,
	SpyIgnore = { MouseUpdate = true }, ApiDumpJson = nil, -- paste API-Dump.json here if HttpGet is blocked
}
```

`getgenv().__ScrdsxDumperRT.Lifter.lift(getscriptbytecode(script))` lifts a single script from the console.
