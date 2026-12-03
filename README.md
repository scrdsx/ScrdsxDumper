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

**Dump vehicles:** the second button saves only the vehicles: every Model with a `VehicleSeat` (or a `Seat` named
`DriveSeat`/`DriverSeat`/`Driver`) in Workspace, ReplicatedStorage, ReplicatedFirst, Lighting and nil instances, so
players' cars and the templates the game keeps in storage. Output folder ends in `_vehicles`: `vehicles.rbxlx` (all of
them under Workspace > Vehicles > where each was found), `vehicles/<name>.rbxmx` per vehicle (Studio: Insert from File),
`vehicles.txt` (path, driver seat, part count, owner from an Owner/Player attribute or value, or who is driving), plus the
decompiled scripts inside them. The climb from the seat goes up to the outermost Model, but stops below a Model holding more
than `VehicleMaxSeats` driver seats (a parking lot / dealer row), so those split into separate cars. With StreamingEnabled
only the cars streamed in around you exist on the client.

**Remote spy:** on from load. Outgoing `FireServer`/`InvokeServer` via a `__namecall` hook (needs `hookmetamethod`),
incoming `OnClientEvent` via connections. Live log also goes to `ScrdsxDumps/remote_log_live.txt`.

Config (set before the loadstring, all optional):

```lua
getgenv().ScrdsxDumper = {
	AutoStart = false, SaveRbxlx = true, DumpScripts = true, Decompiler = "auto", -- "executor" / "lifter"
	DecompileWorkers = 6, DecompileTimeout = 12, WriteClones = false,
	SettleSeconds = 3, SettleRate = 20, MaxWait = 90, IncludeNil = true, CaptureRemotes = true,
	VehiclesOnly = false, VehicleMaxSeats = 2, VehicleDedupe = false, VehicleScripts = true,
	VehicleLayout = true, VehicleGap = 10, -- cars go upright into a grid on a baseplate at the origin (false = in-game spots)
	VehicleSearch = { "Workspace", "ReplicatedStorage", "ReplicatedFirst", "Lighting" },
	SpyIgnore = { MouseUpdate = true }, ApiDumpJson = nil, -- paste API-Dump.json here if HttpGet is blocked
}
```

`getgenv().__ScrdsxDumperRT.Lifter.lift(getscriptbytecode(script))` lifts a single script from the console.

## Source layout

`ScrdsxDumper.lua` is generated: the code lives in `src/`, one file per part, and `build.py` glues them together in
name order so the loadstring stays one file. The parts share one scope (a local from an earlier part is visible in the
later ones), so keep the number prefixes in order.

| part | what |
|---|---|
| `00_config` | header, `getgenv().ScrdsxDumper` defaults |
| `01_executor_api` | which executor functions exist, services |
| `02_helpers` | formatting, paths, the value serializer for remote args |
| `03_filesystem` | writefile / streamed writes |
| `04_hud` | the window, stat rows, buttons, drag + toggle |
| `05_load_monitor` | still-loading detector |
| `06_remote_spy` | namecall hook, OnClientEvent logging |
| `07_lifter` | Luau bytecode lifter |
| `08_decompile` | executor decompile -> lifter fallback, cache |
| `09_rbxlx_serializer` | API dump, property list, XML encoding per type |
| `10_dump_state` | phases + shared dump state |
| `11_streamed_out_keeper` | keeps parts StreamingEnabled unloads during the explore pause |
| `11a_vehicles` | vehicle finder (driver seats -> vehicle root models), owner lookup |
| `12_dump` | `runDump`: wait, scan, scripts, explore pause, rbxlx, remotes, info |
| `13_hud_refresh_and_start` | per-frame HUD update, Start/Continue/Cancel, cleanup |

```
python build.py          # rebuild ScrdsxDumper.lua
python build.py --check  # fails if ScrdsxDumper.lua doesn't match src/ (run before committing)
```

## Studio won't open an old dump

`python tools/fix_rbxlx.py "<dump folder>/place.rbxlx"` writes `place.fixed.rbxlx` without the objects Studio refuses
to load (WrapLayer outside a MeshPart, Bone outside a part, Animator outside a Humanoid, ...). New dumps leave those out
already and list them in `info.txt`.
