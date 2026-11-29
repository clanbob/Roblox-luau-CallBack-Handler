# CallBack (Luau)

A mutation-safe callback dispatcher for Roblox Luau.

`CallBack` lets you register listeners, fire them by key, and clean up their state, for:

- global groups (`CallBack.New()`)
- per-player groups (`CallBack.NewByPlayer()`, server only)
- per-instance groups (`CallBack.NewByInstance()`)

It stays correct when listeners are added or removed while a fire is running.

---

## Table of contents

- [Install](#install)
- [Mental model](#mental-model)
- [Quick start](#quick-start)
- [API reference](#api-reference)
  - [Global group (`New`)](#global-group-new)
  - [Player group (`NewByPlayer`)](#player-group-newbyplayer)
  - [Instance group (`NewByInstance`)](#instance-group-newbyinstance)
  - [Registry](#registry)
  - [Listener](#listener)
  - [Shared thread pool](#shared-thread-pool)
- [Execution semantics](#execution-semantics)
- [Cleanup semantics](#cleanup-semantics)
- [Troubleshooting](#troubleshooting)
- [Files](#files)

---

## Install

CallBack runs its listeners on a thread pool from [Luau-Thread-Pool](https://github.com/clanbob/Luau-Thread-Pool), which it requires as `script.Parent.Thread`.

### Wally

```toml
[dependencies]
CallBack = "clanbob/callback@0.1.0"
```

Wally installs the thread pool for you.

```luau
local CallBack = require(ReplicatedStorage.Packages.CallBack)
```

### Rojo or by hand

Sync this repo with Rojo (`default.project.json` builds a ModuleScript named `CallBack`) or paste `src/init.luau` into a ModuleScript. Then put the [Thread](https://github.com/clanbob/Luau-Thread-Pool) module **next to it** under the name `Thread`.

```luau
local CallBack = require(path.To.CallBack)
```

---

## Mental model

1. **Group**: the object returned by `New`, `NewByPlayer` or `NewByInstance`.
2. **`caller_id`**: any non-nil key, such as `"Combat.Damage"`. `Fire` targets one `caller_id` at a time.
3. **Batch**: the listeners of one `caller_id`, kept as a linked list in connect order.
4. **Registry**: in player and instance groups, the batches that belong to one player or instance.
5. **Listener**: the handle returned by `Listen`, with `Disconnect`.

---

## Quick start

### Global

```luau
local events = CallBack.New()

local damage_listener = events:Listen("Combat.Damage", false, function(amount, source)
	print("Damage:", amount, "from", source)
end)

events:Fire("Combat.Damage", 20, "Trap")
damage_listener:Disconnect()
events:Destroy()
```

### Per player (server only)

```luau
local player_events = CallBack.NewByPlayer()

player_events:Listen(player, "Progress.XP", false, function(amount)
	print(player.Name, "gained xp", amount)
end)

player_events:Fire(player, "Progress.XP", 50)
```

### Per instance

```luau
local instance_events = CallBack.NewByInstance()

instance_events:Listen(part, "Interact.Touch", false, function(hit)
	print("Touched by", hit.Name)
end)

instance_events:Fire(part, "Interact.Touch", workspace.Baseplate)
```

### Once and Wait

```luau
local events = CallBack.New()

events:Listen("Round.Start", true, function()
	print("Runs only once")
end)

task.spawn(function()
	local round_number = events:Wait("Round.Start")
	print("Round", round_number, "started")
end)

events:Fire("Round.Start", 1)
events:Fire("Round.Start", 2) -- the once listener and the waiter are gone
```

---

## API reference

### Global group (`New`)

| Method | What it does |
| --- | --- |
| `CallBack.New() -> Group` | Creates a group. |
| `group:Listen(caller_id, once?, call_back) -> Listener` | Adds a listener. Errors on a nil `caller_id` or a missing function. `once` disconnects it before its first run. |
| `group:Fire(caller_id, ...)` | Runs every listener of `caller_id` with the arguments. |
| `group:Wait(caller_id) -> ...any` | Yields until `caller_id` is next fired and returns its arguments. Returns nothing at once for a nil `caller_id`, and nothing if the group is destroyed first. |
| `group:CheckStatus(caller_id?) -> boolean` | `true` if `caller_id` has listeners; without one, `true` if anything in the group does. |
| `group:GetListenerBatch(caller_id) -> Batch?` | The batch of `caller_id`, if it exists. |
| `group:GetCurrentIds() -> {any}` | Every `caller_id` that has listeners. |
| `group:Destroy()` | Disconnects everything and clears the group. |

### Player group (`NewByPlayer`)

`CallBack.NewByPlayer() -> PlayerGroup?` is server only. On a client it warns and returns `nil`.

| Method | What it does |
| --- | --- |
| `group:Listen(player, caller_id, once?, call_back) -> Listener` | Adds a listener for `(player, caller_id)`. |
| `group:Fire(player, caller_id, ...)` | Fires only that player's listeners. |
| `group:Wait(player, caller_id) -> ...any` | Like `Group:Wait`, for one player. Returns nothing at once for a player that already left. |
| `group:CheckStatus(player?, caller_id?) -> boolean` | Without a player, checks every player; without a `caller_id`, every key of that player. |
| `group:GetRegistered(player) -> Registry?` | The player's registry, if it exists. |
| `group:Destroy()` | Destroys every registry in the group. |

A player's registry is destroyed when they leave. Listening on a player who already left returns a listener that never fires and holds nothing.

### Instance group (`NewByInstance`)

| Method | What it does |
| --- | --- |
| `group:Listen(instance, caller_id, once?, call_back) -> Listener` | Adds a listener for `(instance, caller_id)`. |
| `group:Fire(instance, caller_id, ...)` | Fires only that instance's listeners. |
| `group:Wait(instance, caller_id) -> ...any` | Like `Group:Wait`, for one instance. |
| `group:CheckStatus(instance?, caller_id?) -> boolean` | Same as the player group. |
| `group:GetRegistered(instance) -> Registry?` | The instance's registry, if it exists. |
| `group:UseCustomDestroyEventForInstance(instance, lock, event?)` | Replaces the signal that destroys this instance's registry (default `instance.Destroying`). `lock = true` stops later replacement. A `nil` event removes cleanup entirely, which saves a connection for an instance that is never destroyed. Errors on a player group. |
| `group:Destroy()` | Destroys every registry in the group. |

An instance destroyed before it was first listened on can't be told apart from a live one, so its registry stays until the group is destroyed.

### Registry

Returned by `GetRegistered`.

| Method | What it does |
| --- | --- |
| `registry:Connect(caller_id, once?, call_back) -> Listener` | Same as `Listen` on the group, for this registry. |
| `registry:GetCurrentIds() -> {any}` | Keys with listeners in this registry. |
| `registry:GetListenerBatch(caller_id) -> Batch?` | The batch of `caller_id`. |
| `registry:Destroy()` | Disconnects everything and removes the registry from its group. |

### Listener

| Member | What it is |
| --- | --- |
| `listener.connected` | `false` once disconnected. |
| `listener:Disconnect()` | Removes the listener. Safe during a fire and safe to call twice. |

### Shared thread pool

Every group's listeners run on one dynamic thread pool (cap 64 workers, audited every 30 seconds by default).

| Method | What it does |
| --- | --- |
| `CallBack.GlobalThreadPool:ConfigureThreadPool(size_cap?, idle_time?)` | Changes the pool's cap and audit interval. |
| `CallBack.GlobalThreadPool:GetThreadPoolSize() -> number` | The current number of pooled workers. |

---

## Execution semantics

- **Fire order** is connect order.
- **Added during a fire**: a fire only runs listeners that existed when it started. New ones run from the next fire.
- **Removed during a fire**: a disconnected listener keeps its forward link until the fire ends, so the running fire never skips a live listener.
- **`once`** listeners are disconnected before they run.
- **Listeners run on the shared thread pool**, so a slow listener doesn't block the caller of `Fire`. Errors follow the pool's `protect_threads` setting.
- **Waiting threads** are resumed directly with the fire's arguments.

---

## Cleanup semantics

- **Global group**: cleaned up only by `Destroy`.
- **Player group**: a player's registry is destroyed on `Players.PlayerRemoving`. A player group nothing references anymore is garbage collected with its registries.
- **Instance group**: each registry is destroyed by its instance's `Destroying` signal, or the custom event you set.
- **Waiting threads** are woken with nothing when their batch, registry or group is destroyed.
- A destroyed group or registry is cleared; using it again errors.

---

## Troubleshooting

**My callback never runs.** Check that `Listen` and `Fire` use the same `caller_id`, the same group, and the same player or instance, and that the listener wasn't disconnected (by you or by `once`).

**`NewByPlayer` returned nil.** You called it on the client. Create player groups on the server.

**The custom destroy event didn't change.** That registry was locked with `lock = true`.

**A listener added inside a callback didn't run.** Expected: it runs from the next `Fire`.

---

## Files

- `src/init.luau`: the Roblox module described above.
- `extras/CallBackLite.lua`: a smaller standalone port for standard Lua 5.1/5.2+, with global groups only. It isn't part of the Wally package.

## License

MIT. See `LICENSE`.

## Author

TheRoyalDrew
