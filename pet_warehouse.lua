--[[
    无限兽仓 (Pet Warehouse) —— mod-ale / ELUNA Lua 脚本 + 一个 mod-ale C++ 绑定

    作用：把猎人宠物「整只」搬进独立仓库表 character_pet_stash（含等级、天赋技能、动作条、
          快乐值、改名与格恩语变格）。真实兽栏只有 4 格，仓库数量不限。
          收纳和取回都立刻生效，不需要小退：每次写完库调用 player:ReloadPetStable() —— 这是
          给 mod-ale 加的绑定（modules/mod-ale/src/LuaEngine/methods/PlayerMethods.h），它照
          Player::_LoadPetStable 的逻辑把 m_petStable 从 character_pet 重建，取回槽位 0 时还能
          顺手 Player::LoadPet() 把宠物直接召出来。脚本在没有这个绑定的旧可执行文件上会退回
          「需要小退」的提示，不会报错。

    依据（2026-12-01 PoC 已验证，见 .agents/plans/infinite-pet-stable/）：
      * character_pet 里没有「既看不见又不会被删」的 slot：猎人宠物存档时 Pet::SavePetToDB 会执行
        DELETE ... WHERE owner=? AND (slot=0 OR slot>4)（Pet.cpp:572），而 slot 又是 tinyint unsigned，
        所以 -1 存不进去。仓库必须是独立的表。
      * character_pet.id 就是 pet_spell / pet_aura / pet_spell_cooldown / character_pet_declinedname
        的关联键，这些子表没有外键级联，整行搬走再搬回来即可完整还原（PoC 实测 17 条技能完好）。
      * 编号由核心的 ObjectMgr::GeneratePetNumber 发放（它只在启动时用 character_pet 的 MAX(id)
        播种，之后在内存里自增），所以取出时必须走 player:GeneratePetNumber() 换新 id 并同步迁移子表；
        自己用 MAX(id)+1 发号会被核心之后发给新宠物并覆盖。

    打开方式（任选其一，触发后这条消息不会真的发出去）：
      * 说「兽仓」
      * 密语自己「兽仓」
      * pws / petwarehouse

    权限与安全：默认对所有账户开放（PWS.CFG.GM_RANK = 0）；只碰 owner = 自己 且 PetType = 1 的行；
      战斗中拒绝；写库操作 3 秒节流；所有 SQL 用 ale 的 ? 占位（自动转义），宠物名永远不拼进语句。
]]

local PWS = {}
_G.PWS = PWS

PWS.CFG = {
    MENU_ID    = 19097,   -- RegisterPlayerGossipEvent 用的自定义菜单号
    NPC_TEXT   = 1,       -- npc_text 条目，只当菜单标题（1 一定存在）
    GM_RANK    = 0,       -- 需要的 GM 等级：0 = 所有账户；想收回管理员就改成 2
    COOLDOWN   = 3,       -- 两次写库操作之间的最小间隔（秒），防连点
    PER_PAGE   = 10,
    WAIT_TICKS = 12,      -- 等核心异步存档落地的轮询次数
    WAIT_STEP  = 0.05,    -- 每轮之间的 SELECT SLEEP 秒数（会短暂阻塞当前地图线程）
    DRAIN      = 0.2,     -- 收尾等待，清掉核心异步补写的子表残留
    KEYS       = { "兽仓", "pws", "petwarehouse", "petstable" },
}

-- 图标：0对话 1货物 2传送 3训练 4复活 5设置 6钱袋 7申请 8战袍 9双剑 10圆点
local IC = { CHAT = 0, TAXI = 2, TRAINER = 3, INTERACT = 4, MONEY = 6, BATTLE = 9, DOT = 10 }

local LIVE = {
    pet   = "character_pet",
    spell = "pet_spell",
    aura  = "pet_aura",
    cd    = "pet_spell_cooldown",
    dn    = "character_pet_declinedname",
}
local WH = {
    pet   = "character_pet_stash",
    spell = "character_pet_stash_spell",
    aura  = "character_pet_stash_aura",
    cd    = "character_pet_stash_cooldown",
    dn    = "character_pet_stash_declinedname",
}

local HUNTER_PET   = 1     -- PetDefines.h: SUMMON_PET=0, HUNTER_PET=1
local STASHED_SLOT = 100   -- 仓库行里的 slot 只是标记，核心永远不会读到它
local SAVE_NOT_IN_SLOT = 100  -- PetSaveMode::PET_SAVE_NOT_IN_SLOT：存档写成 slot=100，不占兽栏格
-- 注意：player:GetPet() 返回的 userdata 挂的是 Creature 元表（LuaEngine.cpp:949 的
-- Push(lua_State*, Pet const*) 直接转发给 Push<Creature>），而 PetMethods 在
-- LuaFunctions.cpp:2030 定义后从没被 Register/SetMethods 过 —— 所以 LuaPet 的 46 个绑定
-- （GetPetType / SavePetToDB / ...）全都不可调用，用了就是 attempt to call a nil value。
-- 结论：宠物类型/名字/等级一律从 character_pet 读；存档刷新借 player:RemovePet(pet, 100)：
-- 它调 Pet::SavePetToDB(PET_SAVE_NOT_IN_SLOT) 写一份最新存档（Pet.cpp:502），并把
-- m_petStable->CurrentPet 挪进 UnslottedPets、清空槽位 0（Player.cpp:9387），再把宠物移出世界。
-- RemovePet 形参声明是 CHECKOBJ<Pet>，但因为 Pet 类从未注册，ALETemplate<Pet>::tname 是 NULL，
-- CHECKTYPE 的类型名比较被短路跳过（ALETemplate.h:288），Creature 句柄照样能传进去。

