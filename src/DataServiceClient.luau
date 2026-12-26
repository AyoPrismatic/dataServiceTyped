--!strict
--!optimize 2

local RunService = game:GetService("RunService")

local Packages = script.Parent.Parent
local Signal = require(Packages.Signal)
local Networker = require(Packages.Networker)
local Value = require(script.Parent.Value)

if RunService:IsServer() then
	return {} :: any
end

type ClientState<Data> = {
	hasLoaded: boolean,
	loadedSignal: typeof(Signal.new()),
	networker: typeof(Networker.client.new("DataService", {})),
	data: Data,
}

local DataServiceClient = {
	hasLoaded = false,
	loadedSignal = Signal.new(),
}

local function finishLoad<Data>(self: ClientState<Data>, value: Data)
	self.data = value
	self.hasLoaded = true
	self.loadedSignal:Fire()
end

function DataServiceClient.init<T>(self: DataServiceClient<T>, template: T)
	self.networker = Networker.client.new("DataService", self)

	if not RunService:IsRunning() then
		finishLoad(self, Value.new(template))
	end

	if self.hasLoaded then
		return self.data
	end

	self.loadedSignal:Wait()

	return self.data
end

function DataServiceClient.load<T>(self: ClientState<Value.Value<T>>, data: T)
	finishLoad(self, Value.new(data))
end

function DataServiceClient.get<Data>(self: ClientState<Data>, path: { string | number }): Value.Value<any>
	if not self.hasLoaded then
		self.loadedSignal:Wait()
	end

	local current: any = self.data
	for i = #path, 2, -1 do
		local key = path[i]
		current = current[key]
	end

	return current[path[1]]
end

function DataServiceClient.set<T>(self: DataServiceClient<T>, path: { string | number }, value: any?)
	self:get(path)(value)
end

function DataServiceClient.insert<T>(self: DataServiceClient<T>, path: { string | number }, item: any, pos: number?)
	local array = self:get(path) :: Value.Value<{ any }>
	array.Insert(item, pos)
end

function DataServiceClient.remove<T>(self: DataServiceClient<T>, path: { string | number }, pos: number?)
	local array = self:get(path) :: Value.Value<{ any }>
	array.Remove(pos)
end

export type DataServiceClient<T> = typeof(DataServiceClient) & ClientState<Value.Value<T>>

return DataServiceClient
