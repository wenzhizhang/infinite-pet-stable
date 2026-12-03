# Infinite Pet Warehouse

English | [简体中文](README.md)

An unlimited **warehouse** for hunter pets. The real stable only has 4 slots (`MAX_PET_STABLES = 4`, and anything beyond that is pushed by the server into the "unslotted" list, which the client never shows), so this is not a stable expansion: it moves a whole pet into its own set of tables at the database level and moves it back when you want it.

## Prerequisites

Requires the patched mod-ale that provides the Lua engine support: https://github.com/wenzhizhang/mod-ale/tree/petwarehouse

This version also calls `player:GeneratePetNumber()` (`LuaPlayer::GeneratePetNumber`), so worldserver must be rebuilt from a branch that contains it; otherwise take-out refuses to run and asks for an updated mod-ale.

## Installation

1. Copy `pet_warehouse.lua` into the Lua script path configured by `ALE.ScriptPath`.

2. Run `.reload ale` in the worldserver console (or restart worldserver). This line means it loaded:

   ```
   >> 无限兽仓：仓库表就绪。说「兽仓」或密语自己「兽仓」打开菜单。
   ```

   A different line means the tables could not be created — usually the database user lacks the `CREATE` privilege.

On first load the script creates 5 tables in the **characters** database (`acore_characters`), each one cloned with `CREATE TABLE ... LIKE`:

| Warehouse table | Cloned from |
| --- | --- |
| `character_pet_stash` | `character_pet` |
| `character_pet_stash_spell` | `pet_spell` |
| `character_pet_stash_aura` | `pet_aura` |
| `character_pet_stash_cooldown` | `pet_spell_cooldown` |
| `character_pet_stash_declinedname` | `character_pet_declinedname` |

## Usage

Say `兽仓` in the world, or whisper it to yourself (`pws` / `petwarehouse` / `petstable` work too). The message is swallowed and the menu opens instead.

The menu has two paths:

- **在册宠物 (registered pets)** → pick one → park it. Both the pet following you and the four boxed pets can be parked; the row disappears from `character_pet` immediately, so the pet is gone from the pet bar and the stable UI right away.
- **我的仓库 (my warehouse)** → pick one → **take out into a free stable slot** / **take out as the following pet (slot 0)** / delete.
  Taking a pet out writes it back into `character_pet` immediately with an id from the core's `ObjectMgr::GeneratePetNumber` (`player:GeneratePetNumber()`), then refreshes the core's cache: a pet taken out into a box shows up in the stable UI and can be summoned normally; a pet taken out into slot 0 follows you on the spot. Level, talents, spells, action bar and happiness stay exactly as they were when parked.
  Only stable slots the player has actually bought (`characters.stable_slots`) are used, so a pet is never hidden in a slot the stable UI does not show.

The `说明` (help) menu item repeats the rules and the caveats above.

## Why no re-login is needed

`Player::m_petStable` used to be filled once at login by `Player::_LoadPetStable()`, and after that every stable/summon code path only consults that memory (`Pet::LoadPetFromDB` simply returns false when it finds nothing there). Plain Lua cannot refresh it, which is why v1 needed a re-login. There is a binding for it now:

`LuaPlayer::ReloadPetStable` in `src/LuaEngine/methods/PlayerMethods.h` of mod-ale, registered in `LuaFunctions.cpp` as `player:ReloadPetStable(summonCurrent)`:

- reads all of the player's `character_pet` rows synchronously, copying the column list and order from `Player::_LoadPetStable`;
- **clears** `CurrentPet` / `StabledPets[]` / `UnslottedPets` before refilling, so a row deleted with SQL cannot stay summonable in memory (this is also what closed the v1 hole where parking a boxed pet and then summoning that box resurrected a spell-less pet); `MaxStabledPets` is preserved;
- when `summonCurrent` is true, slot 0 holds a pet and no pet is active, it calls `Player::LoadPet()` — the same call the login flow uses;
- returns how many pets the cache now holds; the script does not depend on it.

The new id for a take-out comes from a second binding, `LuaPlayer::GeneratePetNumber` (registered as `player:GeneratePetNumber()`), which calls `ObjectMgr::GeneratePetNumber()`. `MAX(id) + 1` cannot be used: the core seeds its pet-number counter from `MAX(character_pet.id)` only at startup and then increments it in memory, so a higher id written by the script is later handed to a new pet and `CHAR_REP_CHAR_PET` overwrites the row that was just taken out.

