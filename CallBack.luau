--[[
	CALLBACK SYSTEM

	Purpose:
		callback dispatcher with:
			- Global groups
			- Per-player and per-instance

		Each caller_id owns a doubly linked list of listeners in connect order.
		Fire walks the list up to the newest listener that existed when it started,
		so listeners added during a fire wait for the next one. A listener removed
		while a fire is running keeps its forward link, so the running fire never
		skips a live listener.

		Wait yields until the next fire of a caller_id and returns what it was fired
		with. It returns nothing when its batch, registry or group is destroyed first.

		Per-instance registries are cleaned up when their instance is destroyed, and
		per-player ones when the player leaves. Listening on a player that already left
		gives a listener that never fires and holds nothing. An instance that was destroyed
		before it was first listened on cant be told apart from a live one, its registry
		stays until the group is destroyed.

		A destroyed group or registry is cleared, using it again errors.

	Author:
		TheRoyalDrew
]]

local module = {}

local thread_module = require(game.ReplicatedStorage.Untils.Thread)

local players = game:GetService("Players")
local run_service = game:GetService("RunService")

local DEFAULT_THREAD_POOL_SIZE_CAP = 64 -- workers, high enough to act as unbound growth
local DEFAULT_THREAD_POOL_IDLE_TIME = 30 -- seconds between the pool's audits

local listener_thread_pool = thread_module.DynamicPool(DEFAULT_THREAD_POOL_SIZE_CAP, DEFAULT_THREAD_POOL_IDLE_TIME)

-- NOTE: weak keys, a player group nothing holds anymore is collected with its registries
local player_groups = setmetatable({}, {__mode = "k"})
local player_removing_connection: RBXScriptConnection? = nil

---- Listener ----

local Listener = {}
Listener.__index = Listener

local function release_batch(batch)
	local batch_list = batch.batch_list
	if batch_list and batch_list[batch.caller_id] == batch then
		batch_list[batch.caller_id] = nil
	end

	batch.batch_list = nil
end

function Listener:Disconnect()
	if not self.connected then return end
	self.connected = false

	local batch = self.batch
	local prev = self.prev
	local next_listener = self.next

	if prev then
		prev.next = next_listener
	else
		batch.head = next_listener
	end

	if next_listener then
		next_listener.prev = prev
	else
		batch.tail = prev
	end

	batch.count -= 1

	-- NOTE: during a fire the links are kept, the running fire walks on through this listener
	if batch.firing == 0 then
		self.prev = nil
		self.next = nil

		if batch.count == 0 then
			release_batch(batch)
		end
	end
end

---- Batch ----

local Batch = {}
Batch.__index = Batch

local function new_batch(batch_list: BatchList, caller_id: any)
	local batch = setmetatable({
		batch_list = batch_list,
		caller_id = caller_id,

		head = nil,
		tail = nil,

		count = 0,
		last_id = 0,
		firing = 0,
	}, Batch)

	batch_list[caller_id] = batch
	return batch
end

local function resume_waiter(waiting_thread: thread)
	if coroutine.status(waiting_thread) == "suspended" then
		task.spawn(waiting_thread)
	end
end

-- NOTE: disconnects every listener and leaves its batch list. the batch table itself isnt cleared,
-- a fire that is still running reads it, and listeners that are disconnected later still point at it
function Batch:Destroy()
	local is_firing = self.firing > 0

	local listener = self.head
	while listener do
		local next_listener = listener.next

		-- NOTE: a thread in Wait would never be resumed, it is woken with nothing. deferred so
		-- the waiter's code doesnt run in the middle of this clean up
		if listener.connected and listener.thread then
			task.defer(resume_waiter, listener.thread)
		end
		listener.connected = false

		if not is_firing then
			listener.prev = nil
			listener.next = nil
		end

		listener = next_listener
	end

	self.head = nil
	self.tail = nil
	self.count = 0

	release_batch(self)
end



