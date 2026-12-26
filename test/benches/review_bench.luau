--!strict
--!optimize 2

-- A/B bench of Value: upstream 1.0.5 (test/upstream) vs src, medians. From the repo root:
-- `lune run test/benches/review_bench [case filter]`; BASE=<dir> compares against another
-- copy of src. The save is a typical one: 200 inventory items with nested tables.

local process = require("@lune/process")
local H = require("../harness")
local function load(dir: string)
	return H.require(H.tree(`{dir}/Value.luau`, "Value"))
end
local base, now = load(process.env.BASE or "test/upstream"), load("src")
base.shouldRecordPath, now.shouldRecordPath = true, true

local N = 10000
local function noop() end
local function save()
	local data = { coins = 5, settings = { music = true, sfx = { volume = 1 } }, items = {}, list = {} }
	for i = 1, 200 do
		data.items[`item{i}`] = { name = "Sword", count = i, meta = { level = i, tags = { "a", "b" } } }
		data.list[i] = i
	end
	return data
end
local function value(Value: any)
	return Value.new(save(), nil, nil, noop)
end
local function watched(Value: any)
	local v = value(Value)
	v.Changed(noop)
	v.items.Changed(noop)
	v.items.item5.Changed(noop)
	v.items.item5.meta.level.Changed(noop)
	v.coins.Changed(noop)
	return v
end

H.bench(base, now, {
	{
		"create from a save x20",
		function()
			local saves = {}
			for i = 1, 20 do
				saves[i] = save()
			end
			return saves
		end,
		function(Value, saves)
			for _, data in saves do
				Value.new(data, nil, nil, noop)
			end
		end,
	},
	{
		"read depth 1",
		value,
		function(_, v)
			for _ = 1, N do
				v.coins()
			end
		end,
	},
	{
		"read depth 4",
		value,
		function(_, v)
			for _ = 1, N do
				v.items.item5.meta.level()
			end
		end,
	},
	{
		"read held node, depth 4",
		function(Value)
			return value(Value).items.item5.meta.level
		end,
		function(_, node)
			for _ = 1, N do
				node()
			end
		end,
	},
	{
		"write depth 1",
		watched,
		function(_, v)
			for i = 1, N do
				v.coins(i)
			end
		end,
	},
	{
		"write depth 4",
		watched,
		function(_, v)
			for i = 1, N do
				v.items.item5.meta.level(i)
			end
		end,
	},
	{
		"write held node, no listeners",
		function(Value)
			return value(Value).items.item5.meta.level
		end,
		function(_, node)
			for i = 1, N do
				node(i)
			end
		end,
	},
	{
		"update items after reading 200 counts",
		function(Value)
			local v = value(Value)
			for i = 1, 200 do
				v.items[`item{i}`].count()
			end
			return v
		end,
		function(_, v)
			for i = 1, 50 do
				v.items(function(items)
					items.item7.count = i
					return items
				end)
			end
		end,
	},
	{
		"update items dictionary (mutate+return)",
		watched,
		function(_, v)
			for i = 1, 200 do
				v.items(function(items)
					items.item7.count = i
					return items
				end)
			end
		end,
	},
	{
		"add and remove a dictionary key",
		watched,
		function(_, v: any)
			for i = 1, 1000 do
				v.items[`new{i}`]({ name = "x" })
				v.items[`new{i}`](nil)
			end
		end,
	},
	{
		"array insert+remove, 200 items",
		watched,
		function(_, v)
			for i = 1, 1000 do
				v.list.Insert(i)
				v.list.Remove(1)
			end
		end,
	},
	{
		"connect+disconnect Changed",
		value,
		function(_, v)
			for _ = 1, N do
				v.coins.Changed(function() end)()
			end
		end,
	},
}, 15)