The read uses the string form `CharacterDatabase.Query("... {}", guid)` rather than a prepared statement: the core prepares `CHAR_SEL_CHAR_PETS` as `CONNECTION_ASYNC`, while a synchronous `Query(PreparedStatement*)` requires `CONNECTION_SYNCH`, and changing that would mean patching the core. mod-ah-bot and mod-guildhouse use the same style.

Parking (the write side) still borrows `player:RemovePet(pet, 100)`: mode 100 is `PET_SAVE_NOT_IN_SLOT`, so the core first writes a fresh snapshot through `Pet::SavePetToDB`, then moves `CurrentPet` into `UnslottedPets`, frees slot 0 and removes the pet from the world.

### LuaPet bindings in mod-ale are dead code

Traps hit while writing this, worth recording:

- `ALE::Push(lua_State*, Pet const*)` forwards pets to `Push<Creature>`, so the userdata returned by `player:GetPet()` carries the **Creature** metatable (`LuaEngine.cpp:949`).
- `PetMethods[]` in `LuaFunctions.cpp:2030` defines 46 methods but is **never `Register`ed or `SetMethods`ed onto any class**, and `ALETemplate<Pet>` appears nowhere in the module.
- Together that means `pet:GetPetType()` or `pet:SavePetToDB(...)` fail at runtime with `attempt to call method 'X' (a nil value)`. So the script reads pet type/name/level from `character_pet` and borrows `player:RemovePet` to refresh the saved state.
- The reason `player:RemovePet(pet, ...)` works at all is luck: its parameter is declared `CHECKOBJ<Pet>`, but since Pet was never registered `ALETemplate<Pet>::tname` is `NULL` and `CHECKTYPE` short-circuits the type-name comparison (`ALETemplate.h:288`), so a Creature handle is accepted — and with single inheritance the address is the same, making the `static_cast<Pet*>` correct.

## Why the warehouse must be a separate table

Measured conclusion from the PoC: `character_pet.slot` is `tinyint(3) unsigned`, so negative values cannot be stored, and every hunter pet save runs

```sql
DELETE FROM character_pet WHERE owner=? AND (slot=0 OR slot>4)
```

(`src/server/game/Entities/Pet/Pet.cpp:572`). Any trick that hides a pet in `slot=100` or `slot=-1` is therefore deleted by the core itself on the next save. Separate tables are the only place this DELETE cannot reach.

## Safety boundaries

- Open to every account by default (`PWS.CFG.GM_RANK = 0`); set it to 2 to lock it back to administrators. Writing `character_pet` directly is inherently a pet-duplication vector, so the script guards itself:
  - only rows with `owner = self` are touched — a player can never reach another player's pets;
  - only `PetType = 1` (hunter pets); temporary summons (`PetType = 0`) are refused;
  - opening the menu and any write are refused while in combat;
  - writes are throttled per player by `PWS.CFG.COOLDOWN` (3 seconds by default), so park/take-out/delete cannot be spam-clicked;
  - a take-out id comes from the core's `GeneratePetNumber`, so a later pet can never overwrite it; if the warehouse already holds the same id, the main menu shows the `异常` (conflict) line.
- Every statement uses ale's `?` placeholders (auto-escaped); a pet name is never concatenated into SQL.
- Park/take-out poll with `SELECT SLEEP()` while waiting for the core's asynchronous save to land, blocking the current map thread for at most ~0.6 s; combined with the 3-second throttle the cost is contained.

## Known limitations

- When taking a pet out into slot 0, the core may decide it cannot follow immediately (dead, `IsPetNeedBeTemporaryUnsummoned`, etc.); the result text then says the cache was refreshed but the pet did not appear, and you summon it as a hunter normally would.
- The self-check line at the top of the main menu (`异常：编号 N 同时在兽栏和仓库` — id N is in both the stable and the warehouse) exists to catch data from the v1 era, when parking a boxed pet and summoning it could create a duplicate; the fix was to release that one in the stable UI, the warehouse copy being unaffected. With `ReloadPetStable` clearing memory, the normal flow no longer produces this.
- The warehouse has no row limit and no cross-player search.

## Uninstall / rollback

```sql
DROP TABLE IF EXISTS character_pet_stash, character_pet_stash_spell,
  character_pet_stash_aura, character_pet_stash_cooldown, character_pet_stash_declinedname;
```

Delete `lua_scripts/pet_warehouse.lua` and run `.reload ale`. The original tables were never structurally modified.

The extra `player:ReloadPetStable` in mod-ale does not need to be rolled back — with no script calling it, it is dead code, and other Lua scripts can use it to refresh a stable cache too.
