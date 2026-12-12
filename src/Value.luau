local PARENT_KEY = "___P"
local KEY_KEY = "___K"
local CHILDREN_KEY = "___C"
local CONTAINER_KEY = "___X"
local REPLICATOR_KEY = "___R"
local PATH_KEY = "___W"
local CHANGED_KEY = "_ChangedCbs"
local ARRAY_INSERTED_KEY = "_OnInsertCbs"
local ARRAY_REMOVED_KEY = "_OnRemoveCbs"
local KEY_ADDED_KEY = "_OnKeyAddedCbs"
local KEY_REMOVED_KEY = "_OnKeyRemovedCbs"
local CALLBACK_KEYS = { CHANGED_KEY, ARRAY_INSERTED_KEY, ARRAY_REMOVED_KEY, KEY_ADDED_KEY, KEY_REMOVED_KEY }
local meta = {}
local Value = { shouldRecordPath = false }

-- The node's current raw value. Nodes hold the root table and their path (own key first), so
-- a replaced table in between can't leave stale nodes behind.
local function resolve(value: any): any
	local raw = rawget(value, CONTAINER_KEY)
	local path = rawget(value, PATH_KEY)
	for i = #path, 1, -1 do
		if type(raw) ~= "table" then
			return nil
		end

		raw = raw[path[i]]
	end

	return raw
end

local function hasCallbackDeep(value: any): boolean
	for _, key in CALLBACK_KEYS do
		if rawget(value, key) ~= nil then
			return true
		end
	end

	for _, childValue in rawget(value, CHILDREN_KEY) or {} do
		if hasCallbackDeep(childValue) then
			return true
		end
	end

	return false
end

-- Drops the nodes of keys that no longer exist, unless something listens to them.
local function pruneChildren(value: Value<any>)
	local children = rawget(value, CHILDREN_KEY) :: { [any]: any }?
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

type Registration = { callback: ((...any) -> ())? } -- callback is nil once disconnected

-- The lists are never changed in place, so this loop is safe while callbacks connect and
-- disconnect. New ones are called from the next change on.
local function fireCallbacks(registrations: { Registration }, ...)
	for _, registration in registrations do
		if registration.callback then
			task.spawn(registration.callback, ...)
		end
	end
end

local function sendChangedSignalToChildren(value: Value<any>, initial: boolean?)
	if not initial then
		local changedCbs = rawget(value, CHANGED_KEY) :: any
		if changedCbs then
			fireCallbacks(changedCbs, resolve(value))
		end
	end

	local childrenValues = rawget(value, CHILDREN_KEY)
	if not childrenValues then
		return
	end

	for _, childValue in table.clone(childrenValues) do
		sendChangedSignalToChildren(childValue)
	end
end

local function createCallbackFn(fnKey: string)
	return function(value: Value<any>)
		return function<T>(cb: (T) -> () -> ())
			-- The node may have been dropped with its key while the caller held on to it.
			local node: any = value
			local parent = rawget(node, PARENT_KEY)
			while parent do
				local siblings = rawget(parent, CHILDREN_KEY)
				if not siblings then
					siblings = {}
					rawset(parent, CHILDREN_KEY, siblings)
				end
				siblings[rawget(node, KEY_KEY)] = siblings[rawget(node, KEY_KEY)] or node
				node, parent = parent, rawget(parent, PARENT_KEY)
			end

			local registration: Registration = { callback = cb :: any }
			local current = rawget(value, fnKey) :: any
			local changedCbs = if current then table.clone(current) else {}
			table.insert(changedCbs, registration)
			rawset(value, fnKey, changedCbs)

			return function()
				if not registration.callback then
					return
				end

				registration.callback = nil
				local updatedCbs = rawget(value, fnKey) :: any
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

local function fireChangeAndReplicate<T>(
	value: Value<T>,
	prevRawValue: T?,
	replicateType: string?,
	forcedReplication: boolean?,
	...
)
	local shouldReplicate = forcedReplication ~= false
	local currentValue: any = value
	local prevKey = nil

	-- Replicate first: callbacks can write again, and the newer value has to be sent last.
	if shouldReplicate then
		local replicaterFn = rawget(value, REPLICATOR_KEY) :: any
		if replicaterFn then
			replicaterFn(replicateType, if Value.shouldRecordPath then rawget(value, PATH_KEY) else nil, ...)
		end
	end

	local immediateParentValue = rawget(value, PARENT_KEY) :: any
	if immediateParentValue ~= nil and replicateType == "set" then
		local key = rawget(value, KEY_KEY)
		local rawValue = resolve(value)

		if prevRawValue == nil and rawValue ~= nil then
			local keyAddedCbs = rawget(immediateParentValue, KEY_ADDED_KEY) :: any
			if keyAddedCbs then
				fireCallbacks(keyAddedCbs, key, rawValue)
			end
		elseif prevRawValue ~= nil and rawValue == nil then
			local keyRemovedCbs = rawget(immediateParentValue, KEY_REMOVED_KEY) :: any
			if keyRemovedCbs then
				fireCallbacks(keyRemovedCbs, key, prevRawValue)
			end
		end
	end

	repeat
		local changedCbs = rawget(currentValue, CHANGED_KEY) :: any
		if changedCbs then
			fireCallbacks(changedCbs, resolve(currentValue), prevRawValue, prevKey)
		end

		prevKey = rawget(currentValue, KEY_KEY)
		currentValue = rawget(currentValue, PARENT_KEY) :: any
	until currentValue == nil