local A = {
    NOOP = 0, MAIN = 1, BOXES = 2, STASH = 3, HELP = 4,
    PARK_CUR = 10,
    TAKE_BOX = 20, TAKE_CUR = 21, DROP = 30,
    PICK_BOX = 200,     -- 200 + 列表下标
    PICK_STASH = 300,   -- 300 + 页内下标
    PREV = 400, NEXT = 401,
}

PWS.ready = false
PWS.state = {}

--------------------------------------------------------------------------------
-- 数据库：CharDBQuery 是同步的，DML 执行完没有结果集时返回 nil（正常）
--------------------------------------------------------------------------------

local function Q(sql, ...)
    return CharDBQuery(sql, ...)
end

local function Count(sql, ...)
    local r = Q(sql, ...)
    return (r and r:GetUInt32(0)) or 0
end

local function Sleep(seconds)
    Q("SELECT SLEEP(?)", seconds)
end

function PWS.Setup()
    local toCreate = {
        { WH.pet,   LIVE.pet },
        { WH.spell, LIVE.spell },
        { WH.aura,  LIVE.aura },
        { WH.cd,    LIVE.cd },
        { WH.dn,    LIVE.dn },
    }
    for _, p in ipairs(toCreate) do
        Q(string.format("CREATE TABLE IF NOT EXISTS `%s` LIKE `%s`", p[1], p[2]))
    end

    PWS.ready = Count(
        "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name = ?",
        WH.pet) == 1

    if PWS.ready then
        print(">> 无限兽仓：仓库表就绪。说「兽仓」或密语自己「兽仓」打开菜单。")
    else
        print(">> 无限兽仓：无法在角色库建表 " .. WH.pet .. "，检查 worldserver 数据库账号的 CREATE 权限。")
    end
end

--------------------------------------------------------------------------------
-- 查询
--------------------------------------------------------------------------------

-- 在册宠物：自己的猎人宠物，占着真实槽位（0 = 跟随中，1..4 = 兽栏）
local function ListStablePets(owner)
    local out = {}
    local r = Q("SELECT `id`, `entry`, `name`, `level`, `slot` FROM " .. LIVE.pet ..
        " WHERE `owner` = ? AND `PetType` = " .. HUNTER_PET .. " AND `slot` BETWEEN 0 AND 4 ORDER BY `slot`, `id`", owner)
    if r then
        repeat
            out[#out + 1] = {
                id    = r:GetUInt32(0),
                entry = r:GetUInt32(1),
                name  = r:GetString(2) or "?",
                level = r:GetUInt32(3),
                slot  = r:GetUInt32(4),
            }
        until not r:NextRow()
    end
    return out
end

-- 玩家实际购买的兽栏格数（character.stable_slots，核心的 MaxStabledPets）。
-- 写进没买的格子后核心不会在兽栏界面显示它，玩家会以为宠物丢了。
local function MaxStableSlots(owner)
    local r = Q("SELECT `stable_slots` FROM `characters` WHERE `guid` = ?", owner)
    local slots = (r and r:GetUInt32(0)) or 0
    if slots > 4 then
        slots = 4
    end
    return slots
end

local function ListStashPets(owner)
    local out = {}
    local r = Q("SELECT `id`, `entry`, `name`, `level`, `savetime` FROM " .. WH.pet ..
        " WHERE `owner` = ? AND `PetType` = " .. HUNTER_PET .. " ORDER BY `savetime` DESC, `id` DESC", owner)
    if r then
        repeat
            local id     = r:GetUInt32(0)
            local entry  = r:GetUInt32(1)
            local name   = r:GetString(2) or "?"
            local level  = r:GetUInt32(3)
            local saved  = r:GetUInt32(4)
            out[#out + 1] = {
                id       = id,
                entry    = entry,
                name     = name,
                level    = level,
                savetime = saved,
                spells   = Count("SELECT COUNT(*) FROM " .. WH.spell .. " WHERE `guid` = ?", id),
            }
        until not r:NextRow()
    end
    return out
end

