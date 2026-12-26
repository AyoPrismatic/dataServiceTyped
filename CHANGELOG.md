# Changelog

## 1.0.2

- Enabled strict Luau and optimization level 2. Fixed types for dictionary callbacks, `waitForData` and the boolean result of `sendGlobalMessage`.
- Connected player events before loading existing players and skipped kicks after a player leaves during a failed load. Startup remains automatic.
- Enabled native compilation for path lookup and skipped descendant notification walks where no child has registered a `Changed` listener.
- Added regression coverage for late subscriptions, preview startup, numeric paths, owner-only replication and failed reads after departure.

## 1.0.1

- Reduced overhead on leaf writes while preserving replication and callback order.

## 1.0.0

Fork of `leifstout/dataservicetyped@1.0.5` (tag V1.0.5, 300434d). Same public API: the
mandatory `Data.Service:init()` of upstream 1.1.0 is not adopted. Depends on
`ayoprismatic/signal`, `ayoprismatic/networker` and `ayoprismatic/profilestore`. Every fix
has a test in `test/spec.luau` that fails on 1.0.5. Tested offline on a fake cloud, not in
Studio. Fixes marked (1.1.0) follow the upstream author's own fix.

### Fixed: data
- After a table was replaced, or an array of tables changed, nodes below it kept reading and writing the old table. Reads were stale and writes never reached the save. Values are now looked up from the root (idea from 1.1.0).
- Writes inside `Changed`, `OnInsert`, `OnKeyAdded` and similar callbacks reached the client before the write that caused them, so the client ended up with the wrong data.
- In mock mode, `resetData` (the option and the call) deleted the player's live save, and `sendGlobalMessage` wrote to the live store.
- `addPlayerRemovingCallback` functions were skipped on shutdown and when another server took the session. They now run before the last save in both cases, only once, and one that disconnects itself no longer skips the next.
- An updater that replaced its own parent table lost its result.

### Fixed: players
- A failed load indexed a nil profile and left the player in game without data. The player is kicked now, and a repeated load is ignored (1.1.0).
- A profile that loaded after the player left stayed locked to the server (1.1.0).
- A player who left during `onPlayerInit` or after an external session end stayed in the data table (partly 1.1.0).
- `waitForData` hung forever when the player left first. It returns nil (1.1.0).
- A global callback added late ran for players who had left, and again on their next join.
- `resetData` shows its own kick message.

### Fixed: callbacks
- A callback that disconnected itself made the next one get skipped (1.1.0). Calling a disconnect function twice removed another registration of the same function.
- Callbacks below a key that was removed for a moment were lost.
- Child callbacks could fire twice when a callback indexed new keys.
- `OnInsert` reported the position of an earlier equal item. `OnRemove` reported a wrong position when a `Changed` callback edited the array.
- Deleted dictionary keys kept their node for the whole session.

### Faster
Medians of 15 alternating runs on Lune 0.11.1 (Luau 0.740, -O2) against 1.0.5, with a save
of 200 items and 200 array entries.
- Creating the data of 20 players: 26.9 -> 0.03 ms. Nodes are made when they are indexed.
- Updating the items dictionary: -94%. Array insert and remove: -80%.
- Reading by path: -51% (depth 1) and -53% (depth 4). Writing: -20% and -19%.
- Adding and removing a key: -22%. Connecting and disconnecting `Changed`: -27%.

### Slower
- Reading a node you kept in a variable, 4 levels deep: 0.09 -> 0.24 us. That is the price of never returning stale data.

### Behaviour to know
- Writing below a parent that no longer exists errors. In 1.0.5 that write was lost silently.
- The server sends a change before its own callbacks run.
- Removing callbacks run in more cases than before (see above).
- The path table passed to a custom replicator is shared. Don't change it.

### Known and unchanged
- `resetData(player)` uses the player's own user id, also with `overridenUserId` or `viewedUserId`. It also removes live data with `dontSave`, and does not report a failed removal.
- `asyncGetProfile` reads the live store in mock mode.
- Global message callbacks run for viewed profiles (`viewedUserId`, `dontSave`).
- Two players with the same `overridenUserId`: the second gets no data.
- Keys named `Changed`, `Insert`, `Remove`, `OnInsert`, `OnRemove`, `OnKeyAdded` and `OnKeyRemoved` can't be used in data.
