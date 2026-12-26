--!strict
--!optimize 2

local PARENT_KEY = "___P"
local KEY_KEY = "___K"
local CHILDREN_KEY = "___C"
local CONTAINER_KEY = "___X"
local REPLICATOR_KEY = "___R"
local PATH_KEY = "___W"
local CHANGED_KEY = "_ChangedCbs"
-- A private key cannot collide with a save field. Once marked, an ancestor may stay
-- marked after disconnect. That only costs a traversal and keeps reentrant writes safe.
local CHANGED_BELOW = {}
local ARRAY_INSERTED_KEY = "_OnInsertCbs"
local ARRAY_REMOVED_KEY = "_OnRemoveCbs"
local KEY_ADDED_KEY = "_OnKeyAddedCbs"
local KEY_REMOVED_KEY = "_OnKeyRemovedCbs"
local CALLBACK_KEYS = { CHANGED_KEY, ARRAY_INSERTED_KEY, ARRAY_REMOVED_KEY, KEY_ADDED_KEY, KEY_REMOVED_KEY }
type Key = string | number
type Replicator = (string, { Key }?, ...any) -> ()
type Registration = { callback: ((...any) -> ())? } -- nil once disconnected
-- Raw metadata lives on the proxy table. The public type only exposes the save fields
-- and methods visible through __index and __call.
type Node = { [any]: any }
type Children = { [Key]: Node }

local meta = {}
local Value = { shouldRecordPath = false }

-- The node's current raw value. Nodes hold the root table and their path (own key first), so
-- a replaced table in between can't leave stale nodes behind.
@native
local function resolve(value: Node): any
	local raw = rawget(value, CONTAINER_KEY) :: any
	local path = rawget(value, PATH_KEY) :: { Key }
	for i = #path, 1, -1 do
		if type(raw) ~= "table" then
			return nil
		end

		raw = raw[path[i]]
	end

	return raw
end

local function hasCallbackDeep(value: Node): boolean
	for _, key in CALLBACK_KEYS do
		if rawget(value, key) ~= nil then
			return true
		end
	end

	local children = rawget(value, CHILDREN_KEY) :: Children?
	if not children then
		return false
	end
	for _, childValue in children do
		if hasCallbackDeep(childValue) then
			return true
		end
	end

	return false
end

-- Drops the nodes of keys that no longer exist, unless something listens to them.
local function pruneChildren(value: Node)
	local children = rawget(value, CHILDREN_KEY) :: Children?
	if not children then
		return
	end

	local raw = resolve(value)
	if type(raw) ~= "table" then
		return
	end

	for key, childValue in children do
		if raw[key] == nil and not hasCallbackDeep(childValue) then
			children[key] = nil
		end
	end
end

-- The lists are never changed in place, so this loop is safe while callbacks connect and
-- disconnect. New ones are called from the next change on.
local function fireCallbacks(registrations: { Registration }, ...)
	for _, registration in registrations do
		if registration.callback then
			task.spawn(registration.callback, ...)
		end
	end
end

local function sendChangedSignalToChildren(value: Node, initial: boolean?)
	if not initial then
		local changedCbs = rawget(value, CHANGED_KEY) :: { Registration }?
		if changedCbs then
			fireCallbacks(changedCbs, resolve(value))
		end
	end

	if not rawget(value, CHANGED_BELOW) then
		return
	end
	local childrenValues = rawget(value, CHILDREN_KEY) :: Children?
	if not childrenValues then
		return
	end

	for _, childValue in table.clone(childrenValues) do
		sendChangedSignalToChildren(childValue)
	end
end

local function createCallbackFn(fnKey: string)
	return function(value: Node)
		return function(cb: (...any) -> ())
			-- The node may have been dropped with its key while the caller held on to it.
			local node = value
			local parent = rawget(node, PARENT_KEY) :: Node?
			while parent do
				if fnKey == CHANGED_KEY then
					rawset(parent, CHANGED_BELOW, true)
				end
				local siblings = rawget(parent, CHILDREN_KEY) :: Children?
				local key = rawget(node, KEY_KEY) :: Key
				if siblings then
					siblings[key] = siblings[key] or node
				else
					rawset(parent, CHILDREN_KEY, { [key] = node })
				end
				node, parent = parent, rawget(parent, PARENT_KEY) :: Node?
			end

			local registration: Registration = { callback = cb }
			local current = rawget(value, fnKey) :: { Registration }?
			local changedCbs = if current then table.clone(current) else {}
			table.insert(changedCbs, registration)
			rawset(value, fnKey, changedCbs)

			return function()
				if not registration.callback then
					return
				end

				registration.callback = nil
				local updatedCbs = rawget(value, fnKey) :: { Registration }
				if #updatedCbs == 1 then
					rawset(value, fnKey, nil)
					return
				end

				updatedCbs = table.clone(updatedCbs)
				table.remove(updatedCbs, table.find(updatedCbs, registration))
				rawset(value, fnKey, updatedCbs)
			end
		end
	end
