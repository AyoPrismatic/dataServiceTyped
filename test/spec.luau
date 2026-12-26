--!strict
--!optimize 2

-- lihfolk-ignore-file: datastore-no-pcall, datastore-setasync-player
-- (the calls go to the fake cloud, and an unexpected error must fail the test)
-- DataServiceTyped spec. Run from the repo root after `wally install`: `lune run test/spec`
-- (optional arg: id filter). There is no upstream suite. Part one covers Value alone, part
-- two runs server and client together with the real Signal, Networker and ProfileStore
-- packages on a fake cloud. Results by id go to test/tests.json.

local fs = require("@lune/fs")
local H = require("./harness")
local Cloud = require("./cloud")
local test, eq, deepEq, throws = H.test, H.eq, H.deepEq, H.throws
local task, S = H.task, H.scheduler
H.options.maxSteps = 60000

local function installed(root: string, name: string)
	for _, folder in fs.readDir(root) do
		if string.find(folder, `_{name}@`, 1, true) then
			return H.load(`{root}/{folder}/{name}`)
		end
	end
	error(`run wally install: {name} not found`)
end
local specs = {
	signal = installed("Packages/_Index", "signal"),
	networker = installed("Packages/_Index", "networker"),
	profileStore = installed("ServerPackages/_Index", "profilestore"),
	src = H.load("src"),
}

-- Value -------------------------------------------------------------------------

local Value = H.require(H.build(specs.src.children.Value, "Value"))
local function recorder()
	local log = {}
	return log,
		function(...)
			local entry = { ... }
			for i = 1, select("#", ...) do
				entry[i] = if entry[i] == nil then "nil" else entry[i]
			end
			table.insert(log, entry)
		end
end
local function value(raw: any, replicator: ((...any) -> ())?): any
	return Value.new(raw, nil, nil, replicator)
end

test("value/get-set-update", function()
	local v = value({ coins = 5, nested = { a = 1, list = { 1, 2 } } })
	eq(v.coins(), 5)
	eq(v.nested.a(), 1)
	eq(v.nested.list[2](), 2)
	eq(v.coins(7), 7)
	eq(v().coins, 7)
	eq(
		v.coins(function(prev: number)
			return prev + 1
		end),
		8
	)
	eq(v.missing(), nil)
	v.missing("now")
	eq(v().missing, "now")
	v.missing(nil)
	eq(v().missing, nil)
	v.flag(false)
	eq(v().flag, false)
end)

test("value/raw-table-is-shared-not-copied", function()
	local raw = { a = { b = 1 } }
	local v = value(raw)
	v.a.b(2)
	eq(raw.a.b, 2)
	raw.a.b = 3
	eq(v.a.b(), 3)
	eq(v.a(), raw.a)
end)

test("value/indexing-a-non-table-errors", function()
	throws(function()
		return value({ a = 5 }).a.b
	end, "attempted to index 'a'%(number%) with 'b'%(string%)")
end)

test("value/changed-arguments", function()
	local v = value({ a = { b = { c = 1 } }, other = 1 })
	local log, rec = recorder()
	v.a.b.c.Changed(function(...)
		rec("c", ...)
	end)
	v.a.b.Changed(function(new, prev, key)
		rec("b", new.c, prev, key)
	end)
	v.a.Changed(function(new, prev, key)
		rec("a", new.b.c, prev, key)
	end)
	v.Changed(function(new, prev, key)
		rec("root", new.a.b.c, prev, key)
	end)
	v.a.b.c(2)
	deepEq(log, { { "c", 2, 1, "nil" }, { "b", 2, 1, "c" }, { "a", 2, 1, "b" }, { "root", 2, 1, "a" } })
	table.clear(log)
	v.other(5)
	deepEq(log, { { "root", 2, 1, "other" } })
end)

test("bug/replacing-a-table-fires-its-children", function()
	local v = value({ a = { b = { c = 1 } } })
	local log, rec = recorder()
	v.a.b.Changed(function(new)
		rec("b", new.c)
	end)
	v.a.b.c.Changed(function(new)
		rec("c", new)
	end)
	v.a({ b = { c = 2 } })
	table.sort(log, function(x: { any }, y: { any })
		return x[1] < y[1]
	end)
	deepEq(log, { { "b", 2 }, { "c", 2 } })
end)

test("value/disconnect", function()
	local v, n = value({ a = 1 }), 0
	local off = v.a.Changed(function()
		n += 1
	end)
	v.a.Changed(function()
		n += 10
	end)
	v.a(2)
	eq(n, 11)
	off()
	off()
	v.a(3)
	eq(n, 21)
end)

