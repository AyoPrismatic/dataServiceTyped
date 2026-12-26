--!strict
--!optimize 2

-- Static consumer checks for luau-lsp with the package Rojo sourcemap and dependencies.
local DataServiceTyped = require("../src")
type Save = { coins: number, items: { [string]: number }, list: { string } }

return function(data: DataServiceTyped.ServerPlayerData<Save>, player: Player): { number | boolean | string }?
	local ready = data.Service:waitForData(player)
	if not ready then
		return nil
	end
	local n: number = ready.coins()
	local sent: boolean = data.Service:sendGlobalMessage("hello", player.UserId, { n })
	local dict = data[player].items
	local counted: number = data[player].coins(function(old: number)
		return old + 1
	end)
	local off = dict.OnKeyAdded(function(key: string, amount: number)
		dict[key](amount + 1)
	end)
	dict.OnKeyRemoved(function(_key: string, _amount: number) end)()
	dict.Changed(function(_items: { [string]: number }) end)()
	off()
	ready.list.Insert("ok")
	local item: string = ready.list.Remove()
	return { n, sent, item, counted }
end
