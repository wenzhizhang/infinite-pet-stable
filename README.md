# 无限兽仓 (Pet Warehouse)

[English](README.en.md) | 简体中文

给猎人宠物加一个**数量不限的仓库**。真实兽栏只有 4 格（`MAX_PET_STABLES = 4`，服务端会直接把超限的宠物丢进「无槽位」列表，客户端根本不显示），所以这里不是扩容兽栏，而是在数据库层面把整只宠物搬进独立的表里存着，需要时再搬回来。


## 前提条件

需要修改过的mod-ale提供lua引擎支持：https://github.com/wenzhizhang/mod-ale/tree/petwarehouse

本版还用到 `player:GeneratePetNumber()`（`LuaPlayer::GeneratePetNumber`），必须用包含该绑定的分支重新编译 worldserver，否则取出菜单会拒绝操作并提示更新 mod-ale。

## 安装

1. 把 `pet_warehouse.lua` 复制到服务端指定的Lua脚本路径：<ALE.ScriptPath>：

2. worldserver 控制台执行 `.reload ale`（或重启 worldserver）。看到下面这行就装好了：

   ```
   >> 无限兽仓：仓库表就绪。说「兽仓」或密语自己「兽仓」打开菜单。
   ```

   没建表成功会打印另一行，通常是数据库账号缺 `CREATE` 权限。

首次加载时脚本会在**角色库**（`acore_characters`）自动建 5 张表，全部用 `CREATE TABLE ... LIKE` 从原表克隆结构：

| 仓库表 | 克隆自 |
| --- | --- |
| `character_pet_stash` | `character_pet` |
| `character_pet_stash_spell` | `pet_spell` |
| `character_pet_stash_aura` | `pet_aura` |
| `character_pet_stash_cooldown` | `pet_spell_cooldown` |
| `character_pet_stash_declinedname` | `character_pet_declinedname` |

## 使用

在世界上说 `兽仓`，或者密语自己 `兽仓`（`pws` / `petwarehouse` / `petstable` 也行）。这条消息不会真的发出去，直接弹出菜单。

菜单里两条路：

- **在册宠物** → 选一只 → 收纳。跟随中的和兽栏 4 格里的都能收，收完立刻从 `character_pet` 消失，宠物栏/兽栏界面里那只就不见了。
- **我的仓库** → 选一只 → **取出到空闲兽栏格** / **取出为跟随宠物（槽 0）** / 删除。
  取出会立刻写回 `character_pet`，编号由核心的 `ObjectMgr::GeneratePetNumber` 发放（`player:GeneratePetNumber()`），然后刷新核心缓存：取到兽栏格的马上就能在兽栏界面看到并召唤；取到槽 0 的直接跟出来。等级、天赋、技能、动作条、快乐值保持收纳时的状态。
  只会写进玩家**已经购买**的兽栏格（`characters.stable_slots`），不会把宠物塞进没买的格子导致兽栏界面看不见。

`说明` 菜单项会把上面的规则和坑重复一遍。

## 为什么不用小退

`Player::m_petStable` 原本只在登录时由 `Player::_LoadPetStable()` 从数据库填一次，之后所有兽栏/召唤逻辑都只查这份内存（`Pet::LoadPetFromDB` 找不到就直接返回 false）。纯 Lua 刷不了它，所以 v1 需要小退。现在加了绑定：

`modules/mod-ale/src/LuaEngine/methods/PlayerMethods.h` 的 `LuaPlayer::ReloadPetStable`（在 `LuaFunctions.cpp` 里注册为 `player:ReloadPetStable(summonCurrent)`）：

- 同步查自己的 `character_pet` 全部行，字段和顺序照抄 `Player::_LoadPetStable`；
- **先清空** `CurrentPet` / `StabledPets[]` / `UnslottedPets` 再回填，这样被 SQL 删掉的行不会留在内存里被召唤回来（v1 的那个「收纳兽栏格后小退前召唤会复活无技能宠物」的坑就是这么填掉的）；`MaxStabledPets` 原样保留；
- `summonCurrent` 为真且槽 0 有宠物、身边没宠物时调 `Player::LoadPet()`，等价于登录流程里的召唤；
- 返回缓存里的宠物条数，脚本不依赖它。

取回时的新编号来自另一个绑定 `LuaPlayer::GeneratePetNumber`（注册为 `player:GeneratePetNumber()`），内部直接调用 `ObjectMgr::GeneratePetNumber()`。不能再用 `MAX(id)+1`：核心的编号计数器只在启动时用 `MAX(character_pet.id)` 播种，之后在内存里自增；脚本自己插进去的高号会被核心之后发给新宠物，然后 `CHAR_REP_CHAR_PET` 直接覆盖掉刚取出的那一行。