test("bug/disconnect-twice-keeps-the-other-registration", function()
	local v, n = value({ a = 1 }), 0
	local function count()
		n += 1
	end
	local first, second = v.a.Changed(count), v.a.Changed(count)
	v.a(2)
	eq(n, 2)
	first()
	first()
	v.a(3)
	eq(n, 3)
	second()
	v.a(4)
	eq(n, 3)
	v.a.Changed(count)
	v.a(5)
	eq(n, 4)
end)

test("value/arrays", function()
	local v = value({ list = { 10, 20 } })
	local log, rec = recorder()
	v.list.OnInsert(function(...)
		rec("insert", ...)
	end)
	v.list.OnRemove(function(...)
		rec("remove", ...)
	end)
	local changes = 0
	v.list.Changed(function()
		changes += 1
	end)
	v.list.Insert(30)
	v.list.Insert(15, 2)
	deepEq(v.list(), { 10, 15, 20, 30 })
	eq(v.list[2](), 15)
	eq(v.list.Remove(1), 10)
	eq(v.list.Remove(), 30)
	deepEq(v.list(), { 15, 20 })
	deepEq(log, { { "insert", 30, 3 }, { "insert", 15, 2 }, { "remove", 10, 1 }, { "remove", 30, 3 } })
	eq(changes, 4)
end)

test("value/dictionary-keys", function()
	local v = value({ items = { a = 1 } })
	local log, rec = recorder()
	local off = v.items.OnKeyAdded(function(...)
		rec("added", ...)
	end)
	v.items.OnKeyRemoved(function(...)
		rec("removed", ...)
	end)
	v.items.b(2)
	v.items.b(3)
	v.items.a(nil)
	off()
	v.items.c(1)
	deepEq(log, { { "added", "b", 2 }, { "removed", "a", 1 } })
end)

test("value/replication", function()
	Value.shouldRecordPath = true
	local log = {}
	local v = value({ a = { b = { c = 1 } }, list = { 1 } }, function(kind, path, ...)
		table.insert(log, { kind, table.clone(path), select("#", ...), ... })
	end)
	v.a.b.c(2)
	v.a.b.c(function(prev: number)
		return prev + 1
	end)
	v.a.b.c(4, false)
	v.a.b.c(nil)
	v.list.Insert(5)
	v.list.Insert(6, 1)
	v.list.Insert(7, nil, false)
	v.list.Remove(1)
	v.list.Remove(1, false)
	Value.shouldRecordPath = false
	deepEq(log, {
		{ "set", { "c", "b", "a" }, 1, 2 },
		{ "set", { "c", "b", "a" }, 1, 3 },
		{ "set", { "c", "b", "a" }, 1 },
		{ "insert", { "list" }, 2, 5 },
		{ "insert", { "list" }, 2, 6, 1 },
		{ "remove", { "list" }, 1, 1 },
	})
end)