end

local Changed = createCallbackFn(CHANGED_KEY)
local OnInsert = createCallbackFn(ARRAY_INSERTED_KEY)
local OnRemove = createCallbackFn(ARRAY_REMOVED_KEY)
local OnKeyAdded = createCallbackFn(KEY_ADDED_KEY)
local OnKeyRemoved = createCallbackFn(KEY_REMOVED_KEY)

local function fireChangeAndReplicate(
	value: Node,
	prevRawValue: any,
	replicateType: string,
	forcedReplication: boolean?,
	...
)
	local shouldReplicate = forcedReplication ~= false
	local currentValue: Node? = value
	local prevKey: Key? = nil

	-- Replicate first: callbacks can write again, and the newer value has to be sent last.
	if shouldReplicate then
		local replicate = rawget(value, REPLICATOR_KEY) :: Replicator?
		if replicate then
			replicate(replicateType, if Value.shouldRecordPath then rawget(value, PATH_KEY) :: { Key } else nil, ...)
		end
	end

	local immediateParentValue = rawget(value, PARENT_KEY) :: Node?
	if immediateParentValue ~= nil and replicateType == "set" then
		local key = rawget(value, KEY_KEY)
		local rawValue = resolve(value)

		if prevRawValue == nil and rawValue ~= nil then
			local keyAddedCbs = rawget(immediateParentValue, KEY_ADDED_KEY) :: { Registration }?
			if keyAddedCbs then
				fireCallbacks(keyAddedCbs, key, rawValue)
			end
		elseif prevRawValue ~= nil and rawValue == nil then
			local keyRemovedCbs = rawget(immediateParentValue, KEY_REMOVED_KEY) :: { Registration }?
			if keyRemovedCbs then
				fireCallbacks(keyRemovedCbs, key, prevRawValue)
			end
		end
	end

	while currentValue do
		local changedCbs = rawget(currentValue, CHANGED_KEY) :: { Registration }?
		if changedCbs then
			fireCallbacks(changedCbs, resolve(currentValue), prevRawValue, prevKey)
		end

		prevKey = rawget(currentValue, KEY_KEY) :: Key?
		currentValue = rawget(currentValue, PARENT_KEY) :: Node?
	end
end

local function ArrayInsert<T>(value: Node)
	return function(item: T, pos: number?, shouldReplicate: boolean?)
		local raw = resolve(value)
		local posInsertedAt = pos or #raw + 1
		table.insert(raw, posInsertedAt, item)

		pruneChildren(value)
		fireChangeAndReplicate(value, nil, "insert", shouldReplicate, item, pos)

		local insertedCbs = rawget(value, ARRAY_INSERTED_KEY) :: { Registration }?
		if insertedCbs then
			fireCallbacks(insertedCbs, item, posInsertedAt)
		end
	end
end

local function ArrayRemove<T>(value: Node)
	return function(pos: number?, shouldReplicate: boolean?)
		local raw = resolve(value)
		local posRemovedFrom = pos or #raw
		local removed = table.remove(raw, pos)
		pruneChildren(value)
		fireChangeAndReplicate(value, nil, "remove", shouldReplicate, pos)

		local removedCbs = rawget(value, ARRAY_REMOVED_KEY) :: { Registration }?
		if removedCbs then
			fireCallbacks(removedCbs, removed, posRemovedFrom)
		end

		return removed
	end
end

local FUNCTIONAL_KEYS: { [Key]: (Node) -> any } = {
	Changed = Changed,
	Insert = ArrayInsert,
	Remove = ArrayRemove,
	OnInsert = OnInsert,
	OnRemove = OnRemove,
	OnKeyAdded = OnKeyAdded,
	OnKeyRemoved = OnKeyRemoved,
}

meta.__index = function(value: Node, index: Key)
	local functionalKey = FUNCTIONAL_KEYS[index]
	if functionalKey then
		return functionalKey(value)
	end

	local raw = resolve(value)
	if type(raw) ~= "table" then
		error(`attempted to index '{rawget(value, KEY_KEY)}'({typeof(raw)}) with '{index}'({typeof(index)})`, 0)
	end

	local valueChildren = rawget(value, CHILDREN_KEY) :: Children?
	if valueChildren and valueChildren[index] ~= nil then
		return valueChildren[index]
	end

	-- Adding new child index
	local newChild = Value.new(raw :: any, index, value) :: Node
	if valueChildren then
		valueChildren[index] = newChild
	else
		rawset(value, CHILDREN_KEY, { [index] = newChild })
	end

	return newChild