用 `CharacterDatabase.Query("... {}", guid)` 的字符串形式而不是 prepared statement：核心的 `CHAR_SEL_CHAR_PETS` 预备成 `CONNECTION_ASYNC`，同步 `Query(PreparedStatement*)` 要求 `CONNECTION_SYNCH`，动它就得改核心；modules 里 mod-ah-bot / mod-guildhouse 都是这个写法。

收纳（写侧）仍然借 `player:RemovePet(pet, 100)`：mode 100 = `PET_SAVE_NOT_IN_SLOT`，核心先 `Pet::SavePetToDB` 写一份最新存档，再把 `CurrentPet` 挪进 `UnslottedPets`、释放槽位 0 并把宠物移出世界。

### mod-ale 的 LuaPet 是死绑定

写这版时踩到的坑，值得记下来：

- `ALE::Push(lua_State*, Pet const*)` 把宠物转发给 `Push<Creature>`，所以 `player:GetPet()` 拿到的 userdata 挂的是 **Creature** 元表（`LuaEngine.cpp:949`）。
- `LuaFunctions.cpp:2030` 的 `PetMethods[]` 定义了 46 个方法，但**从来没有被 `Register`/`SetMethods` 挂到任何类上**，全模块搜不到 `ALETemplate<Pet>`。
- 合起来的结果：`pet:GetPetType()`、`pet:SavePetToDB(...)` 这类调用运行期直接 `attempt to call method 'X' (a nil value)`。所以脚本里宠物的类型/名字/等级都从 `character_pet` 读，存档刷新改借 `player:RemovePet`。
- 反过来 `player:RemovePet(pet, ...)` 能用是因为它侥幸：形参声明是 `CHECKOBJ<Pet>`，但 Pet 类从未注册，`ALETemplate<Pet>::tname` 是 `NULL`，`CHECKTYPE` 的类型名比较被短路（`ALETemplate.h:288`），Creature 句柄照单全收，指针又因为单继承同地址，`static_cast<Pet*>` 回去是对的。

## 为什么仓库必须是单独的表

PoC（2026-12-01 在 3.3.5a 上实测）结论：`character_pet.slot` 是 `tinyint(3) unsigned`，负数存不进去，而且猎人宠物每次存档都会执行

```sql
DELETE FROM character_pet WHERE owner=? AND (slot=0 OR slot>4)
```

（`src/server/game/Entities/Pet/Pet.cpp:572`）。也就是说任何「藏在 slot=100 / slot=-1」的做法，都会在玩家下一次存盘时被核心自己删掉。独立表是唯一不会被这条 DELETE 碰到的位置。

## 安全边界

- 默认对所有账户开放（`PWS.CFG.GM_RANK = 0`）；想收回管理员权限把它改成 2 即可。直接写 `character_pet` 本质上是刷宠物的口子，所以脚本自己守这几条：
  - 只碰 `owner = 自己` 的行，玩家永远动不到别人的宠物；
  - 只认 `PetType = 1`（猎人宠物），临时召唤物（`PetType = 0`）直接拒绝；
  - 战斗中拒绝打开菜单和任何写操作；
  - 两次写操作之间 `PWS.CFG.COOLDOWN`（默认 3 秒）节流，收纳/取出/删除都不允许连点；
  - 取出的编号由核心的 `GeneratePetNumber` 发放，不会被之后生成的新宠物覆盖；万一仓库里已有同号，主菜单会显示「异常」提示。
- 所有 SQL 只用 ale 的 `?` 占位（自动转义），宠物名永远不会拼进语句。
- 收纳/取出会 `SELECT SLEEP()` 轮询等待核心的异步存档落地，最坏约阻塞当前地图线程 0.6 秒；配合 3 秒节流，代价可控。

## 已知限制

- 取出到槽 0 时，如果核心判定宠物不能立刻跟出来（死亡、`IsPetNeedBeTemporaryUnsummoned` 等），结果文本会说明「兽栏缓存已刷新，但宠物没能自动跟出来」，按正常猎人逻辑召唤即可。
- 主菜单顶部的自检行（`异常：编号 N 同时在兽栏和仓库`）是给历史数据兜底的：v1 时期收纳兽栏格宠物后召唤造成的重复宠物，靠它显式报出来，处理办法是在兽栏里正常放归那一只，仓库里的副本不受影响。新版有 `ReloadPetStable` 清内存，正常流程不会再产生。
- 仓库表没有条数上限，也没有跨玩家检索。

## 卸载 / 回滚

```sql
DROP TABLE IF EXISTS character_pet_stash, character_pet_stash_spell,
  character_pet_stash_aura, character_pet_stash_cooldown, character_pet_stash_declinedname;
```

删掉 `lua_scripts/pet_warehouse.lua` 再 `.reload ale`。原表从头到尾没有被改过结构。

mod-ale 里多出来的 `player:ReloadPetStable` 不用回滚——没有脚本调用它时它就是一段死代码，其他 Lua 也能拿来刷新兽栏缓存。