end

local function ArrayInsert<T>(value: Value<any>)
	return function(item: T, pos: number?, shouldReplicate: boolean?)
		local raw = value()
		local posInsertedAt = pos or #raw + 1
		table.insert(raw, posInsertedAt, item)

		pruneChildren(value)
		fireChangeAndReplicate(value, nil, "insert", shouldReplicate, item, pos)

		local insertedCbs = rawget(value, ARRAY_INSERTED_KEY)
		if insertedCbs then
			fireCallbacks(insertedCbs, item, posInsertedAt)
		end
	end
end

local function ArrayRemove<T>(value: Value<any>)
	return function(pos: number?, shouldReplicate: boolean?)
		local raw = value()
		local posRemovedFrom = pos or #raw
		local removed = table.remove(raw, pos)
		pruneChildren(value)
		fireChangeAndReplicate(value, nil, "remove", shouldReplicate, pos)

		local removedCbs = rawget(value, ARRAY_REMOVED_KEY)
		if removedCbs then
			fireCallbacks(removedCbs, removed, posRemovedFrom)
		end

		return removed
	end
end

local FUNCTIONAL_KEYS = {
	Changed = Changed,
	Insert = ArrayInsert,
	Remove = ArrayRemove,
	OnInsert = OnInsert,
	OnRemove = OnRemove,
	OnKeyAdded = OnKeyAdded,
	OnKeyRemoved = OnKeyRemoved,
}

meta.__index = function(value: Value<any>, index: string)
	local functionalKey = FUNCTIONAL_KEYS[index]
	if functionalKey then
		return functionalKey(value)
	end

	local raw = resolve(value)
	if type(raw) ~= "table" then
		error(`attempted to index '{rawget(value, KEY_KEY)}'({typeof(raw)}) with '{index}'({typeof(index)})`, 0)
	end

	local valueChildren = rawget(value, CHILDREN_KEY) :: any
	if valueChildren and valueChildren[index] ~= nil then
		return valueChildren[index]
	end

	-- Adding new child index
	local newChild = Value.new(raw, index, value)
	if not valueChildren then
		valueChildren = {}
		rawset(value, CHILDREN_KEY, valueChildren)
	end
	valueChildren[index] = newChild

	return newChild
end

meta.__call = function(value: Value<any>, ...)
	if select("#", ...) == 0 then -- someValue()
		return resolve(value)
	end

	local parentValue = rawget(value, PARENT_KEY)
	local key = rawget(value, KEY_KEY) :: any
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
		local siblings = rawget(parentValue, CHILDREN_KEY)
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
export type ValueBase<T> = (((T | (T) -> T)?, boolean?) -> T) & ValueMeta<T>
type ValueArrayBase<T, U> = ValueBase<T> & ValueArrayMeta<U>
export type Value<T> = ValueType<T>

-- selene: allow(undefined_variable)
type function ValueType(T)
	local base = ValueBase(T)
	if not T:is("table") then
		return base
	end

	local indexer = T:indexer()
	if indexer then -- { [string]: T } or { any }
		local new = types.newtable()
		local index = indexer.index
		local result = indexer.readresult
		local valueBase = if index:is("number")
			then ValueArrayBase(T, result)
			else types.intersectionof(ValueDictMeta(result), base)

		new:setindexer(index, ValueType(result))
		return types.intersectionof(valueBase, new)
	else -- { a: x, b: y, c: z }
		local children = types.newtable()
		for key, prop in T:properties() do
			children:setproperty(key, ValueType(prop.read))
		end

		return types.intersectionof(base, children, ValueDictMeta(types.any))
	end
end

function Value.new<T>(raw: T, key: string?, parent: Value<any>?, replicator: (({ string }, any?) -> ())?): ValueType<T>
	local path = {}
	if parent then
		raw = rawget(parent :: any, CONTAINER_KEY) :: any
		replicator = replicator or rawget(parent :: any, REPLICATOR_KEY) :: any
		path = { key }
		table.move(rawget(parent :: any, PATH_KEY) :: any, 1, #rawget(parent :: any, PATH_KEY), 2, path)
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