-- NOTE: errors point at the caller of the group's Listen, two calls up from here
local function listen(batch_list: BatchList, caller_id: any, once: boolean?, call_back: ((...any) -> ())?, waiting_thread: thread?): Listener
	if caller_id == nil then
		error("[CallBack]: caller_id cant be nil", 3)
	end
	if not waiting_thread and type(call_back) ~= "function" then
		error(`[CallBack]: a listener needs a function to call, got {typeof(call_back)}`, 3)
	end

	local batch = batch_list[caller_id] or new_batch(batch_list, caller_id)

	local id = batch.last_id + 1
	batch.last_id = id

	local tail = batch.tail
	local listener = setmetatable({
		call_back = call_back,
		thread = waiting_thread,
		once = once,

		id = id,
		connected = true,
		batch = batch,

		prev = tail,
		next = nil,
	}, Listener)

	if tail then
		tail.next = listener
	else
		batch.head = listener
	end

	batch.tail = listener
	batch.count += 1

	return listener :: any
end

local function fire_batch(batch, ...: any)
	local last_id = batch.last_id
	batch.firing += 1

	local listener = batch.head
	while listener and listener.id <= last_id do
		if listener.connected then
			if listener.once then
				listener:Disconnect()
			end

			local waiting_thread = listener.thread
			if waiting_thread then
				if coroutine.status(waiting_thread :: thread) == "suspended" then
					task.spawn(waiting_thread, ...)
				end
			else
				listener_thread_pool:Spawn(listener.call_back, ...)
			end
		end

		listener = listener.next
	end

	batch.firing -= 1
	if batch.firing == 0 and batch.count == 0 then
		release_batch(batch)
	end
end

-- NOTE: yields
local function wait_for(batch_list: BatchList, caller_id: any): ...any
	listen(batch_list, caller_id, true, nil, coroutine.running())
	return coroutine.yield()
end

local function has_listeners(batch_list: BatchList): boolean
	for _, batch in batch_list do
		if batch.count > 0 then
			return true
		end
	end

	return false
end

local function get_current_ids(batch_list: BatchList): {any}
	local ids = {}
	for caller_id, batch in batch_list do
		if batch.count > 0 then
			table.insert(ids, caller_id)
		end
	end

	return ids
end

local function destroy_batches(batch_list: BatchList)
	for _, batch in batch_list do
		batch:Destroy()
	end

	table.clear(batch_list)
end



local Group = {}
Group.__index = Group

function Group.New(): Group
	return setmetatable({
		batch_list = {},
	}, Group) :: any
end

function Group:Listen(caller_id: any, once: boolean?, call_back: (...any) -> ()): Listener
	return listen(self.batch_list, caller_id, once, call_back)
end

function Group:Fire(caller_id: any, ...: any)
	local batch = self.batch_list[caller_id]
	if batch then
		fire_batch(batch, ...)
	end
end

-- NOTE: yields until caller_id is next fired. returns nothing right away for a nil caller_id,
-- and nothing if the group is destroyed first
function Group:Wait(caller_id: any): ...any
	if caller_id == nil then return end
	return wait_for(self.batch_list, caller_id)
end

-- NOTE: true if caller_id has listeners, without a caller_id true if anything in the group has
function Group:CheckStatus(caller_id: any): boolean
	if caller_id == nil then
		return has_listeners(self.batch_list)
	end

	local batch = self.batch_list[caller_id]
	return batch ~= nil and batch.count > 0
end

function Group:GetListenerBatch(caller_id: any): Batch?
	return self.batch_list[caller_id]
end

function Group:GetCurrentIds(): {any}
	return get_current_ids(self.batch_list)
end

function Group:Destroy()
	destroy_batches(self.batch_list)

	table.clear(self)
	setmetatable(self, nil)
end



local Registry = {}
Registry.__index = Registry

local function hook_destroy_event(registry, event: RBXScriptSignal?)
	if registry.destroy_connection then
		registry.destroy_connection:Disconnect()
		registry.destroy_connection = nil
	end

	if not event then return end

	registry.destroy_connection = event:Once(function()
		registry:Destroy()
	end)
end

function Registry:Connect(caller_id: any, once: boolean?, call_back: (...any) -> ()): Listener
	return listen(self.batch_list, caller_id, once, call_back)
end

function Registry:GetCurrentIds(): {any}
	return get_current_ids(self.batch_list)
