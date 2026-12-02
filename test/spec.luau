--!nocheck
-- lihfolk-ignore-file: datastore-no-pcall, datastore-setasync-player
-- (the calls go to the fake cloud, and an unexpected error must fail the test)
-- DataServiceTyped spec. Run from the repo root after `wally install`: `lune run test/spec`
-- (optional arg: id filter). There is no upstream suite. Part one covers Value alone, part
-- two runs server and client together with the real Signal, Networker and ProfileStore
-- packages on a fake cloud. Results by id go to test/tests.json.

local fs = require("@lune/fs")
local H = require("./harness")
local Cloud = require("./cloud")
local test, known, eq, deepEq, throws = H.test, H.known, H.eq, H.deepEq, H.throws
local task, S = H.task, H.scheduler
H.options.maxSteps = 60000

local function installed(root, name)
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
	return log, function(...)
		local entry = { ... }
		for i = 1, select("#", ...) do
			entry[i] = if entry[i] == nil then "nil" else entry[i]
		end
		table.insert(log, entry)
	end
end
local function value(raw, replicator)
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
		v.coins(function(prev)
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
	table.sort(log, function(x, y)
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

known("bug/disconnect-twice-keeps-the-other-registration", "upstream bug: the second call removes another registration of the same function", function()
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
		table.insert(log, { kind, table.clone(path), n = select("#", ...), ... })
	end)
	v.a.b.c(2)
	v.a.b.c(function(prev)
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
		{ "set", { "c", "b", "a" }, n = 1, 2 },
		{ "set", { "c", "b", "a" }, n = 1, 3 },
		{ "set", { "c", "b", "a" }, n = 1 },
		{ "insert", { "list" }, n = 2, 5 },
		{ "insert", { "list" }, n = 2, 6, 1 },
		{ "remove", { "list" }, n = 1, 1 },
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
		local function rand(n)
			x = (x * 1103515245 + 12345) % 2147483648
			return (x // 65536) % n + 1
		end
		local function make(depth)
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

known("bug/changed-inside-callbacks", "upstream bug: a callback that disconnects itself makes the next one get skipped", function()
	local v, log = value({ a = 1 }), {}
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

known("bug/insert-position-of-duplicates", "upstream bug: reports the first equal item's position", function()
	local v, at = value({ list = { 5, 7 } }), nil
	v.list.OnInsert(function(_, position)
		at = position
	end)
	v.list.Insert(5)
	eq(at, 3)
end)

known("bug/nested-callbacks-survive-a-missing-key", "upstream bug: a removed key drops callbacks registered below it", function()
	local v, got = value({ a = { item = { level = 1 } } }), {}
	v.a.item.level.Changed(function(new)
		table.insert(got, new or "nil")
	end)
	v.a({})
	v.a({ item = { level = 2 } })
	v.a.item.level(3)
	deepEq({ got[#got - 1], got[#got] }, { 2, 3 })
end)

-- Service -----------------------------------------------------------------------

local Players = H.services.Players
local template = { coins = 5, list = {}, nested = { a = { b = 1 } } }

local function world(options, cloudOptions)
	for _, player in Players:GetPlayers() do
		player:Destroy()
	end
	H.data[Players].events = {}
	local w = { cloud = Cloud.new(cloudOptions) }
	Cloud.pump(w.cloud)
	function w.open(jobId, extra)
		local server = Cloud.server(w.cloud, jobId)
		local folder = H.instance("Folder", "Packages")
		H.build(specs.signal, "Signal", folder)
		local networker = H.build(specs.networker, "Networker", folder)
		H.build(specs.profileStore, "ProfileStore", folder)
		local config = table.clone(options or {})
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
local function join(name, userId)
	local player = H.join(name or "Me", userId or 1)
	H.localPlayer = player
	return player
end
local function key(player)
	return `PLAYER_{player.UserId}`
end
local function kicked(player)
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
	function w.server.service:onPlayerInit(_, data)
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

known("bug/failed-load-kicks-the-player", "upstream bug: indexes a nil profile and leaves the player without data", function()
	local w = world({ dontSave = true }) -- GetAsync returns nil for a key that does not exist
	local me = join()
	task.wait(1)
	eq(kicked(me), "Profile load fail - Please rejoin")
	w = world(nil, {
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

known("bug/leaving-while-loading", "upstream bug: errors on the nil profile", function()
	local w = world()
	local me = join()
	H.leave(me)
	task.wait(2)
	eq(w.server.data[me], nil)
	local raw = w.cloud.raw("Default", key(me))
	eq(raw and raw.MetaData.ActiveSession, nil)
end)

known("bug/leaving-during-on-player-init", "upstream bug: the departed player's data stays in the data table", function()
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

known("bug/wait-for-data-when-the-player-leaves", "upstream bug: waiting threads hang forever", function()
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

known("bug/wait-for-data-inside-player-removing", "upstream bug: the thread hangs forever", function()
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

known("bug/data-is-dropped-after-an-external-session-end", "upstream bug: the data table keeps players whose session ended elsewhere", function()
	local w = world()
	local me = join()
	task.wait(1)
	w.server.service:getProfile(me):EndSession()
	task.wait(1)
	eq(kicked(me) ~= nil, true)
	eq(w.server.data[me], nil)
end)

known("bug/late-callback-skips-departed-players", "upstream bug: the message is handled for a player who left and again on the next join", function()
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

known("bug/mock-mode-never-removes-live-data", "upstream bug: resetData deletes the live save while playing on mock data", function()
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

known("bug/writes-inside-callbacks-replicate-in-order", "upstream bug: the older value replicates last", function()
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
	data.list.Changed(function(list)
		if #list == 1 and list[1] == "a" then
			data.list.Insert("b")
		end
	end)
	data.list.Insert("a")
	deepEq(client.list(), { "a", "b" })
end)

known("bug/deleted-keys-do-not-pile-up", "upstream bug: every deleted dictionary key keeps its node", function()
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

known("bug/updater-that-replaces-its-parent", "upstream bug: the result goes into the replaced table", function()
	local v = value({ a = { b = 1 } })
	v.a.b(function(prev)
		v.a({ b = 10 })
		return prev + 1
	end)
	eq(v.a.b(), 2)
end)

known("bug/child-callbacks-fire-once", "upstream bug: nodes created by a callback change the table being iterated", function()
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

known("bug/remove-position-after-a-callback-edits-the-array", "upstream bug: the position is computed after Changed ran", function()
	local v, at = value({ list = { 1, 2, 3 } }), nil
	v.list.Changed(function(list)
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
	known(`bug/removing-callbacks-run-on-{how}`, "upstream bug: the session end clears the profile first, so the callbacks are skipped", function()
		local w = world()
		w.server.service:addPlayerRemovingCallback(function(_, data)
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
			end).New("Default", template):StartSessionAsync(key(me))
			eq(kicked(me), "Profile session end - Please rejoin")
		end
		task.wait(1)
		eq(w.cloud.raw("Default", key(me)).Data.coins, 6)
	end)
end

known("bug/removing-callbacks-run-once", "upstream bug: a second removal runs them again while one yields, and a self-disconnect skips the next", function()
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

known("bug/mock-messages-stay-in-mock", "upstream bug: sendGlobalMessage writes to the live store in mock mode", function()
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

known("bug/reset-message-is-shown", "upstream bug: ending the session kicks with another message first", function()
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