test("value/callback-errors-and-yields-are-isolated", function()
	local v, n = value({ a = 1 }), 0
	v.a.Changed(function()
		error("boom")
	end)
	v.a.Changed(function()
		task.wait(1)
		n += 1
	end)
	v.a.Changed(function()
		n += 1
	end)
	v.a(2)
	eq(n, 1)
	eq(#H.takeErrors(), 1)
	task.wait(2)
	eq(n, 2)
end)

-- Seeded random writes against plain tables, through fresh and through held nodes.
for seed = 1, 10 do
	test(`value/fuzz-leaf-writes-{seed}`, function()
		local x = seed * 7919
		local function rand(n: number): number
			x = (x * 1103515245 + 12345) % 2147483648
			return (x // 65536) % n + 1
		end
		local function make(depth: number): { [string]: any }
			local t = {}
			for i = 1, 3 do
				t[`k{i}`] = if depth == 0 then rand(100) else make(depth - 1)
			end
			return t
		end
		local raw = make(2)
		local model = Cloud.copy(raw)
		local v = value(raw)
		local last
		v.Changed(function()
			last = true
		end)
		for _ = 1, 300 do
			local a, b, c = `k{rand(3)}`, `k{rand(3)}`, `k{rand(4)}`
			local new = if rand(5) == 1 then nil else rand(1000)
			last = nil
			v[a][b][c](new)
			model[a][b][c] = new
			eq(last, true)
			eq(v[a][b][c](), new)
		end
		deepEq(v(), model)
	end)
end

test("bug/no-stale-tables-after-replacing-a-parent", function()
	local v = value({ a = { b = { c = 1 } } })
	local held = v.a.b.c
	v.a({ b = { c = 2 } })
	eq(held(), 2)
	eq(v.a.b.c(), 2)
	v.a.b.c(9)
	eq(v().a.b.c, 9)
	v.a(nil)
	eq(held(), nil)
	v.a({ b = { c = 3 } })
	eq(held(), 3)
end)

test("bug/changed-inside-callbacks", function()
	local v, log = value({ a = 1 }), {} :: { number | string }
	local off
	off = v.a.Changed(function()
		off()
		table.insert(log, 1)
	end)
	v.a.Changed(function()
		table.insert(log, 2)
	end)
	local offLast
	v.a.Changed(function()
		offLast()
		v.a.Changed(function()
			table.insert(log, "new")
		end)
	end)
	offLast = v.a.Changed(function()
		table.insert(log, 4)
	end)
	v.a(2)
	deepEq(log, { 1, 2 })
end)

test("bug/insert-position-of-duplicates", function()
	local v, at = value({ list = { 5, 7 } }), nil
	v.list.OnInsert(function(_, position)
		at = position
	end)
	v.list.Insert(5)
	eq(at, 3)
end)

test("bug/nested-callbacks-survive-a-missing-key", function()
	local v, got = value({ a = { item = { level = 1 } } }), {}
	v.a.item.level.Changed(function(new)
		table.insert(got, new or "nil")
	end)
	v.a({})
	v.a({ item = { level = 2 } })
	v.a.item.level(3)
	deepEq({ got[#got - 1], got[#got] }, { 2, 3 })
end)

test("value/write-event-order", function()
	local log, rec = recorder()
	local function on(name)
		return function(...)
			rec(name, ...)
		end
	end
	local function changed(name)
		return function(_, ...) -- previous value and key, without the new value
			rec(name, ...)
		end
	end
	local v = value({ bag = { n = 1 }, list = { 1 } }, function(kind)
		rec("send", kind)
	end)
	v.Changed(changed("root"))
	v.bag.Changed(changed("bag"))
	v.bag.n.Changed(on("n"))
	v.bag.OnKeyAdded(on("added"))
	v.bag.OnKeyRemoved(on("removed"))
	v.list.Changed(changed("list"))
	v.list.OnInsert(on("inserted"))
	v.list.OnRemove(on("taken"))
	local function expect(expected)
		deepEq(log, expected)
		table.clear(log)
	end
	v.bag({ n = 2 }) -- descendants fire before the send, and only get the new value
	expect({ { "n", 2 }, { "send", "set" }, { "bag", { n = 1 }, "nil" }, { "root", { n = 1 }, "bag" } })
	v.bag.x(3)
	expect({ { "send", "set" }, { "added", "x", 3 }, { "bag", "nil", "x" }, { "root", "nil", "bag" } })
	v.bag.x(nil)
	expect({ { "send", "set" }, { "removed", "x", 3 }, { "bag", 3, "x" }, { "root", 3, "bag" } })
	v.bag(nil)
	expect({ { "n", "nil" }, { "send", "set" }, { "bag", { n = 2 }, "nil" }, { "root", { n = 2 }, "bag" } })
	v.list.Insert(2)
	expect({ { "send", "insert" }, { "list", "nil", "nil" }, { "root", "nil", "list" }, { "inserted", 2, 2 } })
	v.list.Remove(1)
	expect({ { "send", "remove" }, { "list", "nil", "nil" }, { "root", "nil", "list" }, { "taken", 1, 1 } })
end)

test("value/callbacks-connected-mid-write-see-that-write", function()
	local log, rec = recorder()
	local v
	v = value({ a = { b = 1 } }, function()
		v.a.Changed(function(new)
			rec("from-replicator", new.b)
		end)
	end)
	v.a.b(function(prev: number) -- nothing listens yet when the write starts
		v.a.b.Changed(function(new, old)
			rec("from-updater", new, old)
			v.Changed(function()
				rec("from-callback")
			end)
		end)
		return prev + 1
	end)
	deepEq(log, { { "from-updater", 2, 1 }, { "from-replicator", 2 }, { "from-callback" } })
end)

test("value/subscribe-during-parent-replacement", function()
	local v = value({ items = { apple = { count = 1 } } })
	local held = v.items.apple.count
	v.items({ apple = { count = 2 } })
	eq(held(), 2)

	local log, rec = recorder()
	local off: () -> ()
	v.items(function()
		off = held.Changed(rec)
		return { apple = { count = 3 } }
	end)
	off()
	v.items({ apple = { count = 4 } })
	v.items.apple.Changed(function()
		held.Changed(rec)
	end)
	v.items({ apple = { count = 5 } })
	deepEq(log, { { 3 }, { 5 } })
end)

test("value/reentrant-writes", function()
	-- unobserved: applied before it is sent, newer value sent last
	local sent, u = {}, nil
	u = value({ n = 0 }, function(_, _, new)
		table.insert(sent, { new, u.n() })
		if new == 1 then
			u.n(2)
		end
	end)
	eq(u.n(1), 1) -- a write returns what it wrote, whoever wrote after it
	eq(u.n(), 2)
	deepEq(sent, { { 1, 1 }, { 2, 2 } })
	u.n.Changed(function(new)
		if new == 3 then
			u.n(4)
		end
	end)
	eq(u.n(3), 3)
	eq(u.n(), 4)

	-- observed: the outer write's callbacks run afterwards and see the newest value
	local log, rec = recorder()
	local v
	v = value({ items = {} }, function(_, _, new)
		rec("send", new)
		if new == 1 then
			v.items.x(2)
		end
	end)
	v.items.OnKeyAdded(function(...)
		rec("added", ...)
	end)
	v.items.x.Changed(function(new, prev)
		rec("x", new, prev)
	end)
	v.items.x(1)
	deepEq(log, { { "send", 1 }, { "send", 2 }, { "x", 2, 1 }, { "added", "x", 2 }, { "x", 2, "nil" } })
end)

test("value/post-replication-read-without-listeners", function()
	local log, rec = recorder()
	local raw: { x: number? } = { x = 1 }
	local v = value(raw, function()
		rec("send")
		setmetatable(raw, {
			__index = function(_, key)
				rec("read", key)
				return 2
			end,
		})
		raw.x = nil
	end)
	eq(v.x(3), 3)
	deepEq(log, { { "send" }, { "read", "x" } })
end)

test("value/key-restored-during-replication", function()
	local log, rec = recorder()
	local v
	v = value({ x = true }, function(_, _, new)
		rec("send", new)
		if new == nil then
			v.x(false)
		end
	end)
	v.OnKeyAdded(function(...)
		rec("added", ...)
	end)
	v.OnKeyRemoved(function(...)
		rec("removed", ...)
	end)
	v.x(nil)
	eq(v.x(), false)
	deepEq(log, { { "send", "nil" }, { "send", false }, { "added", "x", false } })
end)

test("value/unobserved-writes", function()
	local sent = 0
	local v = value({ a = { b = 1, c = {} }, list = { { n = 1 } } }, function()
		sent += 1
	end)
	-- nodes made by reading are still dropped with their keys
	local held = v.a.b
	local _, _ = v.a.c.d, v.list[1].n
	v.a({})
	v.list.Remove()
	eq(next(rawget(v.a, "___C")), nil)
	eq(next(rawget(v.list, "___C")), nil)
	held(2)
	eq(v().a.b, 2)

	v.a(5)
	local before = sent
	throws(function()
		held(3)
	end, "attempted to set 'b' but its parent is number")
	eq(v().a, 5)
	eq(sent, before)

	-- listeners added after those writes, removed, and added again
	v.a({ b = 1 })
	local log, rec = recorder()
	local off = held.Changed(function(new)
		rec("b", new)
	end)
	v.list.Changed(function()
		rec("list")
	end)
	v.a({ b = 2 })
	off()
	off()
	v.a({ b = 3 })
	v.list.Insert({ n = 2 })
	held.Changed(function(new)
		rec("again", new)
	end)
	v.a({ b = 4 })
	deepEq(log, { { "b", 2 }, { "list" }, { "again", 4 } })
end)

-- Service -----------------------------------------------------------------------

local Players = H.services.Players
local template = { coins = 5, list = {}, nested = { a = { b = 1 } } }

type Settings = { [string]: any }
type TestServer = Cloud.Server & { data: any, service: any, store: any, client: () -> any }

local function world(options: Settings?, cloudOptions: Settings?)
	for _, player in Players:GetPlayers() do
		player:Destroy()
	end
	H.data[Players].events = {}
	local w = { cloud = Cloud.new(cloudOptions) }
	Cloud.pump(w.cloud)
	function w.open(jobId: string, extra: Settings?)
		local server = Cloud.server(w.cloud, jobId) :: TestServer
		local folder = H.instance("Folder", "Packages")
		H.build(specs.signal, "Signal", folder)
		local networker = H.build(specs.networker, "Networker", folder)
		H.build(specs.profileStore, "ProfileStore", folder)
		local config: Settings = table.clone(options or {})
		config.template = config.template or Cloud.copy(template)
		for k, v in extra or {} do
			config[k] = v
		end
		H.env.server, H.env.client = true, false
		server.data = server.run(function()
			return H.require(H.build(specs.src, "dataservice", folder))(config)
		end).server
		server.service = server.data.Service
		server.store = server.service.playerStore
		function server.client()
			local clientFolder = H.instance("Folder", "ClientPackages")
			H.module("Signal", clientFolder, function()
				return H.require(folder.Signal)
			end)
			H.module("Networker", clientFolder, function()
				return H.require(networker)
			end)
			H.env.server, H.env.client = false, true
			local result = server.run(function()
				return H.require(H.build(specs.src, "dataservice", clientFolder))
			end)({ template = config.template }).client
			H.env.server, H.env.client = true, true
			return result
		end
		return server
	end
	w.server = w.open("a")
	return w
end
local function join(name: string?, userId: number?)
	local player = H.join(name or "Me", userId or 1)
	H.localPlayer = player
	return player
end
local function key(player: H.FakeInstance)
	return `PLAYER_{player.UserId}`
end
local function kicked(player: H.FakeInstance)
	return H.data[player].kicked
end

test("service/join-replicate-leave", function()
	local w = world()
	local me = join()
	task.wait(1)
	local data = w.server.data[me]
	local client = w.server.client()
	eq(client.coins(), 5)
	local log = {}
	client.coins.Changed(function(new, prev)
		table.insert(log, { new, prev })
	end)
	data.coins(10)
	data.nested.a.b(2)
	data.nested({ a = { b = 3 } })
	data.list.Insert("x")
	data.list.Insert("y", 1)
	data.list.Remove()
	data.coins(11, false)
	deepEq(log, { { 10, 5 } })
	eq(client.coins(), 10)
	deepEq(client(), { coins = 10, list = { "y" }, nested = { a = { b = 3 } } })
	H.leave(me)
	task.wait(1)
	eq(w.server.data[me], nil)
	eq(w.server.service:getProfile(me), nil)
	local raw = w.cloud.raw("Default", key(me))
	deepEq(raw.Data, { coins = 11, list = { "y" }, nested = { a = { b = 3 } } })
	eq(raw.MetaData.ActiveSession, nil)
	deepEq(raw.UserIds, { 1 })
end)

test("service/client-preview-uses-template", function()
	local w = world()
	H.env.running = false
	local client = w.server.client()
	H.env.running = true
	deepEq(client(), template)
end)

test("service/replicate-numeric-path", function()
	local w = world()
	local me = join()
	task.wait(1)
	local client = w.server.client()
	local list = w.server.data[me].list
	list.Insert({ count = 1 })
	local held = client.list[1].count
	list[1].count(2)
	eq(held(), 2)
	list.Insert({ count = 3 }, 1)
	eq(held(), 3)
	list[2].count(4)
	eq(client.list[2].count(), 4)
end)

test("service/replicate-only-to-owner", function()
	local w = world()
	local me = join()
	task.wait(1)
	local client = w.server.client()
	local before = #H.remoteLog
	local other = H.join("Other", 2)
	task.wait(1)
	w.server.data[other].coins(17)
	eq(#H.remoteLog, before + 2)
	eq(H.remoteLog[before + 1].player, other)
	eq(H.remoteLog[before + 2].player, other)
	eq(client.coins(), 5)
	w.server.data[me].coins(12)
	eq(client.coins(), 12)
	eq(w.server.data[other].coins(), 17)
end)

test("service/client-writes-stay-local", function()
	local w = world()
	local me = join()
	task.wait(1)
	local client = w.server.client()
	client.coins(99)
	eq(client.coins(), 99)
	eq(w.server.data[me].coins(), 5)
end)

test("service/clients-cannot-call-the-server", function()
	local w = world()
	local me = join()
	task.wait(1)
	local container = w.server.service.networker.remotes
	container.RemoteEvent:FireServer("resetData", me)
	container.RemoteEvent:FireServer("_playerRemoving", me)
	eq(container.RemoteFunction:InvokeServer("getProfile", me), nil)
	eq(w.server.data[me].coins(), 5)
end)

test("service/players-already-in-game", function()
	local w = world()
	local me = H.player("Early", 7)
	local other = w.open("b")
	task.wait(1)
	eq(other.data[me].coins(), 5)
end)

test("service/on-player-init-and-reconcile", function()
	local w = world()
	function w.server.service:onPlayerInit(_, data: { joins: number? })
		data.joins = (data.joins or 0) + 1
	end
	w.cloud.put("Default", "PLAYER_1", {
		Data = { coins = 3 },
		MetaData = { ProfileCreateTime = 0, SessionLoadCount = 1, MetaTags = {} },
		GlobalUpdates = { 0, {} },
	})
	local me = join()
	task.wait(1)
	deepEq(w.server.data[me](), { coins = 3, joins = 1, list = {}, nested = { a = { b = 1 } } })
	eq(w.server.client().joins(), 1)
end)

test("service/wait-for-data", function()
	local w = world()
	local me = join()
	local got = {}
	for i = 1, 2 do
		task.spawn(function()
			got[i] = w.server.service:waitForData(me)
		end)
	end
	eq(got[1], nil)
	task.wait(1)
	eq(got[1], w.server.data[me])
	eq(got[2], got[1])
	eq(w.server.service:waitForData(me), got[1])
	eq(next(w.server.service._waitSignals), nil)
	eq(#S.warnings, 0)
end)

test("service/removing-callbacks", function()
	local w = world()
	local log = {}
	local off = w.server.service:addPlayerRemovingCallback(function()
		table.insert(log, "off")
	end)
	w.server.service:addPlayerRemovingCallback(function()
		error("boom")
	end)
	w.server.service:addPlayerRemovingCallback(function(player, data)
		table.insert(log, player.Name)
		data.coins = 77
	end)
	off()
	off()
	local me = join()
	task.wait(1)
	H.leave(me)
	task.wait(1)
	deepEq(log, { "Me" })
	eq(#S.warnings, 1)
	eq(w.cloud.raw("Default", key(me)).Data.coins, 77)
end)

test("service/global-messages", function()
	local w = world()
	local log = {}
	w.server.service:addGlobalCallback("Gift", function(player, data)
		table.insert(log, { player.Name, data.amount })
		return data.keep ~= true
	end)
	throws(function()
		w.server.service:addGlobalCallback("Gift", function() end)
	end, "Global callback already exists for key: Gift")
	eq(w.server.service:sendGlobalMessage("Gift", 1, { amount = 1 }), true)
	local me = join()
	task.wait(1)
	w.server.service:sendGlobalMessage("Gift", 1, { amount = 2 })
	task.wait(1)
	w.server.service:sendGlobalMessage("Gift", 1, { amount = 3, keep = true })
	task.wait(1)
	w.server.service:sendGlobalMessage("Late", 1, { amount = 4 })
	task.wait(1)
	w.server.service:addGlobalCallback("Late", function(_, data)
		table.insert(log, { "late", data.amount })
	end)
	deepEq(log, { { "Me", 1 }, { "Me", 2 }, { "Me", 3 }, { "late", 4 } })
	H.leave(me)
	task.wait(1)
	local left = w.cloud.raw("Default", key(me)).GlobalUpdates[2]
	eq(#left, 1)
	eq(left[1][2].data.amount, 3)
end)

test("service/session-taken-by-another-server", function()
	local w = world()
	local me = join()
	task.wait(1)
	w.server.data[me].coins(50)
	local Other = Cloud.server(w.cloud, "b")
	local folder = H.instance("Folder", "Packages")
	local store = Other.run(function()
		return H.require(H.build(specs.profileStore, "ProfileStore", folder))
	end).New("Default", template)
	eq(store:StartSessionAsync(key(me)).Data.coins, 50)
	eq(kicked(me), "Profile session end - Please rejoin")
end)

test("service/reset-data", function()
	local w = world()
	local me = join()
	task.wait(1)
	w.server.data[me].coins(50)
	w.server.service:resetData(me)
	task.wait(1)
	eq(w.cloud.raw("Default", key(me)), nil)
	eq(kicked(me) ~= nil, true)
	local again = join("Me", 1)
	task.wait(1)
	eq(w.server.data[again].coins(), 5)
end)

test("service/option-reset-data", function()
	local w = world({ resetData = true })
	w.cloud.put("Default", "PLAYER_1", {
		Data = { coins = 3 },
		MetaData = { ProfileCreateTime = 0, SessionLoadCount = 1, MetaTags = {} },
		GlobalUpdates = { 0, {} },
	})
	local me = join()
	task.wait(1)
	eq(w.server.data[me].coins(), 5)
end)

test("service/option-mock-store-prefix-and-index", function()
	local w = world({ useMock = true })
	local me = join()
	task.wait(1)
	w.server.data[me].coins(6)
	H.leave(me)
	task.wait(1)
	eq(next(w.cloud.stores), nil)
	w = world({ profileStoreIndex = "Public", profileStoreDataPrefix = "P_" })
	me = join()
	task.wait(1)
	eq(w.cloud.raw("Public", "P_1").Data.coins, 5)
	eq(w.server.service:asyncGetProfile(1).Data.coins, 5)
	eq(w.server.service:asyncGetProfile(2), nil)
end)

test("service/option-viewed-user-and-dont-save", function()
	for _, options in { { viewedUserId = 9 }, { dontSave = true, overridenUserId = 9 } } do
		local w = world(options)
		local stored = {
			Data = { coins = 3, list = {}, nested = { a = { b = 1 } } },
			MetaData = { ProfileCreateTime = 0, SessionLoadCount = 1, MetaTags = {} },
			GlobalUpdates = { 0, {} },
		}
		w.cloud.put("Default", "PLAYER_9", stored)
		local me = join()
		task.wait(1)
		w.server.data[me].coins(100)
		H.leave(me)
		task.wait(1)
		deepEq(w.cloud.raw("Default", "PLAYER_9"), stored)
	end
end)

test("bug/failed-load-kicks-the-player", function()
	world({ dontSave = true }) -- GetAsync returns nil for a key that does not exist
	local me = join()
	task.wait(1)
	eq(kicked(me), "Profile load fail - Please rejoin")
	world(nil, {
		fail = function()
			return "down"
		end,
	})
	me = join()
	task.wait(10)
	H.leave(me)
	task.wait(30)
	eq(#H.takeErrors(), 0)
end)

test("service/failed-read-after-departure", function()
	local w = world({ dontSave = true }, { latency = 1 })
	local me = join()
	H.leave(me)
	task.wait(3)
	eq(kicked(me), nil)
	eq(w.server.data[me], nil)
	eq(w.server.service._loadingPlayers[me], nil)
end)

test("bug/leaving-while-loading", function()
	local w = world()
	local me = join()
	H.leave(me)
	task.wait(2)
	eq(w.server.data[me], nil)
	local raw = w.cloud.raw("Default", key(me))
	eq(raw and raw.MetaData.ActiveSession, nil)
end)

test("bug/leaving-during-on-player-init", function()
	local w = world()
	function w.server.service:onPlayerInit()
		task.wait(1)
	end
	local me = join()
	task.wait(0.5)
	H.leave(me)
	task.wait(2)
	eq(w.server.data[me], nil)
	eq(w.cloud.raw("Default", key(me)).MetaData.ActiveSession, nil)
end)

test("bug/wait-for-data-when-the-player-leaves", function()
	local w = world(nil, { latency = 5 })
	local me = join()
	local result = "waiting"
	task.spawn(function()
		result = w.server.service:waitForData(me)
	end)
	task.wait(1)
	H.leave(me)
	task.wait(1)
	eq(result, nil)
	eq(next(w.server.service._waitSignals), nil)
	eq(w.server.service:waitForData(me), nil)
	eq(#S.warnings, 0)
	H.takeErrors()
end)

test("bug/wait-for-data-inside-player-removing", function()
	local w = world(nil, { latency = 5 })
	local me = join()
	local result = "waiting"
	Players.PlayerRemoving:Connect(function(player)
		result = w.server.service:waitForData(player)
	end)
	H.leave(me)
	task.wait(1)
	eq(result, nil)
	task.wait(10)
	H.takeErrors()
end)

test("bug/data-is-dropped-after-an-external-session-end", function()
	local w = world()
	local me = join()
	task.wait(1)
	w.server.service:getProfile(me):EndSession()
	task.wait(1)
	eq(kicked(me) ~= nil, true)
	eq(w.server.data[me], nil)
end)

test("bug/late-callback-skips-departed-players", function()
	local w = world()
	w.server.service:sendGlobalMessage("Gift", 1, { amount = 1 })
	local me = join()
	task.wait(1)
	H.leave(me)
	task.wait(1)
	local log = {}
	w.server.service:addGlobalCallback("Gift", function(player, data)
		table.insert(log, { player.Parent ~= nil, data.amount })
	end)
	join()
	task.wait(1)
	deepEq(log, { { true, 1 } })
	eq(#w.server.service._globalCallbackAdded:GetConnections(), 0)
end)

test("bug/mock-mode-never-removes-live-data", function()
	local stored = {
		Data = { coins = 3 },
		MetaData = { ProfileCreateTime = 0, SessionLoadCount = 1, MetaTags = {} },
		GlobalUpdates = { 0, {} },
	}
	local w = world({ useMock = true, resetData = true })
	w.cloud.put("Default", "PLAYER_1", stored)
	local me = join()
	task.wait(1)
	deepEq(w.cloud.raw("Default", "PLAYER_1"), stored)
	w.server.data[me].coins(50)
	w.server.service:resetData(me)
	task.wait(1)
	deepEq(w.cloud.raw("Default", "PLAYER_1"), stored)
	me = join()
	task.wait(1)
	eq(w.server.data[me].coins(), 5)
end)

test("bug/writes-inside-callbacks-replicate-in-order", function()
	local w = world()
	local me = join()
	task.wait(1)
	local client = w.server.client()
	local data = w.server.data[me]
	data.coins.Changed(function(coins)
		if coins > 100 then
			data.coins(100)
		end
	end)
	data.coins(500)
	eq(data.coins(), 100)
	eq(client.coins(), 100)
	data.list.OnInsert(function(item)
		if item == "bad" then
			data.list.Remove(1)
		end
	end)
	data.list.Changed(function(list: { string })
		if #list == 1 and list[1] == "a" then
			data.list.Insert("b")
		end
	end)
	data.list.Insert("a")
	deepEq(client.list(), { "a", "b" })
end)

test("bug/deleted-keys-do-not-pile-up", function()
	local v = value({ items = {} })
	for i = 1, 100 do
		v.items[`id{i}`]({ count = 1 })
		v.items[`id{i}`](nil)
	end
	local n = 0
	for _ in rawget(v.items, "___C") or {} do
		n += 1
	end
	eq(n, 0)
	-- A held node still works, and can still be listened to.
	local held, got = v.items.sword, nil
	held({ count = 1 })
	local heldCount = held.count
	held(nil)
	heldCount.Changed(function(new)
		got = new
	end)
	v.items.sword({ count = 2 })
	v.items.sword.count(3)
	eq(got, 3)
end)

test("bug/arrays-of-tables-after-remove", function()
	local v = value({ list = { { n = 1 }, { n = 2 } } })
	v.list.Remove(1)
	v.list[1].n(50)
	deepEq(v(), { list = { { n = 50 } } })
	v.list.Insert({ n = 7 }, 1)
	v.list[2].n(51)
	deepEq(v(), { list = { { n = 7 }, { n = 51 } } })
end)

test("bug/updater-that-replaces-its-parent", function()
	local v = value({ a = { b = 1 } })
	v.a.b(function(prev: number)
		v.a({ b = 10 })
		return prev + 1
	end)
	eq(v.a.b(), 2)
end)

test("bug/child-callbacks-fire-once", function()
	local v, n = value({ a = {} }), 0
	v.a.x.Changed(function()
		n += 1
		for i = 1, 50 do
			local _ = v.a[`new{i}`]
		end
	end)
	for i = 1, 20 do
		v.a[`y{i}`].Changed(function()
			n += 1
		end)
	end
	v.a({ x = 1 })
	eq(n, 21)
end)

test("bug/remove-position-after-a-callback-edits-the-array", function()
	local v, at = value({ list = { 1, 2, 3 } }), nil
	v.list.Changed(function(list: { number })
		if #list == 2 then
			v.list.Insert(9)
		end
	end)
	v.list.OnRemove(function(_, position)
		at = position
	end)
	v.list.Remove()
	eq(at, 3)
end)

for _, how in { "shutdown", "another-server" } do
	test(`bug/removing-callbacks-run-on-{how}`, function()
		local w = world()
		w.server.service:addPlayerRemovingCallback(function(_, data: { coins: number })
			data.coins += 1
		end)
		local me = join()
		task.wait(1)
		if how == "shutdown" then
			w.server.close()
		else
			local Other = Cloud.server(w.cloud, "b")
			local folder = H.instance("Folder", "Packages")
			Other.run(function()
				return H.require(H.build(specs.profileStore, "ProfileStore", folder))
			end)
				.New("Default", template)
				:StartSessionAsync(key(me))
			eq(kicked(me), "Profile session end - Please rejoin")
		end
		task.wait(1)
		eq(w.cloud.raw("Default", key(me)).Data.coins, 6)
	end)
end

test("bug/removing-callbacks-run-once", function()
	local w = world()
	local log, off = {}, nil
	off = w.server.service:addPlayerRemovingCallback(function()
		off()
		table.insert(log, 1)
	end)
	w.server.service:addPlayerRemovingCallback(function()
		table.insert(log, 2)
		task.wait(1)
	end)
	local me = join()
	task.wait(1)
	task.spawn(function()
		w.server.service:resetData(me)
	end)
	H.leave(me)
	task.wait(3)
	deepEq(log, { 1, 2 })
	eq(w.server.data[me], nil)
end)

test("bug/mock-messages-stay-in-mock", function()
	local w = world({ useMock = true })
	local got
	w.server.service:addGlobalCallback("Gift", function(_, data)
		got = data.amount
	end)
	w.server.service:sendGlobalMessage("Gift", 1, { amount = 4 })
	eq(next(w.cloud.stores), nil)
	join()
	task.wait(1)
	eq(got, 4)
end)

test("bug/reset-message-is-shown", function()
	local w = world()
	local me = join()
	task.wait(1)
	w.server.service:resetData(me)
	eq(kicked(me), "Your data has been reset. Please rejoin.")
	eq(w.cloud.raw("Default", key(me)), nil)
end)

test("service/player-added-twice", function()
	local w = world()
	local me = join()
	task.spawn(function()
		pcall(w.server.service._playerAdded, w.server.service, me)
	end)
	task.wait(2)
	eq(kicked(me), nil)
	eq(w.server.data[me].coins(), 5)
	H.takeErrors()
end)

H.finish("test/tests.json")