end

function Registry:GetListenerBatch(caller_id: any): Batch?
	return self.batch_list[caller_id]
end

function Registry:Destroy()
	if self.destroy_connection then
		self.destroy_connection:Disconnect()
	end

	local owner = self.owner
	if owner.registered and owner.registered[self.instance] == self then
		owner.registered[self.instance] = nil
	end

	destroy_batches(self.batch_list)

	table.clear(self)
	setmetatable(self, nil)
end



local InstanceGroup = {}
InstanceGroup.__index = InstanceGroup

local function track_player_group(group)
	player_groups[group] = true

	if player_removing_connection then return end
	player_removing_connection = players.PlayerRemoving:Connect(function(player: Player)
		for player_group in player_groups do
			local registry = player_group.registered[player]
			if registry then
				registry:Destroy()
			end
		end
	end)
end

-- NOTE: a player that left has had its PlayerRemoving, a registry made for it now would never be cleaned up
local function has_left(self, instance: Instance): boolean
	return self.is_player and not instance:IsDescendantOf(players)
end

-- NOTE: a detached registry isnt kept by the group, nothing fires it and it goes with its listeners
local function new_registry(self, instance: Instance, destroy_event: RBXScriptSignal?, detached: boolean?)
	local registry = setmetatable({
		batch_list = {},
		instance = instance,
		owner = self,

		is_player = self.is_player,
		lock_event = false,
		destroy_connection = nil,
	}, Registry)

	if detached then
		return registry
	end

	self.registered[instance] = registry

	if not self.is_player then
		hook_destroy_event(registry, destroy_event)
	end

	return registry
end

local function get_registry(self, instance: Instance)
	local registry = self.registered[instance]
	if registry then
		return registry
	end

	if has_left(self, instance) then
		return new_registry(self, instance, nil, true)
	end

	return new_registry(self, instance, instance.Destroying)
end

local function new_instance_group(is_player: boolean)
	return setmetatable({
		registered = {}, -- [instance] = registry
		is_player = is_player,
	}, InstanceGroup)
end

function InstanceGroup:Listen(instance: Instance, caller_id: any, once: boolean?, call_back: (...any) -> ()): Listener
	return listen(get_registry(self, instance).batch_list, caller_id, once, call_back)
end

function InstanceGroup:Fire(instance: Instance, caller_id: any, ...: any)
	local registry = self.registered[instance]
	if not registry then return end

	local batch = registry.batch_list[caller_id]
	if batch then
		fire_batch(batch, ...)
	end
end

function InstanceGroup:GetRegistered(instance: Instance): Registry?
	return self.registered[instance]
end

-- NOTE: true if there are listeners. without an instance every instance is checked, without
-- a caller_id every caller_id of the instance
function InstanceGroup:CheckStatus(instance: Instance?, caller_id: any): boolean
	if instance == nil then
		for _, registry in self.registered do
			if has_listeners(registry.batch_list) then
				return true
			end
		end

		return false
	end

	local registry = self.registered[instance]
	if not registry then return false end

	if caller_id == nil then
		return has_listeners(registry.batch_list)
	end

	local batch = registry.batch_list[caller_id]
	return batch ~= nil and batch.count > 0
end

-- NOTE: sets a custom destroy signal for one instance's registry, lock stops it being replaced later.
-- a nil event removes the current one and leaves the registry with no clean up, which saves a
-- connection for an instance that is known to never be destroyed
function InstanceGroup:UseCustomDestroyEventForInstance(instance: Instance, lock: boolean, event: RBXScriptSignal?)
	if self.is_player then
		error("[CallBack]: a player group cant have custom destroy events", 2)
	end

	local registry = self.registered[instance]
	if not registry then
		registry = new_registry(self, instance, event)
	elseif registry.lock_event then
		return
	else
		hook_destroy_event(registry, event)
	end

	registry.lock_event = lock
end

-- NOTE: yields until caller_id is next fired for the instance. returns nothing right away without an
-- instance or caller_id or for a player that left, and nothing if the registry is destroyed first
function InstanceGroup:Wait(instance: Instance, caller_id: any): ...any
	if not instance or caller_id == nil then return end
	if not self.registered[instance] and has_left(self, instance) then return end

	return wait_for(get_registry(self, instance).batch_list, caller_id)