-- 自检：同一个编号同时出现在兽栏和仓库里（一般是收纳后又在兽栏里召唤了它）
local function ListConflicts(owner)
    local out = {}
    local r = Q("SELECT w.`id` FROM " .. WH.pet .. " w JOIN " .. LIVE.pet .. " l ON l.`id` = w.`id` WHERE w.`owner` = ?", owner)
    if r then
        repeat
            out[#out + 1] = r:GetUInt32(0)
        until not r:NextRow()
    end
    return out
end

--------------------------------------------------------------------------------
-- 搬进 / 搬出
--------------------------------------------------------------------------------

-- 刷新核心的兽栏缓存（mod-ale 的 C++ 绑定）。返回 false = 这个可执行文件里没有该绑定，
-- 此时兽栏界面要等小退才会反映 DB 的变化。summon = true 时把 slot 0 的宠物直接召出来。
local function RefreshStable(player, summon)
    if not player.ReloadPetStable then
        return false
    end
    player:ReloadPetStable(summon and true or false)
    return true
end

-- 收纳/取回后的结果后缀
local function RelogHint(fresh)
    if fresh then
        return "兽栏缓存已刷新，不用小退。"
    end
    return "|cFFFFFF00小退一次|r，兽栏界面才会反映这次改动。"
end

-- 把这只宠物的全部数据复制进仓库；返回 false 表示一行都没复制上（宠物不在 DB 里）
local function CopyIntoStash(id, owner, when)
    Q("REPLACE INTO " .. WH.pet .. " SELECT * FROM " .. LIVE.pet .. " WHERE `id` = ? AND `owner` = ?", id, owner)
    if Count("SELECT COUNT(*) FROM " .. WH.pet .. " WHERE `id` = ? AND `owner` = ?", id, owner) ~= 1 then
        return false
    end
    Q("UPDATE " .. WH.pet .. " SET `slot` = ?, `savetime` = ? WHERE `id` = ?", STASHED_SLOT, when, id)
    Q("REPLACE INTO " .. WH.spell .. " SELECT * FROM " .. LIVE.spell .. " WHERE `guid` = ?", id)
    Q("REPLACE INTO " .. WH.aura  .. " SELECT * FROM " .. LIVE.aura  .. " WHERE `guid` = ?", id)
    Q("REPLACE INTO " .. WH.cd    .. " SELECT * FROM " .. LIVE.cd    .. " WHERE `guid` = ?", id)
    Q("REPLACE INTO " .. WH.dn    .. " SELECT * FROM " .. LIVE.dn    .. " WHERE `id` = ? AND `owner` = ?", id, owner)
    return true
end

local function PurgeLiveSubTables(id)
    Q("DELETE FROM " .. LIVE.spell .. " WHERE `guid` = ?", id)
    Q("DELETE FROM " .. LIVE.aura  .. " WHERE `guid` = ?", id)
    Q("DELETE FROM " .. LIVE.cd    .. " WHERE `guid` = ?", id)
    Q("DELETE FROM " .. LIVE.dn    .. " WHERE `id` = ?", id)
end

local function PurgeLive(id, owner)
    Q("DELETE FROM " .. LIVE.pet .. " WHERE `id` = ? AND `owner` = ?", id, owner)
    PurgeLiveSubTables(id)
end

local function DeleteStash(id, owner)
    Q("DELETE FROM " .. WH.pet .. " WHERE `id` = ? AND `owner` = ?", id, owner)
    Q("DELETE FROM " .. WH.spell .. " WHERE `guid` = ?", id)
    Q("DELETE FROM " .. WH.aura  .. " WHERE `guid` = ?", id)
    Q("DELETE FROM " .. WH.cd    .. " WHERE `guid` = ?", id)
    Q("DELETE FROM " .. WH.dn    .. " WHERE `id` = ?", id)
end

-- 核心的存档是异步事务：轮询 savetime，直到这一轮写入落地
local function WaitUntilFlushed(id, owner, t0)
    for _ = 1, PWS.CFG.WAIT_TICKS do
        local r = Q("SELECT `savetime` FROM " .. LIVE.pet .. " WHERE `id` = ? AND `owner` = ?", id, owner)
        if r and r:GetUInt32(0) >= t0 then
            return true
        end
        Sleep(PWS.CFG.WAIT_STEP)
    end
    return false
end

local function Summary(name, level, id, spells, extra)
    return string.format("「%s」Lv%d 已入库：编号 %d，技能 %d 条。%s", name, level, id, spells, extra or "")
end

-- 收纳跟随中的宠物
function PWS.ParkCurrent(player)
    local pet = player:GetPet()
    if not pet then
        return nil, "现在没有跟随中的宠物。"
    end

    local owner = player:GetGUIDLow()

    -- character_pet.id 是「宠物编号」（C++ 侧 m_charmInfo->GetPetNumber，写入见 Pet.cpp:598），
    -- 不是 creature 的 GUID low（GUID 每次召唤由 map->GenerateLowGuid 重新分配，Pet.cpp:267）。
    -- ale 既没绑 GetPetNumber 也没绑 GetCharmInfo，所以只能按猎人唯一的 slot=0 行定位，再用 entry 核对。
    local pr = Q("SELECT `id`, `PetType`, `name`, `level`, `entry` FROM " .. LIVE.pet ..
        " WHERE `owner` = ? AND `slot` = 0", owner)
    if not pr then
        return nil, "character_pet 里没有 slot=0 的行：身边这只还没落库，或者不是跟随中的宠物，不能入库。"
    end
    local id    = pr:GetUInt32(0)
    local name  = pr:GetString(2) or "?"
    local level = pr:GetUInt32(3)

    if pr:GetUInt32(1) ~= HUNTER_PET then
        return nil, "只有猎人宠物能入库，这是临时召唤物。"
    end
    if pr:GetUInt32(4) ~= pet:GetEntry() then
        return nil, string.format("槽位 0 的行是 entry %d，身边这个是 entry %d，不是同一只，中止。",
            pr:GetUInt32(4), pet:GetEntry())
    end

    if Count("SELECT COUNT(*) FROM " .. WH.pet .. " WHERE `id` = ?", id) > 0 then
        return nil, "仓库里已经有编号 " .. id .. " 的宠物，先把它取出或删掉。"
    end

    local t0 = os.time()
    -- mode 100 = PET_SAVE_NOT_IN_SLOT：核心写一份最新存档（slot=100）、把 CurrentPet 挪进
    -- UnslottedPets 并释放槽位 0，然后把宠物移出世界。
    player:RemovePet(pet, SAVE_NOT_IN_SLOT, false)
    local flushed = WaitUntilFlushed(id, owner, t0)

    if not CopyIntoStash(id, owner, t0) then
        return nil, "复制进仓库失败（编号 " .. id .. "）。宠物已收起，行留在 character_pet 的 slot=100，照常召唤即可，没有丢数据。"
    end
    PurgeLive(id, owner)

    -- 核心的异步事务可能在我们清理之后又补写子表，等一下再扫一遍
    Sleep(PWS.CFG.DRAIN)
    PurgeLive(id, owner)

    -- 清掉核心内存里的 CurrentPet/UnslottedPets 残影，否则在兽栏里召唤这一格会把旧数据写回 DB
    local fresh = RefreshStable(player, false)

    local left   = Count("SELECT COUNT(*) FROM " .. LIVE.pet .. " WHERE `id` = ?", id)
    local spells = Count("SELECT COUNT(*) FROM " .. WH.spell .. " WHERE `guid` = ?", id)
    local msg = Summary(name, level, id, spells, RelogHint(fresh))
    if left > 0 then
        msg = msg .. " |cFFFF6060警告：character_pet 里还有编号 " .. id .. " 的残留行！|r"
    end
    if not flushed then
        msg = msg .. " |cFFFF6060警告：没确认到最新存档，仓库里的状态可能是旧的。|r"
    end
    return { text = msg }, nil
end

-- 收纳已经放进兽栏格的宠物：纯 SQL，不碰核心内存
function PWS.ParkFromBox(player, petId)
    local owner = player:GetGUIDLow()
    local r = Q("SELECT `name`, `level`, `slot` FROM " .. LIVE.pet ..
        " WHERE `id` = ? AND `owner` = ? AND `PetType` = " .. HUNTER_PET .. " AND `slot` BETWEEN 1 AND 4", petId, owner)
    if not r then
        return nil, "找不到编号 " .. petId .. " 的兽栏宠物，菜单可能过期了，重新打开。"
    end
    local name  = r:GetString(0) or "?"
    local level = r:GetUInt32(1)
    local slot  = r:GetUInt32(2)

    if Count("SELECT COUNT(*) FROM " .. WH.pet .. " WHERE `id` = ?", petId) > 0 then
        return nil, "仓库里已经有编号 " .. petId .. " 的宠物，先把它取出或删掉。"
    end

    local t0 = os.time()
    if not CopyIntoStash(petId, owner, t0) then
        return nil, "复制进仓库失败（编号 " .. petId .. "），宠物没有被动过。"
    end
    PurgeLive(petId, owner)
    Sleep(PWS.CFG.DRAIN)
    PurgeLive(petId, owner)

    local fresh  = RefreshStable(player, false)
    local left   = Count("SELECT COUNT(*) FROM " .. LIVE.pet .. " WHERE `id` = ?", petId)
    local spells = Count("SELECT COUNT(*) FROM " .. WH.spell .. " WHERE `guid` = ?", petId)
    local msg = string.format("兽栏第 %d 格的「%s」Lv%d 已入库：编号 %d，技能 %d 条。%s",
        slot, name, level, petId, spells, RelogHint(fresh))
    if left > 0 then
        msg = msg .. " |cFFFF6060警告：character_pet 里还有残留行！|r"
    end
    return { text = msg }, nil
end

-- 取回：写回 character_pet 的空闲槽位，并换一个新编号
function PWS.TakeOut(player, stashId, forceSlot)
    local owner = player:GetGUIDLow()
    local r = Q("SELECT `name`, `level` FROM " .. WH.pet .. " WHERE `id` = ? AND `owner` = ?", stashId, owner)
    if not r then
        return nil, "仓库里没有编号 " .. stashId .. " 的宠物。"
    end
    local name  = r:GetString(0) or "?"
    local level = r:GetUInt32(1)

    -- 已占用的槽位
    local used = {}
    local sr = Q("SELECT `slot` FROM " .. LIVE.pet .. " WHERE `owner` = ? AND `slot` BETWEEN 0 AND 4", owner)
    if sr then
        repeat
            used[sr:GetUInt32(0)] = true
        until not sr:NextRow()
    end

    local slot
    if forceSlot then
        -- GetPet() 只看得到世界里的宠物；临时收起（上坐骑等）时 CurrentPet 还在内存里，
        -- 只查 GetPet() 会写出第二行 slot=0，下一次存档会把其中一只删掉。
        if player:GetPet() or
            (player.GetTemporaryUnsummonedPetNumber and player:GetTemporaryUnsummonedPetNumber() ~= 0) then
            return nil, "先收好跟随中的宠物，才能占用槽位 0。"
        end
        if used[forceSlot] then
            return nil, "槽位 0 还被一行宠物记录占着，先处理它。"
        end
        slot = forceSlot
    else
        local maxSlots = MaxStableSlots(owner)
        for s = 1, maxSlots do
            if not used[s] then
                slot = s
                break
            end
        end
        if not slot then
            return nil, string.format("真实兽栏没有空闲格（已购买 %d 格），先购买兽栏格，或取出为跟随宠物。",
                maxSlots)
        end
    end

    -- 必须让核心的 ObjectMgr::GeneratePetNumber 发号：它维护自己的内存计数器，
    -- 用 MAX(id)+1 拿到的号之后会被核心发给新宠物，覆盖刚取出的这一行。
    if not player.GeneratePetNumber then
        return nil, "当前 mod-ale 缺少 player:GeneratePetNumber 绑定，无法安全分配宠物编号；请更新 mod-ale。"
    end
    local newId = player:GeneratePetNumber()
    if not newId or newId == 0 then
        return nil, "核心没有返回可用的宠物编号，中止操作，仓库没动。"
    end
    -- 正常情况下不会撞，但旧版脚本可能往 character_pet 里塞过高号。撞上时必须中止，
    -- 绝不能把已有的那一行当成「写回失败」清掉。
    if Count("SELECT COUNT(*) FROM " .. LIVE.pet .. " WHERE `id` = ?", newId) > 0 then
        return nil, "核心分配的编号 " .. newId .. " 已被占用，中止操作，仓库没动。"
    end

    Q("INSERT INTO " .. LIVE.pet ..
        " (`id`,`entry`,`owner`,`modelid`,`CreatedBySpell`,`PetType`,`level`,`exp`,`Reactstate`,`name`,`renamed`," ..
        "`slot`,`curhealth`,`curmana`,`curhappiness`,`savetime`,`abdata`) " ..
        "SELECT ?, `entry`, `owner`, `modelid`, `CreatedBySpell`, `PetType`, `level`, `exp`, `Reactstate`, `name`, " ..
        "`renamed`, ?, `curhealth`, `curmana`, `curhappiness`, ?, `abdata` FROM " .. WH.pet ..
        " WHERE `id` = ? AND `owner` = ?", newId, slot, os.time(), stashId, owner)

    if Count("SELECT COUNT(*) FROM " .. LIVE.pet .. " WHERE `id` = ? AND `owner` = ? AND `slot` = ?", newId, owner, slot) ~= 1 then
        return nil, "写回 " .. LIVE.pet .. " 失败，仓库数据保持原样。"
    end

    -- 这个新编号不应该有子表数据，清一下再灌入仓库里的存档
    PurgeLiveSubTables(newId)
    Q("INSERT INTO " .. LIVE.spell .. " (`guid`,`spell`,`active`) SELECT ?, `spell`, `active` FROM " .. WH.spell ..
        " WHERE `guid` = ?", newId, stashId)
    Q("INSERT INTO " .. LIVE.aura ..
        " (`guid`,`casterGuid`,`spell`,`effectMask`,`recalculateMask`,`stackCount`,`amount0`,`amount1`,`amount2`," ..
        "`base_amount0`,`base_amount1`,`base_amount2`,`maxDuration`,`remainTime`,`remainCharges`) " ..
        "SELECT ?, `casterGuid`, `spell`, `effectMask`, `recalculateMask`, `stackCount`, `amount0`, `amount1`, `amount2`, " ..
        "`base_amount0`, `base_amount1`, `base_amount2`, `maxDuration`, `remainTime`, `remainCharges` FROM " .. WH.aura ..
        " WHERE `guid` = ?", newId, stashId)
    Q("INSERT INTO " .. LIVE.cd .. " (`guid`,`spell`,`category`,`time`) SELECT ?, `spell`, `category`, `time` FROM " ..
        WH.cd .. " WHERE `guid` = ?", newId, stashId)
    Q("INSERT INTO " .. LIVE.dn ..
        " (`id`,`owner`,`genitive`,`dative`,`accusative`,`instrumental`,`prepositional`) " ..
        "SELECT ?, `owner`, `genitive`, `dative`, `accusative`, `instrumental`, `prepositional` FROM " .. WH.dn ..
        " WHERE `id` = ? AND `owner` = ?", newId, stashId, owner)

    local gotSpells = Count("SELECT COUNT(*) FROM " .. LIVE.spell .. " WHERE `guid` = ?", newId)
    DeleteStash(stashId, owner)

    -- 放回槽位 0 时顺带把宠物召出来；放回兽栏格只需刷新缓存
    local fresh = RefreshStable(player, slot == 0)
    local tail
    if slot == 0 and fresh then
        tail = player:GetPet() and "宠物已经跟在你身边，不用小退。"
            or "兽栏缓存已刷新，但宠物没能自动跟出来，按正常方式召唤即可。"
    else
        tail = RelogHint(fresh)
    end

    return { text = string.format(
        "「%s」Lv%d 已放回%s（新编号 %d，技能 %d 条）。%s",
        name, level, (slot == 0) and "槽位 0" or ("兽栏第 " .. slot .. " 格"), newId, gotSpells, tail) }, nil
end

function PWS.DropFromStash(player, stashId)
    local owner = player:GetGUIDLow()
    if Count("SELECT COUNT(*) FROM " .. WH.pet .. " WHERE `id` = ? AND `owner` = ?", stashId, owner) ~= 1 then
        return nil, "仓库里没有编号 " .. stashId .. " 的宠物。"
    end
    DeleteStash(stashId, owner)
    return { text = "仓库中编号 " .. stashId .. " 的宠物已删除，不可恢复。" }, nil
end

--------------------------------------------------------------------------------
-- 菜单
--------------------------------------------------------------------------------

function PWS.State(guid)
    local s = PWS.state[guid]
    if not s then
        s = { page = 1, box = {}, stash = {}, sel = nil }
        PWS.state[guid] = s
    end
    return s
end

local function Tell(player, text)
    player:SendBroadcastMessage("|cFF69CCF0[无限兽仓]|r " .. text)
end

local function CanUse(player)
    if not PWS.ready then
        Tell(player, "|cFFFF3030仓库表没建好，看 worldserver 启动日志。|r")
        return false
    end
    if (player:GetGMRank() or 0) < PWS.CFG.GM_RANK then
        Tell(player, "|cFFFF3030需要 GM 等级 >= " .. PWS.CFG.GM_RANK .. "。|r")
        return false
    end
    if player:IsInCombat() then
        Tell(player, "|cFFFF3030战斗中不要动宠物数据库，先脱战。|r")
        return false
    end
    return true
end

-- 写库节流：收纳/取出/删除都会同步跑一串 SQL 并短暂占用地图线程，不允许连点
local function CanWrite(player)
    local st = PWS.State(player:GetGUIDLow())
    local now = os.time()
    if st.lastWrite and (now - st.lastWrite) < PWS.CFG.COOLDOWN then
        Tell(player, string.format("|cFFFF3030慢一点，%d 秒内只能操作一次。|r",
            PWS.CFG.COOLDOWN - (now - st.lastWrite)))
        return false
    end
    st.lastWrite = now
    return true
end

local function Item(player, icon, text, intid, confirmText)
    if confirmText then
        player:GossipMenuAddItem(icon, text, 0, intid, false, confirmText, 0)
    else
        player:GossipMenuAddItem(icon, text, 0, intid)
    end
end

local function Open(player)
    player:GossipSendMenu(PWS.CFG.NPC_TEXT, player, PWS.CFG.MENU_ID)
end

local function SlotName(slot)
    if slot == 0 then
        return "跟随中"
    end
    return "兽栏" .. slot
end

local function DateText(unixTime)
    if not unixTime or unixTime <= 0 then
        return "时间未知"
    end
    return os.date("%Y-%m-%d %H:%M", unixTime)
end

function PWS.ShowMain(player)
    local owner = player:GetGUIDLow()
    local st = PWS.State(owner)
    st.box = ListStablePets(owner)
    st.stash = ListStashPets(owner)
    local bad = ListConflicts(owner)

    player:GossipClearMenu()
    Item(player, IC.DOT, string.format("|cFFFFD100无限兽仓|r 仓库 %d 只 · 在册 %d 只", #st.stash, #st.box), A.NOOP)
    if #bad > 0 then
        Item(player, IC.INTERACT, "|cFFFF3030异常：编号 " .. table.concat(bad, ",") .. " 同时在兽栏和仓库|r", A.NOOP)
    end

    local cur = player:GetPet()
    local curRow
    for _, p in ipairs(st.box) do
        if p.slot == 0 then
            curRow = p
            break
        end
    end
    if cur and curRow then
        Item(player, IC.MONEY, string.format("跟随中的 %s Lv%d → 收入仓库", curRow.name, curRow.level), A.PARK_CUR,
            string.format("把跟随中的「%s」整只收入仓库？收纳立刻生效。", curRow.name))
    elseif cur then
        Item(player, IC.DOT, "|cFF808080跟随中的不是猎人宠物|r", A.NOOP)
    else
        Item(player, IC.DOT, "|cFF808080跟随中的宠物：无|r", A.NOOP)
    end

    Item(player, IC.TRAINER, string.format("在册宠物（%d）", #st.box), A.BOXES)
    Item(player, IC.BATTLE, string.format("我的仓库（%d）", #st.stash), A.STASH)
    Item(player, IC.CHAT, "说明", A.HELP)
    Open(player)
end

function PWS.ShowBoxes(player)
    local st = PWS.State(player:GetGUIDLow())
    st.box = ListStablePets(player:GetGUIDLow())

    player:GossipClearMenu()
    Item(player, IC.DOT, string.format("|cFFFFD100在册宠物|r（跟随中 + 兽栏 4 格，共 %d 只）", #st.box), A.NOOP)
    if #st.box == 0 then
        Item(player, IC.DOT, "|cFF808080没有在册的猎人宠物|r", A.NOOP)
    end
    for i, p in ipairs(st.box) do
        local label = string.format("%d. %s Lv%d [%s] entry %d", i, p.name, p.level, SlotName(p.slot), p.entry)
        if p.slot == 0 then
            Item(player, IC.MONEY, label, A.PARK_CUR,
                string.format("把跟随中的「%s」整只收入仓库？收纳立刻生效。", p.name))
        else
            Item(player, IC.MONEY, label, A.PICK_BOX + i,
                string.format("把「%s」Lv%d（%s）整只收入仓库？收纳立刻生效。",
                    p.name, p.level, SlotName(p.slot)))
        end
    end
    Item(player, IC.CHAT, "返回主菜单", A.MAIN)
    Open(player)
end

function PWS.ShowStash(player)
    local st = PWS.State(player:GetGUIDLow())
    st.stash = ListStashPets(player:GetGUIDLow())

    local per = PWS.CFG.PER_PAGE
    local pages = math.max(1, math.ceil(#st.stash / per))
    if st.page > pages then
        st.page = pages
    end
    local first = (st.page - 1) * per + 1
    local last = math.min(#st.stash, first + per - 1)
    st.first = first

    player:GossipClearMenu()
    Item(player, IC.DOT, string.format("|cFFFFD100我的仓库|r 共 %d 只 · 第 %d/%d 页", #st.stash, st.page, pages), A.NOOP)
    if #st.stash == 0 then
        Item(player, IC.DOT, "|cFF808080空的，先去「在册宠物」收纳一只|r", A.NOOP)
    end
    for i = first, last do
        local p = st.stash[i]
        Item(player, IC.BATTLE,
            string.format("%d. %s Lv%d · %d技能 · %s", i, p.name, p.level, p.spells, DateText(p.savetime)),
            A.PICK_STASH + (i - first), string.format("打开「%s」的取回菜单？", p.name))
    end
    if st.page > 1 then
        Item(player, IC.CHAT, "<< 上一页", A.PREV)
    end
    if st.page < pages then
        Item(player, IC.CHAT, "下一页 >>", A.NEXT)
    end
    Item(player, IC.CHAT, "返回主菜单", A.MAIN)
    Open(player)
end

function PWS.ShowDetail(player)
    local st = PWS.State(player:GetGUIDLow())
    local sel = st.sel
    if not sel then
        return PWS.ShowStash(player)
    end

    player:GossipClearMenu()
    Item(player, IC.DOT, string.format("|cFFFFD100%s|r Lv%d entry %d · 编号 %d · %d技能 · 存于 %s",
        sel.name, sel.level, sel.entry, sel.id, sel.spells, DateText(sel.savetime)), A.NOOP)
    Item(player, IC.MONEY, "取出到空闲兽栏格", A.TAKE_BOX,
        string.format("把「%s」写回一个空闲兽栏格（换新编号）？", sel.name))
    Item(player, IC.TRAINER, "取出为跟随宠物（槽 0，需当前无宠物）", A.TAKE_CUR,
        string.format("把「%s」写回槽位 0 并立刻召唤出来？", sel.name))
    Item(player, IC.INTERACT, "|cFFFF3030彻底删除这只|r", A.DROP,
        string.format("确定删除仓库中的「%s」？行和技能/光环存档一起消失，不可恢复。", sel.name))
    Item(player, IC.CHAT, "返回仓库", A.STASH)
    Item(player, IC.CHAT, "返回主菜单", A.MAIN)
    Open(player)
end

function PWS.ShowHelp(player)
    player:GossipComplete()
    Tell(player, "|cFFFFD100流程|r：在册宠物 -> 收纳（立刻生效）；我的仓库 -> 取出 -> 立刻生效，不用小退。")
    Tell(player, "取出时会给宠物换一个新编号，pet_spell / pet_aura / 动作条存档一起搬回去，天赋保持不变。")
    Tell(player, "取消小退靠的是给 mod-ale 加的绑定 player:ReloadPetStable(summon)：按登录时的逻辑从 character_pet 重建 m_petStable 缓存。")
    Tell(player, "取出到槽位 0 会直接把宠物召出来；取出到兽栏格则只刷新缓存，兽栏界面立刻能看到。")
    Tell(player, "边界：只碰 owner = 自己 且 PetType = 1 的行；战斗中拒绝；写操作 " .. PWS.CFG.COOLDOWN .. " 秒一次；仓库表与 character_pet 完全独立。")
end

--------------------------------------------------------------------------------
-- 入口
--------------------------------------------------------------------------------

local function IsTrigger(msg)
    if type(msg) ~= "string" then
        return false
    end
    local text = msg:gsub("|r", ""):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("%s", ""):lower()
    for _, key in ipairs(PWS.CFG.KEYS) do
        if text == key then
            return true
        end
    end
    return false
end

function PWS.OpenMenu(player)
    if not CanUse(player) then
        return
    end
    PWS.ShowMain(player)
end

function PWS.OnSelect(event, player, object, sender, intid, code, menu_id)
    if not CanUse(player) then
        player:GossipComplete()
        return false
    end

    local st = PWS.State(player:GetGUIDLow())

    if intid == A.NOOP or intid == A.MAIN then
        return PWS.ShowMain(player)
    elseif intid == A.BOXES then
        return PWS.ShowBoxes(player)
    elseif intid == A.STASH then
        return PWS.ShowStash(player)
    elseif intid == A.HELP then
        return PWS.ShowHelp(player)
    elseif intid == A.PREV then
        st.page = math.max(1, st.page - 1)
        return PWS.ShowStash(player)
    elseif intid == A.NEXT then
        st.page = st.page + 1
        return PWS.ShowStash(player)
    end

    local function Done(result, err, refresh)
        if err then
            Tell(player, "|cFFFF3030" .. err .. "|r")
        elseif result then
            Tell(player, result.text)
        end
        return refresh(player)
    end

    if intid == A.PARK_CUR then
        if not CanWrite(player) then
            return PWS.ShowBoxes(player)
        end
        local result, err = PWS.ParkCurrent(player)
        return Done(result, err, PWS.ShowBoxes)
    end

    if intid >= A.PICK_BOX and intid < A.PICK_BOX + PWS.CFG.PER_PAGE then
        local p = st.box[intid - A.PICK_BOX]
        if not p then
            Tell(player, "列表已经变了，重新打开菜单。")
            return PWS.ShowBoxes(player)
        end
        if not CanWrite(player) then
            return PWS.ShowBoxes(player)
        end
        local result, err = PWS.ParkFromBox(player, p.id)
        return Done(result, err, PWS.ShowBoxes)
    end

    if intid >= A.PICK_STASH and intid < A.PICK_STASH + PWS.CFG.PER_PAGE then
        local p = st.stash[(st.first or 1) + (intid - A.PICK_STASH)]
        if not p then
            return PWS.ShowStash(player)
        end
        st.sel = p
        return PWS.ShowDetail(player)
    end

    local result, err
    if intid == A.TAKE_BOX or intid == A.TAKE_CUR or intid == A.DROP then
        if not CanWrite(player) then
            return PWS.ShowDetail(player)
        end
    end

    if intid == A.TAKE_BOX then
        result, err = PWS.TakeOut(player, st.sel and st.sel.id or 0, nil)
    elseif intid == A.TAKE_CUR then
        result, err = PWS.TakeOut(player, st.sel and st.sel.id or 0, 0)
    elseif intid == A.DROP then
        result, err = PWS.DropFromStash(player, st.sel and st.sel.id or 0)
    else
        Tell(player, "未知菜单项 " .. tostring(intid))
        return false
    end

    st.sel = nil
    return Done(result, err, PWS.ShowStash)
end

--------------------------------------------------------------------------------
-- 注册
--------------------------------------------------------------------------------

PWS.Setup()

-- 「兽仓」：说话（18）和密语（19）都能触发，返回 false 让这条消息不发出去
RegisterPlayerEvent(18, function(event, player, msg, type, lang)
    if not IsTrigger(msg) then
        return true
    end
    PWS.OpenMenu(player)
    return false, msg
end)

RegisterPlayerEvent(19, function(event, player, msg, type, lang, receiver)
    if not IsTrigger(msg) then
        return true
    end
    PWS.OpenMenu(player)
    return false, msg
end)

RegisterPlayerGossipEvent(PWS.CFG.MENU_ID, 2, PWS.OnSelect)

-- 下线清掉菜单缓存
RegisterPlayerEvent(4, function(event, player)
    PWS.state[player:GetGUIDLow()] = nil
end)
