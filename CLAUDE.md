# CLAUDE.md - FunBots Development Guide

## Project Overview

**FunBots** is a sophisticated bot mod for **Venice Unleashed (VU)** - a modding framework for Battlefield 3. It provides highly configurable AI-controlled bots that can walk, shoot, use vehicles, capture objectives, revive teammates, and more.

- **Version**: 3.0.0
- **Platform**: Venice Unleashed (VEXT)
- **Language**: Lua (server/client logic) + JavaScript (WebUI)
- **Repository**: https://github.com/Joe91/fun-bots

## Quick Start Commands

```bash
# Start development server (WebUI)
cd WebUI && npm install && npm run dev

# Hot reload mod in-game (via RCON)
modList.reloadExtensions

# Build WebUI
cd WebUI && npm run build
```

## Project Structure

```
fun-bots/
├── ext/                          # VEXT Lua code (core logic)
│   ├── Server/                   # Server-side code
│   │   ├── Bot/                  # Individual bot behavior
│   │   │   ├── Bot.lua           # Main bot class
│   │   │   ├── BotAiming.lua     # Targeting/aiming
│   │   │   ├── BotAttacking.lua  # Combat behavior
│   │   │   ├── BotMovement.lua   # Navigation (complex - 43KB)
│   │   │   ├── VehicleMovement.lua
│   │   │   ├── VehicleJetControl.lua
│   │   │   └── VehicleChopperControl.lua
│   │   ├── BotStates/            # State machine pattern
│   │   │   ├── StateIdle.lua
│   │   │   ├── StateMoving.lua
│   │   │   ├── StateAttacking.lua
│   │   │   ├── StateInVehicle*.lua
│   │   │   └── StateOnVehicle*.lua
│   │   ├── BotManager.lua        # Bot lifecycle, batch updates (51KB)
│   │   ├── BotSpawner.lua        # Spawning, team balancing (77KB)
│   │   ├── GameDirector.lua      # Objectives, vehicles (73KB)
│   │   ├── NodeCollection.lua    # Waypoint storage (57KB)
│   │   ├── NodeEditor.lua        # In-game path editing
│   │   └── __init__.lua          # Entry point, event routing
│   ├── Client/                   # Client-side code
│   └── Shared/                   # Shared between client/server
│       ├── Config.lua            # User-configurable settings
│       ├── Registry/Registry.lua # System constants (DO NOT MODIFY)
│       ├── Constants/            # Bot behaviors, weapons, kits
│       ├── Settings/             # Settings definitions
│       └── Utils/                # Logger, Profiler
├── WebUI/                        # In-game configuration UI
│   ├── classes/BotEditor.js      # Main editor (40KB)
│   ├── index.html
│   └── vite.config.js
├── mapfiles/                     # Pre-recorded waypoint paths (.map)
├── permission_and_config/        # Config presets
├── mod.json                      # VU mod manifest
├── mod.db                        # SQLite database (waypoints)
└── ui.vuic                       # Compiled WebUI
```

## Coding Conventions

### Naming (Critical!)

Variables use **UpperCamelCase** with mandatory prefixes:
- `s_` - Local variables: `local s_Player = ...`
- `m_` - Member variables: `self.m_BotCount = 0`
- `l_` - Loop variables: `for l_Index = 1, 10 do`
- `g_` - Globals: `g_FunBotServer`
- `p_` - Parameters: `function Foo(p_Player, p_Position)`

Functions use **UpperCamelCase**:
- Public: `BotManager:CreateBot()`
- Private (convention): `BotManager:_InternalMethod()`

### Code Style

```lua
-- Tabs for indentation, NOT spaces
-- No semicolons
-- Spaces after commas and around operators

function BotManager:SpawnBot(p_Name, p_TeamId)
    local s_Bot = Bot()
    s_Bot.m_Name = p_Name

    for l_Index = 1, #self.m_Bots do
        if self.m_Bots[l_Index].m_TeamId == p_TeamId then
            -- Process bot
        end
    end

    return s_Bot
end
```

### Class Pattern (MiddleClass)

```lua
---@class MyClass
---@overload fun():MyClass
MyClass = class('MyClass')

function MyClass:__init()
    self:RegisterVars()
    self:RegisterEvents()
end

function MyClass:RegisterVars()
    self.m_PersistentVar = nil     -- Survives round changes
    self:ResetVars()
end

function MyClass:ResetVars()
    self.m_RoundVar = nil          -- Reset each round
    self.m_DataContainer = nil     -- MUST clear DC refs
end

function MyClass:OnResetData()
    self:ResetVars()               -- Called on round end
end
```

### Console Output

**Never use `print()`** - use Logger class:

```lua
---@type Logger
local m_Logger = Logger("MyClass", Debug.Server.INFO)

m_Logger:Write("Info message")
m_Logger:Warning("Warning message")
m_Logger:Error("Error message")
m_Logger:WriteTable(someTable)
```

## Key Systems

### Bot State Machine