end

meta.__call = function(value: Node, ...)
	if select("#", ...) == 0 then -- someValue()
		return resolve(value)
	end

	local parentValue = rawget(value, PARENT_KEY) :: Node?
	local key = rawget(value, KEY_KEY) :: Key
	local rawParent = if parentValue then resolve(parentValue) else rawget(value, CONTAINER_KEY) :: any
	if type(rawParent) ~= "table" then
		error(`attempted to set '{key}' but its parent is {typeof(rawParent)}`)
	end

	local raw = if key ~= nil then rawParent[key] else rawParent -- Root has no key
	local param, shouldReplicate = ...
	if type(param) == "function" then
		local new = (param :: any)(raw) -- someValue(fn(prev) return prev + 1 end)
		rawParent = if parentValue then resolve(parentValue) else rawParent -- fn may have replaced it
		rawParent[key] = new
	else
		rawParent[key] = param -- someValue(1)
	end

	local updatedRaw = rawParent[key]
	if rawget(value, CHILDREN_KEY) then -- both are no-ops on a leaf
		pruneChildren(value)
		sendChangedSignalToChildren(value, true)
	end
	fireChangeAndReplicate(value, raw, "set", shouldReplicate, updatedRaw)

	if updatedRaw == nil and parentValue and resolve(value) == nil and not hasCallbackDeep(value) then
		local siblings = rawget(parentValue, CHILDREN_KEY) :: Children?
		if siblings and siblings[key] == value then
			siblings[key] = nil
		end
	end

	return updatedRaw
end

type ArrayRemove<T> = (number?, boolean?) -> T
type ArrayInsert<T> = (T, number?, boolean?) -> ()
type OnArrayRemove<T> = ((T, number?) -> ()) -> () -> ()
type OnArrayInsert<T> = ((T, number?) -> ()) -> () -> ()
type Changed<T> = ((T, T, string?) -> ()) -> () -> ()
type OnKeyAdded<T> = ((string, T) -> ()) -> () -> ()
type OnKeyRemoved<T> = ((string, T) -> ()) -> () -> ()
type ValueMeta<T> = { Changed: Changed<T> }
type ValueDictMeta<T> = { OnKeyAdded: OnKeyAdded<T>, OnKeyRemoved: OnKeyRemoved<T> }
type ValueArrayMeta<T> = {
	Remove: ArrayRemove<T>,
	Insert: ArrayInsert<T>,
	OnRemove: OnArrayRemove<T>,
	OnInsert: OnArrayInsert<T>,
}
-- A function/table intersection narrows to nil in a truthiness check on waitForData.
-- Describe the actual callable table so the solver can refine Value<T>?.
type CallMeta<T> = { __call: (self: unknown, (T | (T) -> T)?, boolean?) -> T }
export type ValueBase<T> = setmetatable<ValueMeta<T>, CallMeta<T>>
export type Value<T> = ValueType<T>

-- selene: allow(undefined_variable)
type function ValueType(T: type)
	local node = types.newtable()
	local function addProperties(from: type)
		for key, prop in from:properties() do
			node:setproperty(key, prop.read)
		end
	end

	addProperties(ValueMeta(T))
	if T:is("table") then
		local indexer = T:indexer()
		if indexer and indexer.index:is("number") then -- { T }
			addProperties(ValueArrayMeta(indexer.readresult))
		elseif indexer then -- { [string]: T }
			addProperties(ValueDictMeta(indexer.readresult))
		else -- { a: x, b: y, c: z }
			addProperties(ValueDictMeta(types.any))
		end

		for key, prop in T:properties() do
			if prop.read then
				node:setproperty(key, ValueType(prop.read))
			end
		end
		if indexer then
			node:setindexer(indexer.index, ValueType(indexer.readresult))
		end
	end

	node:setmetatable(CallMeta(T))
	return node
end

function Value.new<T>(raw: T, key: Key?, parent: Node?, replicator: Replicator?): ValueType<T>
	local path: { Key }
	if parent then
		raw = rawget(parent, CONTAINER_KEY) :: any
		replicator = replicator or rawget(parent, REPLICATOR_KEY) :: Replicator?
		local parentPath = rawget(parent, PATH_KEY) :: { Key }
		path = table.create(#parentPath + 1) :: { Key }
		path[1] = key :: Key
		table.move(parentPath, 1, #parentPath, 2, path)
	else
		path = {}
	end

	local value = setmetatable({
		[KEY_KEY] = key,
		[PARENT_KEY] = parent,
		[CONTAINER_KEY] = raw, -- always the root's table
		[PATH_KEY] = path,
		[REPLICATOR_KEY] = replicator,
		[CHILDREN_KEY] = nil,
	}, meta)

	return value :: any
end

return Value