end

function InstanceGroup:Destroy()
	-- NOTE: collected first, a registry removes itself from self.registered when destroyed
	local registries = {}
	for _, registry in self.registered do
		table.insert(registries, registry)
	end

	for _, registry in registries do
		registry:Destroy()
	end

	player_groups[self] = nil

	table.clear(self)
	setmetatable(self, nil)
end

---- public ----

function module.New(): Group
	return Group.New()
end

-- NOTE: server only, returns nil on a client
function module.NewByPlayer(): PlayerGroup?
	if not run_service:IsServer() then
		return warn("[CallBack]: NewByPlayer() can only be used on the server")
	end

	local group = new_instance_group(true)
	track_player_group(group)

	return group :: any
end

function module.NewByInstance(): InstanceGroup
	return new_instance_group(false) :: any
end

-- NOTE: every group's listeners run on this one pool
module.GlobalThreadPool = {}

function module.GlobalThreadPool:ConfigureThreadPool(size_cap: number?, idle_time: number?)
	if size_cap ~= nil then
		listener_thread_pool:AdjustSizeCap(size_cap)
	end

	if idle_time ~= nil then
		listener_thread_pool:AdjustIdleTime(idle_time)
	end
end

function module.GlobalThreadPool:GetThreadPoolSize(): number
	return listener_thread_pool:GetCurrentSize()
end

type BatchList = {[any]: any}

export type Listener = {
	connected: boolean,
	Disconnect: (self: Listener) -> (),
}

export type Batch = {
	count: number,
	Destroy: (self: Batch) -> (),
}

export type Group = {
	Fire: (self: Group, caller_id: any, ...any) -> (),
	Listen: (self: Group, caller_id: any, once: boolean?, call_back: (...any) -> ()) -> Listener,
	CheckStatus: (self: Group, caller_id: any?) -> boolean,
	GetListenerBatch: (self: Group, caller_id: any) -> Batch?,
	GetCurrentIds: (self: Group) -> {any},
	Wait: (self: Group, caller_id: any) -> ...any,
	Destroy: (self: Group) -> (),
}

export type Registry = {
	Connect: (self: Registry, caller_id: any, once: boolean?, call_back: (...any) -> ()) -> Listener,
	Destroy: (self: Registry) -> (),
	GetCurrentIds: (self: Registry) -> {any},
	GetListenerBatch: (self: Registry, caller_id: any) -> Batch?,
}

export type PlayerGroup = {
	Fire: (self: PlayerGroup, player: Player, caller_id: any, ...any) -> (),
	Listen: (self: PlayerGroup, player: Player, caller_id: any, once: boolean?, call_back: (...any) -> ()) -> Listener,
	GetRegistered: (self: PlayerGroup, player: Player) -> Registry?,
	CheckStatus: (self: PlayerGroup, player: Player?, caller_id: any?) -> boolean,
	Wait: (self: PlayerGroup, player: Player, caller_id: any) -> ...any,
	Destroy: (self: PlayerGroup) -> (),
}

export type InstanceGroup = {
	Fire: (self: InstanceGroup, instance: Instance, caller_id: any, ...any) -> (),
	Listen: (self: InstanceGroup, instance: Instance, caller_id: any, once: boolean?, call_back: (...any) -> ()) -> Listener,
	GetRegistered: (self: InstanceGroup, instance: Instance) -> Registry?,
	CheckStatus: (self: InstanceGroup, instance: Instance?, caller_id: any?) -> boolean,
	UseCustomDestroyEventForInstance: (self: InstanceGroup, instance: Instance, lock: boolean, event: RBXScriptSignal?) -> (),
	Wait: (self: InstanceGroup, instance: Instance, caller_id: any) -> ...any,
	Destroy: (self: InstanceGroup) -> (),
}

-- NOTE: the names these types had before, other modules still use them
export type batch = Batch
export type default = Group
export type reg = Registry
export type by_player = PlayerGroup
export type by_instance = InstanceGroup

return module
