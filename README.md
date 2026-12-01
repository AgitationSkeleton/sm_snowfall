# sm_snowfall

A lightweight SourceMod plugin that makes it snow on **Team Fortress 2** and **TF2 Classified**
servers. It runs on command or automatically in December and January. Clients need no downloads:
the snow is the engine's own precipitation effect, drawn with stock materials.

- Drifting snowflakes over the whole map.
- Automatic mode: snows in December and/or January, by the server's date.
- Survives map changes, round restarts, the end of "waiting for players" and anything else that
  deletes its entities (5-second self-heal).
- Leaves alone maps that already have their own `func_precipitation`.

## Install

1. Copy `plugins/sm_snowfall.smx` to `addons/sourcemod/plugins/`. To build it yourself:
   `spcomp64 -i <sourcemod>/scripting/include scripting/sm_snowfall.sp`.
2. Load it (`sm plugins load sm_snowfall`) or change the map. On first load it writes
   `cfg/sourcemod/sm_snowfall.cfg` with the defaults below.

Requires SourceMod 1.11 or newer with SDKTools and SDKHooks (both ship with SourceMod).

## Settings

| Cvar | Default | Meaning |
|---|---|---|
| `sm_snowfall_mode` | `2` | `0` off, `1` always on, `2` automatic (months below) |
| `sm_snowfall_december` | `1` | Automatic mode: snow in December |
| `sm_snowfall_january` | `1` | Automatic mode: snow in January |
| `sm_snowfall_style` | `1` | `1` drifting snowflakes everywhere (indoors too); `0` the engine's legacy outdoor-only snow, which falls like white rain |
| `sm_snowfall_tile` | `512` | Density: size in units of the map tiles that each get their own snow volume. Smaller means denser snow near players. `0` disables tiles. Keep it at 450 or above, because clients use at most 32 volumes at once |
| `sm_snowfall_anchors` | `6` | Base layer: number of whole-map volumes |
| `sm_snowfall_density` | `180` | Streak style only (1-254) |
| `sm_snowfall_skip_existing` | `1` | Skip maps that have their own precipitation |
| `sm_snowfall_only` | empty | Testing: comma-separated SteamIDs (`[U:1:n]` or `STEAM_X:Y:Z`). Only these players receive the snow |
| `sm_snowfall_month_override` | `0` | Testing: pretend it is this month (1-12) in automatic mode |

Command: `sm_snowfall [on|off|auto]` (admin flag "config") sets the mode, or shows the current
state with no argument.

## How it works, and why

The plugin creates `func_precipitation` entities of the `SNOWFALL` type, so each client simulates
the snow itself. The TF2 client code (shared by TF2 Classified) sets several constraints, and the
design follows from them (`src/game/client/c_effects.cpp` in the Source SDK):

- **Volumes need a visible model.** A snow volume is only simulated while its entity's model is in
  the player's PVS (`CSnowFallManager::FindSnowVolumes` -> `IsRenderableInPVS`). Giving an entity
  the world model crashes clients ("exhausted index range"). So each volume borrows one of the
  map's own small brush models (doors, spawn rooms, triggers) as an anchor, spread across the map.
  Its alpha is 254, so the borrowed brush is never drawn.
- **Density.** Clients try 500 flakes a second inside their active volumes and keep only those
  within 1024 units, using at most 32 volumes. The map is tiled into `sm_snowfall_tile`-sized
  volumes, each anchored to the nearest brush, on top of a few whole-map volumes.
- **One global manager.** Deleting any precipitation entity destroys the client's single snowflake
  manager, and volumes that were already registered are not added again. So every rebuild removes
  the old volumes first and creates new ones 2.5 seconds later, including after round restarts that
  clean up the map.
- **Collision bounds.** TF2-branch clients rebuild an entity's box from the pre-scaled bounds, so
  both bound pairs are set.
- **No sky test.** The snowflake effect has no sky test, so it also snows indoors. The legacy style
  (`sm_snowfall_style 0`) only snows under open sky, but it uses the rain cvars and looks like rain.
- **Particle precipitation** (the newer types) ray-traces real brush volumes, which a plugin can't
  create, so it isn't used.

Tested on TF2 (64-bit) and TF2 Classified (build 5205) with live players. The test covered snow
throughout the map, plus round restarts, waiting for players and map changes.

## License

GPL-3.0. See `LICENSE`.