Bots transition between states based on context:
- `StateIdle` → `StateMoving` → `StateAttacking`
- `StateInVehicleMoving` → `StateInVehicleAttacking`
- `StateInVehicleJetControl` / `StateInVehicleChopperControl`

Each state implements:
- `Enter(p_Bot)` - Called on state entry
- `Leave(p_Bot)` - Called on state exit
- `UpdateFast(p_Bot, p_DeltaTime)` - 30 FPS updates
- `Update(p_Bot, p_DeltaTime)` - 7 FPS updates
- `UpdateSlow(p_Bot, p_DeltaTime)` - ~1.5 FPS updates

### Update Cycles (Performance Critical)

BotManager batches updates across multiple tick cycles:
- **L0** (every tick): Input processing
- **L1** (~30 FPS): Fast updates (movement, aiming)
- **L2** (~7 FPS): Standard updates (targeting, pathing)
- **L3** (~1.5 FPS): Slow updates (objective evaluation)

### Navigation System

- Waypoints stored in `mapfiles/*.map` and `mod.db`
- Format: `{MapName}_{Gamemode}.map`
- Waypoints contain: position, speed mode, path connections
- Speed modes: 0=wait, 1=prone, 2=crouch, 3=walk, 4=run

### Configuration Hierarchy

1. **Registry.lua** - System constants (don't modify)
2. **Config.lua** - User-adjustable defaults
3. **WebUI** - Runtime configuration (F12 in-game)

## Important Patterns

### DataContainer Safety

DataContainers MUST be cleared on round end to prevent crashes:

```lua
function MyClass:ResetVars()
    if self.m_EntityRef then
        self.m_EntityRef:Destroy()
        self.m_EntityRef = nil
    end
    self.m_DataContainerRef = nil
end
```

### Player Object Safety

Never store Player objects directly - store IDs:

```lua
-- BAD
self.m_Player = p_Player

-- GOOD
self.m_PlayerId = p_Player.id
-- Later:
local s_Player = PlayerManager:GetPlayerById(self.m_PlayerId)
```

### Event Registration

```lua
function MyClass:RegisterEvents()
    Events:Subscribe('Level:Loaded', self, self.OnLevelLoaded)
    Events:Subscribe('Player:Killed', self, self.OnPlayerKilled)
    NetEvents:Subscribe('Client:RequestSettings', self, self.OnRequestSettings)
end
```

### NetEvent Naming

Format: `ClassName:EventName`
```lua
NetEvents:Subscribe('BotManager:SpawnBot', self, self.OnSpawnBot)
NetEvents:SendToLocal('WriteClientSettings', p_Player, Config, true)
```

## WebUI Development

```bash
cd WebUI
npm install
npm run dev    # Development with hot reload
npm run build  # Production build (generates ui.vuic)
```

Built with Vite + `@vextjs/vite-plugin`. The UI uses `coherent-gameface-grid` for layout.

## Hot Reload Workflow

1. Make Lua changes
2. Use RCON: `modList.reloadExtensions`
3. If patching game data, also restart round

**Note**: Hot reload requires proper `ResetVars()` implementation to avoid crashes.

## Common File Locations

| Purpose | Location |
|---------|----------|
| Main entry | `ext/Server/__init__.lua` |
| Bot behavior | `ext/Server/Bot/*.lua` |
| Bot states | `ext/Server/BotStates/*.lua` |
| Spawning | `ext/Server/BotSpawner.lua` |
| Navigation | `ext/Server/NodeCollection.lua` |
| Settings | `ext/Shared/Config.lua` |
| Constants | `ext/Shared/Registry/Registry.lua` |
| Weapons | `ext/Shared/WeaponList.lua` |
| WebUI | `WebUI/classes/BotEditor.js` |

## Debugging Tips

1. **Enable logging per class**: Set debug flag in Logger instantiation
2. **Use Profiler**: `g_Profiler:Start("label")` / `g_Profiler:Stop("label")`
3. **Fast maps**: Use DLC maps (faster load) or Ziba Tower
4. **RCON client**: Use Procon for server management
5. **Auto-connect**: Use `vu://join/<server-guid>` shortcut

## Supported Content

- **28+ BF3 maps** (all vanilla + DLC)
- **Gamemodes**: Conquest, Rush, TDM, Squad DM, Domination, Gunmaster, CTF, Tank Superiority, Air Superiority
- **Vehicles**: Tanks, IFVs, Jeeps, Jets, Helicopters, Boats, Stationary AA

## Related Projects

- **RealityMod**: Full overhaul mod (shares coding conventions)
- **MapEditor**: In-game level editor
- **NoHavokGen**: Havok-to-Frostbite object converter
- **RMBundleLoader**: Bundle loading handler

## Resources

- [VU Documentation](https://docs.veniceunleashed.net/)
- [VEXT API Reference](https://docs.veniceunleashed.net/vext/ref/)
- [FunBots Wiki](https://github.com/Joe91/fun-bots/wiki)
- [FunBots Discord](https://discord.funbots.dev)
