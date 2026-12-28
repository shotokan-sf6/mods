-- capture_replay.lua (REFramework, Street Fighter 6)
-- Records every frame of a replay and auto-saves it to reframework/data/<replayid>.json
-- when the match ends. Based on rkaganda/SF6_replay_capture and rkaganda/sf6_replays_data,
-- with fixes plus inputs, burnout, battle stats and hit data.
--
-- Per frame, per player: action id/frame, HP, Drive, super, burnout, position/speed,
--   hitstun/blockstun/hitstop, invulnerability, juggle, combo count/damage, raw input bits.
-- Per hit: every numeric field of the victim's damage_info, the counter hit / punish counter flags
--   (victim_counter: dm = counter hit, fw = punish counter; v3.6), the hit's Drive drain and hitstun
--   (victim_hit, from pDmgHitDT), attacker combo count/damage.
-- Battle stats (perfect parries, throw techs, Drive Reversals, Drive Impacts, ...): saved only
--   when a value changes, so the file shows when each one happened.
-- Projectiles: every numeric field of the game's work slots, saved when a slot changes, and (v3.7) each live
--   slot's position every frame (projectile_pos: {frame, slot, x, y, vx}, the players' posX scale). v4.0 reads every
--   slot the game has; up to v3.9 only the first 16, so a round with more objects than that lost the later ones.
-- How it was read: info.capture (v4.0: in every capture) = script version, mode, fast-forward and its counters.
-- How the real match's rounds ended (v4.1): info.round_results[n].sa_gauge_start = both super gauges at the end of round n, out of
--   the replay. The batch recorder compares them with what was played: a replay can drift from the match.
--
-- When it was saved (v4.3): capture_status.json gets `saved` (the replay ID) and `saved_at` once the file is written.
--
-- Drawn frames a second (v4.4): info.capture.draw_rate, the average over the match (battle-frame mode).
--
-- Two ways of reading (v3.8), chosen in reframework/data/capture_mode.json. Same file format.
--   "regular" (the default, and whenever that file is missing): one read per DRAWN frame, as up to v3.7. Use with OBS.
--   "battle_frame": one read per BATTLE frame, right after app.BattleFlow.UpdateFrameEnd(), in replays only. With
--     "fast_forward": true the game also runs several battle frames per drawn frame during the fight.
--     A battle that isn't a replay is always read the regular way, at normal speed.
--   The match's own flow (fight_st, the timer's restart, the intro poses) moves on AFTER UpdateFrameEnd, so the last
--   battle frame before a drawing is read once more when the game draws, which is what the regular mode reads (v3.9).

-- Character names come from one place: reframework/data/sf6_moves/char_names.json ({"9": "Cammy", ...}), shared with
-- export_moves.lua and the analyzer. A character missing from it is saved as "char_<id>"; name it in the Move Export window.
local VERSION = "4.4"
local CHARACTERS = {}
local char_names_count = 0
local function load_char_names()
    local ok, saved = pcall(json.load_file, "sf6_moves/char_names.json")
    if ok and type(saved) == "table" then
        local n = 0
        for k, v in pairs(saved) do CHARACTERS[tonumber(k)] = v; n = n + 1 end
        char_names_count = n
    end
end
load_char_names()

local autosave = true
local capture_projectiles = true
local recording = true
local manual_filename = "replay.json"
local filename_changed

local replay, frames_captured, hits_captured
local last_error, last_saved
local last_stats, last_charge, last_proj
local match_ends            -- how the real match's rounds ended, read from the replay when it starts (read_match_ends)
local ends_tries = 0
local last_rec              -- the last frame written: what the next one is compared with (duplicates, new hits, empty slots)
local queue = {}            -- battle-frame mode: frames read in the hook, not yet written into the capture
local source                -- how this match is read: nil (not decided yet), "drawn" or "battle"; fixed for the whole match
local cap                   -- battle-frame mode: this match's counters, saved as info.capture
local game_saved = false
local saved                 -- the last capture saved by itself: { id =, at = }, for capture_status.json
local read_seconds = 0      -- regular mode: time spent reading this match's frames (info.capture)
local idle_frames = 0       -- frames spent out of a fight (fight_st 0)

local function clear()
    replay = { info = {}, frames = {}, hits = {}, stats = {}, charge = {}, projectiles = {}, projectile_pos = {} }
    frames_captured, hits_captured = 0, 0
    last_error, last_rec, queue, source, cap = nil, nil, {}, nil, nil
    match_ends, ends_tries = nil, 0
    read_seconds = 0
    last_stats = { {}, {} }
    last_charge = { "", "" }
    last_proj = {}
end
clear()

local function bitand(a, b)
    local result, bitval = 0, 1
    while a > 0 and b > 0 do
        if a % 2 == 1 and b % 2 == 1 then result = result + bitval end
        bitval = bitval * 2
        a = math.floor(a / 2)
        b = math.floor(b / 2)
    end
    return result
end

local function read_sfix(sfix_obj)
    if sfix_obj == nil then return nil end
    return tonumber(sfix_obj:call("ToString()"))
end

local function safe(fn, default)
    local ok, v = pcall(fn)
    if ok then return v end
    return default
end


-- read a managed array / List / dictionary-entries array into a Lua list (no pairs() on game objects)
local function to_list(arr)
    local out = {}
    if arr == nil then return out end
    local elems = safe(function() return arr:get_elements() end)
    if type(elems) == "table" then
        for _, v in ipairs(elems) do out[#out + 1] = v end
        return out
    end
    local items = safe(function() return arr._items end)
    local n = safe(function() return arr._size end)
    if items and n then
        for i = 0, n - 1 do out[#out + 1] = safe(function() return items[i] end) end
        return out
    end
    n = safe(function() return arr:get_size() end) or safe(function() return arr:call("get_Count()") end) or safe(function() return arr.Length end)
    if n then
        for i = 0, n - 1 do out[#out + 1] = safe(function() return arr[i] end) end
    end
    return out
end

-- every numeric / boolean instance field of a managed object or struct. v3.7: each type's field names are looked up
-- once and cached (the projectile slots asked for them 16 times a frame)
local field_names = {}
local function dump_fields(obj)
    local out = {}
    if obj == nil then return out end
    local td = safe(function() return obj:get_type_definition() end)
    if not td then return out end
    local key = safe(function() return td:get_full_name() end) or tostring(td)
    local list = field_names[key]
    if not list then
        list = {}
        for _, f in ipairs(td:get_fields()) do
            if not f:is_static() then list[#list + 1] = f:get_name() end
        end
        field_names[key] = list
    end
    for _, name in ipairs(list) do
        local v = safe(function() return obj[name] end)
        local t = type(v)
        if t == "number" or t == "boolean" then out[name] = v end
    end
    return out
end

local function enum_table(typename)
    local t = sdk.find_type_definition(typename)
    if not t then return {} end
    local out = {}
    for _, f in ipairs(t:get_fields()) do
        if f:is_static() then
            local v = safe(function() return f:get_data(nil) end)
            if type(v) == "number" then out[v] = f:get_name() end
        end
    end
    return out
end
local ACT_ST_NAMES = safe(function() return enum_table("nBattle.ACT_ST.ID") end, {})

-- serialise a table of numbers/booleans to a short string, for change detection
local function sig(t)
    local keys = {}
    for k in pairs(t) do keys[#keys + 1] = k end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do parts[#parts + 1] = k .. "=" .. tostring(t[k]) end
    return table.concat(parts, ",")
end

-- add move names from export_moves.lua's files, if they exist
local function attach_move_names()
    replay.move_names = {}
    for _, side in ipairs({ "p1", "p2" }) do
        local id = replay.info[side .. "_char_id"]
        local name = replay.info[side .. "_char"]
        if id and name then
            local file = string.format("sf6_moves/%02d_%s.json", id, name:gsub("[^%w%-]", "_"))
            local data = safe(function() return json.load_file(file) end)
            if data and data.moves then
                local m = {}
                for k, v in pairs(data.moves) do m[k] = v.name end
                replay.move_names[side] = m
            end
        end
    end
end

local function is_replay()
    local mgr = sdk.get_managed_singleton("app.BattleReplayDataManager")
    return mgr ~= nil and safe(function() return mgr:call("get_IsReplayFlow") end) == true
end

-- a number out of an array element: REFramework gives a plain number or a boxed one
local function to_number(v)
    if type(v) == "number" then return v end
    if v == nil then return nil end
    return safe(function() return v.mValue end) or safe(function() return v.m_value end)
end

-- the replay the game is playing (its entry in the replay list)
local function current_replay()
    local mgr = sdk.get_managed_singleton("app.BattleReplayDataManager")
    local list = mgr._ReplayList
    local k = safe(function() return mgr._CurrentReplayID end)
    if type(k) ~= "number" or k < 0 or k >= list._size then k = 0 end
    return list._items[k]
end

-- How each round of the real match ended, from the replay itself: both super gauges, the winner, the kind of finish. Despite its
-- name SAGaugeStart holds the gauges at the END of the round. Read when the match starts, because the game writes into RoundInfo
-- while it plays a replay. capture_check.py compares the playback with the gauges: now and then a replay plays another fight.
local function read_match_ends()
    if match_ends or ends_tries >= 300 then return end
    ends_tries = ends_tries + 1
    if not is_replay() then return end
    safe(function()
        local item = current_replay()
        local ends = { id = tostring(item.ReplayID) }
        for i, r in ipairs(to_list(item.ReplayData.ReplayInfo.RoundInfo)) do
            local g = to_list(safe(function() return r.SAGaugeStart end))
            local a, b = to_number(g[1]), to_number(g[2])
            ends[i] = { win_player = safe(function() return r.WinPlayerType end), finish_type = safe(function() return r.FinishType end),
                        sa_gauge_start = type(a) == "number" and type(b) == "number" and { a, b } or nil }
        end
        if ends[1] and ends[1].sa_gauge_start then match_ends = ends end
    end)
end

-- replay ID, player names and round results of the replay being watched
local function read_replay_info()
    load_char_names()  -- pick up names saved since the script loaded
    local mgr = sdk.get_managed_singleton("app.BattleReplayDataManager")
    if not mgr then return end
    local item = safe(function() return mgr._ReplayList._items[0] end)
    if not item then return end
    replay.info.replay_id = safe(function() return item.ReplayID end)
    replay.info.p1_name = safe(function() return item.ReplayInfo.player1_info.player.fighter_id end)
    replay.info.p2_name = safe(function() return item.ReplayInfo.player2_info.player.fighter_id end)
    replay.info.battle_type = safe(function() return item.ReplayInfo.replay_battle_type end)
    -- CFN ID (Buckler "short_id", the number in a profile's address) and rank info, when the replay data carries them
    for n, key in ipairs({ "player1_info", "player2_info" }) do
        local pi = safe(function() return item.ReplayInfo[key] end)
        local pl = pi and safe(function() return pi.player end)
        local side = "p" .. n
        local sid = pl and safe(function() return pl.short_id end)
        replay.info[side .. "_cfn_id"] = sid ~= nil and tostring(sid) or nil
        replay.info[side .. "_platform"] = pl and safe(function() return pl.platform_name end)
        replay.info[side .. "_mr"] = pi and safe(function() return pi.master_rating end)
        replay.info[side .. "_lp"] = pi and safe(function() return pi.league_point end)
        -- one-off discovery: list the field names on the player objects so missing IDs can be found
        if replay.info.player_fields == nil then
            replay.info.player_fields = {}
            for _, obj in ipairs({ pi, pl }) do
                local td = obj and safe(function() return obj:get_type_definition() end)
                if td then
                    for _, f in ipairs(td:get_fields()) do
                        replay.info.player_fields[#replay.info.player_fields + 1] = td:get_name() .. "." .. f:get_name()
                    end
                end
            end
        end
    end
    local rounds = safe(function() return item.ReplayData.ReplayInfo.RoundInfo end)
    if rounds then
        replay.info.round_results = {}
        for i, r in ipairs(to_list(rounds)) do
            replay.info.round_results[#replay.info.round_results + 1] = {
                round = i, win_player = safe(function() return r.WinPlayerType end),
                finish_type = safe(function() return r.FinishType end) }
        end
        if match_ends and match_ends.id == tostring(replay.info.replay_id) then
            local changed = {}
            for i, r in ipairs(replay.info.round_results) do
                local e = match_ends[i] or {}
                r.sa_gauge_start = e.sa_gauge_start
                for _, k in ipairs({ "win_player", "finish_type" }) do
                    if e.sa_gauge_start and e[k] ~= r[k] then changed[k] = true end
                end
            end
            for k in pairs(changed) do       -- the game replaced the match's result with the playback's
                replay.info.round_info_changed = replay.info.round_info_changed or {}
                table.insert(replay.info.round_info_changed, k)
            end
        end
    end
end

local function save(filename)
    safe(attach_move_names)
    local how = cap or { version = VERSION, mode = "regular", fast_forward = false, read_seconds = read_seconds }
    how.frames, how.top_slot = frames_captured, last_rec and last_rec.top
    replay.info.capture = how
    if json.dump_file(filename, replay) then
        last_saved = filename .. " (" .. frames_captured .. " frames, " .. hits_captured .. " hits)"
        return true
    end
    last_error = "Save failed: " .. filename
    return false
end

local function read_player(i, cPlayer, cTeam, engine, inputInfo)
    local pl, team = cPlayer[i], cTeam[i]
    local p = {}
    p.action_id = safe(function() return engine:get_ActionID() end)
    p.action_frame = safe(function() return math.floor(read_sfix(engine:get_ActionFrame())) end)
    p.end_frame = safe(function() return math.floor(read_sfix(engine:get_ActionFrameNum())) end)
    p.margin_frame = safe(function() return math.floor(read_sfix(engine:get_MarginFrame())) end)
    p.hp = pl.vital_new
    p.hp_recoverable_cap = safe(function() return pl.heal_new end)
    p.hp_cooldown = pl.healing_wait
    p.drive = pl.focus_new
    p.drive_cooldown = pl.focus_wait
    p.burnout = safe(function() return pl.incapacitated end)
    p.super = team.mSuperGauge
    p.combo_count = safe(function() return team.mComboCount end)
    p.combo_damage = safe(function() return team.mComboDamage end)
    p.dir = (bitand(pl.BitValue, 128) == 128) and 1 or 0
    p.hitstop = pl.hit_stop
    p.hitstun = pl.damage_time
    p.blockstun = pl.guard_time
    p.stance = pl.pose_st
    p.act_st = pl.act_st
    p.act_st_name = ACT_ST_NAMES[pl.act_st]
    p.throw_invuln = pl.catch_muteki
    p.full_invuln = pl.muteki_time
    p.juggle = pl.combo_dm_air
    p.buff = pl.style_timer
    p.dizzy = safe(function() return pl.piyo_now_flag end)   -- stunned (dizzy), e.g. a Drive Impact on a burned-out opponent who blocked (2026-12-02)
    p.posX = pl.pos.x.v / 6553600.0
    p.posY = pl.pos.y.v / 6553600.0
    p.spdX = pl.speed.x.v / 6553600.0
    p.spdY = pl.speed.y.v / 6553600.0
    p.pushback = safe(function() return pl.vector_zuri.speed.v / 6553600.0 end)
    if inputInfo then
        p.input = safe(function() return inputInfo._InputNew.u32 end)
        p.input_side = safe(function() return inputInfo.InputSide end)
    end
    return p
end

-- ---------------------------------------------------------------- reading one frame
-- the battle's own objects, or nil outside a battle
local function open_battle()
    local gBattle = sdk.find_type_definition("gBattle")
    if not gBattle then return end
    local sRound = gBattle:get_field("Round"):get_data(nil)
    local sGame = gBattle:get_field("Game"):get_data(nil)
    if not sRound or not sGame then return end
    return gBattle, sRound, sGame
end

-- control types and characters. Read every drawn frame: on the first fight frame the ids can still be from an earlier match
local function read_live_info(gBattle)
    if replay.info.p1_control == nil then
        local fInput = safe(function() return gBattle:get_field("Input"):get_data(nil) end)
        local in1 = fInput and safe(function() return fInput.StorageData.Info[0] end)
        local in2 = fInput and safe(function() return fInput.StorageData.Info[1] end)
        if in1 then
            replay.info.p1_control = safe(function() return in1.CommandType end)
            replay.info.p2_control = safe(function() return in2.CommandType end)
            replay.info.note = "control: CommandType per player (Classic/Modern); input: raw bits, decoded later"
        end
    end
    local sPlayer = gBattle:get_field("Player"):get_data(nil)
    replay.info.p1_char_id = safe(function() return sPlayer.mPlayerType[0].mValue end)
    replay.info.p2_char_id = safe(function() return sPlayer.mPlayerType[1].mValue end)
    replay.info.p1_char = CHARACTERS[replay.info.p1_char_id] or ("char_" .. tostring(replay.info.p1_char_id))
    replay.info.p2_char = CHARACTERS[replay.info.p2_char_id] or ("char_" .. tostring(replay.info.p2_char_id))
end

local function read_both(gBattle)
    local cPlayer = gBattle:get_field("Player"):get_data(nil).mcPlayer
    local cTeam = gBattle:get_field("Team"):get_data(nil).mcTeam
    local latest = gBattle:get_field("Rollback"):get_data():GetLatestEngine()
    local e1 = latest.ActEngines[0]._Parent._Engine
    local e2 = latest.ActEngines[1]._Parent._Engine
    local fInput = safe(function() return gBattle:get_field("Input"):get_data(nil) end)
    local in1 = fInput and safe(function() return fInput.StorageData.Info[0] end)
    local in2 = fInput and safe(function() return fInput.StorageData.Info[1] end)
    return read_player(0, cPlayer, cTeam, e1, in1), read_player(1, cPlayer, cTeam, e2, in2), cPlayer
end

-- ---------------------------------------------------------------- projectiles
-- The game has about 256 work slots and hands them out in order: a new object takes the next slot, a slot isn't used again
-- within a round, and an object that is gone keeps its slot until the round is over (400 captures, 5,167 objects,
-- 2026-12-23: never a lower slot, never more than 4 slots skipped). So each frame looks at slots 1 to 16 and at those up
-- to SLOTS_AHEAD past the highest one used so far, plus SLOTS_SWEEP of the rest in turn, in case a slot is ever given out
-- of order (it is then found within half a second, and read from there on). What is read of a slot:
--   empty now and the frame before: only mActionId
--   gone (routine_0 = 3) for SLOT_GONE frames: only the three fields that would show a new object. In 1,661 objects nothing
--     changed any more by then, the position included.
--   anything else: every field, and the position
local SLOTS_FIRST, SLOTS_AHEAD, SLOTS_SWEEP, SLOT_GONE = 16, 12, 8, 10

local function slot_head(works, list, n)
    local w = list and list[n] or works:get_element(n - 1)
    return w, w.mActionId
end
local function slot_id(w) return w.mActUniqueId, w.routine_0 end

-- rec.state[n] = what is known of a slot (kept from record to record, never changed in place), rec.top = highest slot used,
-- rec.slots = the slots with something to write
local function read_slots(gBattle, rec, prev, timer)
    rec.top = prev and prev.top or 0
    for n, st in pairs(prev and prev.state or {}) do rec.state[n] = st end
    local works = safe(function() return gBattle:get_field("Work"):get_data(nil).Global_work end)
    if not works then return end
    local list
    if safe(function() return works:get_element(0) end) == nil then list = to_list(works) end
    local size = list and #list or safe(function() return works:get_size() end) or SLOTS_FIRST

    local function read(n)
        local ok, w, aid = pcall(slot_head, works, list, n)
        if not ok then w, aid = nil, nil end
        local old = rec.state[n]
        if aid == -1 or (n > SLOTS_FIRST and aid == nil) then
            if old and old.aid == -1 or not old and n > SLOTS_FIRST then return end
        elseif aid ~= nil and n > rec.top then
            rec.top = n
        end
        if old and old.gone and old.gone >= SLOT_GONE and aid == old.aid then
            local ok2, uid, r0 = pcall(slot_id, w)
            if ok2 and uid == old.uid and r0 == 3 then
                rec.slots[#rec.slots + 1] = { n = n, x = old.x, y = old.y, vx = old.vx }
                return
            end
        end
        local slot = { n = n, fields = dump_fields(w) }
        local st = { aid = aid, uid = slot.fields.mActUniqueId }
        if slot.fields.routine_0 == 3 and aid ~= -1 then st.gone = (old and old.aid == aid and old.uid == st.uid and old.gone or 0) + 1 end
        if aid ~= nil and aid ~= -1 then
            slot.x = safe(function() return w.pos.x.v / 6553600.0 end)
            if slot.x then
                slot.y = safe(function() return w.pos.y.v / 6553600.0 end, 0)
                slot.vx = safe(function() return w.speed.x.v / 6553600.0 end, 0)
            end
            st.x, st.y, st.vx = slot.x, slot.y, slot.vx
        end
        rec.state[n] = st
        rec.slots[#rec.slots + 1] = slot
    end

    local n = 0
    while n < size and n < math.max(SLOTS_FIRST, rec.top + SLOTS_AHEAD) do n = n + 1; read(n) end
    local rest = size - n
    if rest > 0 then
        local from = (timer * SLOTS_SWEEP) % rest
        for k = 0, math.min(SLOTS_SWEEP, rest) - 1 do read(n + 1 + (from + k) % rest) end
    end
end

-- Read the game's present state into a record. `prev` is the record before it: nil when there is none. Returns nil when
-- nothing changed since prev (paused). Nothing is written into the capture here: commit() does that.
local function sample(gBattle, sRound, sGame, prev)
    local round_number, stage_timer = sRound.RoundNo, sGame.stage_timer
    if round_number == nil or stage_timer == nil then return end
    local round_timer = safe(function() return sRound.play_timer end)
    local p1, p2, cPlayer = read_both(gBattle)

    local key = table.concat({ tostring(round_number), tostring(stage_timer),
        tostring(p1.action_id), tostring(p1.action_frame), tostring(p2.action_id), tostring(p2.action_frame),
        tostring(p1.posX), tostring(p2.posX), tostring(p1.input), tostring(p2.input),
        tostring(p1.hp), tostring(p2.hp) }, ":")
    if prev and key == prev.key then return end

    local rec = { key = key, hits = {}, slots = {}, state = {}, top = 0,
        frame = { round = round_number, round_timer = round_timer, stage_timer = stage_timer, fight_st = sGame.fight_st, p1 = p1, p2 = p2 } }

    -- hit events: hitstun starts on a player, or the attacker's combo count goes up
    local players = { p1, p2 }
    local before = prev and { prev.frame.p1, prev.frame.p2 } or { {}, {} }
    for v = 1, 2 do
        local a = 3 - v
        local victim, attacker = players[v], players[a]
        local new_stun = (victim.hitstun or 0) > 0 and (before[v].hitstun or 0) == 0
        local combo_up = (attacker.combo_count or 0) > (before[a].combo_count or 0)
        if new_stun or combo_up then
            rec.hits[#rec.hits + 1] = {
                round = round_number, stage_timer = stage_timer,
                attacker = "p" .. a, victim = "p" .. v,
                attacker_action_id = attacker.action_id, attacker_action_frame = attacker.action_frame,
                attacker_combo_count = attacker.combo_count, attacker_combo_damage = attacker.combo_damage,
                victim_action_id = victim.action_id, victim_hp = victim.hp, victim_posY = victim.posY,
                victim_damage_info = dump_fields(safe(function() return cPlayer[v - 1].damage_info end)),
                -- counter hit / punish counter, read from the game (v3.6, probe 2026-12-04): dm = counter hit,
                -- fw = punish counter; set on the first hit of a combo, cleared on later hits
                victim_counter = {
                    dm = safe(function() return cPlayer[v - 1].counter_dm_flag end),
                    fw = safe(function() return cPlayer[v - 1].counter_fw_flag end),
                    trg = safe(function() return cPlayer[v - 1].counter_trg end),
                },
                -- the hit's own data: Drive drained (FocusTgt, negative on punish counters and Drive Impact), hitstun, damage
                victim_hit = (function()
                    local d = safe(function() return cPlayer[v - 1].pDmgHitDT end)
                    if not d then return nil end
                    local out = {}
                    for _, k in ipairs({ "FocusTgt", "FocusOwn", "SuperTgt", "SuperOwn", "DmgType", "DmgKind", "DmgValue", "HitStun", "HitStopTarget", "ComboAdd", "JuggleAdd" }) do
                        out[k] = safe(function() return d[k] end)
                    end
                    return out
                end)(),
            }
        end
    end

    local sStats = safe(function() return gBattle:get_field("Stats"):get_data(nil) end)
    if sStats then
        rec.stats = {}
        for pi = 1, 2 do rec.stats[pi] = dump_fields(safe(function() return sStats.Info[pi - 1] end)) end
    end

    local storage = safe(function() return gBattle:get_field("Command"):get_data(nil).StorageData end)
    if storage then
        rec.charge = {}
        for pi = 1, 2 do
            local infos = safe(function() return storage.UserEngines[pi - 1].m_charge_infos end)
            if infos then
                local list = {}
                for _, info in ipairs(to_list(infos)) do list[#list + 1] = dump_fields(info) end
                rec.charge[pi] = list
            end
        end
    end

    if capture_projectiles then read_slots(gBattle, rec, prev, stage_timer) end
    return rec
end

-- write a record into the capture; the change-only lists (stats, charge, projectiles) are compared here
local function commit(rec)
    local idx = frames_captured + 1
    local f = rec.frame
    f.i = idx
    table.insert(replay.frames, f)
    frames_captured = idx
    for _, h in ipairs(rec.hits) do
        h.frame = idx
        table.insert(replay.hits, h)
        hits_captured = hits_captured + 1
    end
    if rec.stats then
        for pi = 1, 2 do
            local cur = rec.stats[pi]
            local diff, any = {}, false
            for k, val in pairs(cur) do
                if last_stats[pi][k] ~= val then diff[k] = val; any = true end
            end
            if any then
                table.insert(replay.stats, { frame = idx, round = f.round, stage_timer = f.stage_timer, player = "p" .. pi, changed = diff })
                last_stats[pi] = cur
            end
        end
    end
    -- charge state (charge characters): saved when it changes
    for pi = 1, 2 do
        local list = rec.charge and rec.charge[pi]
        if list then
            local parts = {}
            for _, d in ipairs(list) do parts[#parts + 1] = sig(d) end
            local s = table.concat(parts, "|")
            if s ~= last_charge[pi] then
                last_charge[pi] = s
                table.insert(replay.charge, { frame = idx, player = "p" .. pi, charges = list })
            end
        end
    end
    -- projectile_pos: {frame, slot, x, y, vx}, same scale as the players' posX
    for _, slot in ipairs(rec.slots) do
        local s = slot.fields and sig(slot.fields)
        if s and s ~= last_proj[slot.n] then
            last_proj[slot.n] = s
            table.insert(replay.projectiles, { frame = idx, slot = slot.n, fields = slot.fields })
        end
        if slot.x then table.insert(replay.projectile_pos, { idx, slot.n, slot.x, slot.y, slot.vx }) end
    end
    last_rec = { key = rec.key, frame = f, state = rec.state, top = rec.top }
end

-- match over (fight_st 7): auto-save once as <replayid>.json, then reset for the next replay
local function match_over()
    if autosave and not game_saved and frames_captured > 0 then
        read_replay_info()
        local id = replay.info.replay_id
        local name = (id and tostring(id) ~= "") and (tostring(id) .. ".json") or ("replay_" .. os.time() .. ".json")
        local done = save(name)
        if done then clear(); saved = { id = tostring(id or ""), at = os.time(), new = true } end
        game_saved = true
        return done
    end
end

-- not in a fight (menus, loading): a replay left before its end (fight_st 7) never saves; drop its frames once we've been
-- out of a fight for ~5 s, or they get glued onto the start of the next replay's capture.
local function no_fight()
    idle_frames = idle_frames + 1
    if idle_frames > 300 and frames_captured > 0 and not game_saved then
        clear(); last_saved = "discarded an unfinished replay"
    end
end

local decide_source

-- the regular reader: one drawn frame
local function read_frame()
    local gBattle, sRound, sGame = open_battle()
    if not gBattle then return end
    local fight_st = sGame.fight_st
    if fight_st == 7 then match_over(); return end
    if fight_st == 0 then
        no_fight()
        if frames_captured == 0 then source = nil end
        return
    end
    if not source then decide_source() end
    if source == "battle" then return end      -- the hook reads this match
    idle_frames = 0
    game_saved = false
    if sRound.RoundNo == nil or sGame.stage_timer == nil then return end
    read_live_info(gBattle)
    read_match_ends()
    local t0 = os.clock()
    local rec = sample(gBattle, sRound, sGame, last_rec)
    if rec then commit(rec) end
    read_seconds = read_seconds + (os.clock() - t0)
end

-- ---------------------------------------------------------------- battle-frame mode (v3.8)
-- capture_mode.json, written by batch_record.py --no-obs (or by hand):
--   mode            "regular" or "battle_frame"
--   fast_forward    true = several battle frames per drawn frame during the fight (battle_frame mode, replays only)
--   until           os.time() after which the file counts as "regular" (batch_record.py renews it while it runs, so a
--                   crashed run can't leave the game in this mode); no value = no limit
--   token           any text, copied into capture_status.json so the writer can see that its file was picked up
--   max_per_draw    battle frames per drawn frame while fast, 2 to 15 (default 15: the game's rollback never replays
--                   more than 15 frames in one step, and higher values are reported to give wrong frames)
--   end_margin      battle frames before the end of a round that play at normal speed (default 45, never under 20)
--   super_margin    the same for a round that ends on a super or Critical Art, or whose ending can't be read (default 600)
--   super_live      true = in that last stretch the game stays fast until a super starts (a super gauge loses a bar or more in one
--                   battle frame) and plays at normal speed from there to the round's end (v4.3). The stretch is super_margin for a
--                   Super Art and ca_margin for the rest. If a super started in the 700 frames before the stretch, or a gauge can't be
--                   read, all of it plays at normal speed. Default false
--   ca_margin       the stretch for a Critical Art or an unknown ending with super_live (default 700, never under super_margin).
--                   Measured 2026-12-24 on 468 rounds, from the super's start to the K.O.: Super Arts up to 571, Critical Arts up to 659
--   round_call      true = also fast through the round call (fight_st 3, 190 battle frames). Default false
--   intro           true = also fast through the character intros (fight_st 2, 260 battle frames). Default false
--   Between a round's end and the next round call the speed is normal unless one of these two is set (v4.2). Never after the last
--   round, nor after a round won by a super or Critical Art:
--   wait_pace       battle frames per drawn frame in the wait after a round (fight_st 6), 1 to 15, fractions allowed. Default 1.
--                   Most of the wait at 15 made it 372 battle frames long instead of 301 (2026-12-23): the game seems to want
--                   some real time there as well, so an even pace. The pace is meant for 60 drawn frames a second: when the game draws more,
--                   each one gets a smaller share, never less than its own battle frame, so that the wait doesn't get longer (v4.4)
--   ko_tail         true = also fast through 80 battle frames of the round's end (fight_st 5). Default false
--   last_ko_tail    true = the same after the last round, when no super ended it (v4.3). Default false
--   after_match     true = also fast from the match's end (fight_st 7) to the result menu, once the capture is saved (v4.3). Default false
--   short_tail      true = a normal round end needs only 20 frames at normal speed instead of end_margin. Default false
--   self_check      true (default) = compare the two readings of each drawn frame's last battle frame (info.capture.check)
--   read_at         "after" (default) or "before" UpdateFrameEnd's own code
local MODE_FILE, STATUS_FILE = "capture_mode.json", "capture_status.json"
local KEEP = 16             -- frames held back in the queue: a re-simulated frame replaces its first version there
local MODE_DEFAULT = { mode = "regular", fast_forward = false, max_per_draw = 15, end_margin = 45, super_margin = 600,
                       round_call = false, intro = false, short_tail = false, wait_pace = 1, ko_tail = false, self_check = true, read_at = "after",
                       super_live = false, ca_margin = 700, last_ko_tail = false, after_match = false }
local BAR = 9000            -- a super gauge that loses this much in one battle frame: a super has started (one bar is 10000)
local SUPER_LASTS = 700     -- battle frames within which a super that has started can still end the round
local USUAL_RATE, MORE_THAN_USUAL = 60, 66      -- drawn frames a second wait_pace is meant for; from where on the game counts as drawing more
local AFTER_MATCH = 400     -- battle frames that may be added after the match; what follows waits for the menu
local mode = {}
for k, v in pairs(MODE_DEFAULT) do mode[k] = v end
local mode_time, status_time = 0, 0
local hooks = nil           -- nil = not installed (regular mode never installs them); then { frame = bool, loop = bool }
local refused               -- token of the run that was switched off in the menu: its renewals of the file don't count
local over = false          -- the hook saw the match end; on_frame saves
local fresh = false         -- the queue's last frame was read in the hook since the last drawn frame
local in_draw = 0           -- battle frames since the last drawn frame
local ff = { go = false }   -- fast-forward: go = the next battle frame may be added to this drawn frame
local rate = { n = 0 }      -- drawn frames a second, measured anew every quarter of a second: { t = since, n = drawn frames, now = the last result }
local after                 -- the capture is saved and the match's end may play fast: { left = battle frames, go = as ff.go }
local after_frames = 0      -- battle frames added after the last match (capture_status.json; the capture is on the disk by then)

local function num(v, default, lo, hi)
    v = tonumber(v) or default
    return math.max(lo, math.min(hi, v))
end

local function load_mode()
    local ok, file = pcall(json.load_file, MODE_FILE)
    local m = {}
    for k, v in pairs(MODE_DEFAULT) do m[k] = v end
    if ok and type(file) == "table" then
        for k, v in pairs(file) do m[k] = v end
    end
    if m.mode ~= "battle_frame" or (refused and m.token == refused) or (tonumber(m["until"]) and os.time() > tonumber(m["until"])) then
        m.mode, m.fast_forward = "regular", false
    end
    m.fast_forward = m.fast_forward == true
    m.max_per_draw = math.floor(num(m.max_per_draw, 15, 2, 15))
    m.end_margin = num(m.end_margin, 45, 20, 100000)
    m.super_margin = num(m.super_margin, 600, m.end_margin, 100000)
    if m.short_tail == true then m.end_margin = 20 end
    m.wait_pace = num(m.wait_pace, 1, 1, 15)
    m.ca_margin = num(m.ca_margin, 700, m.super_margin, 100000)
    for _, k in ipairs({ "super_live", "last_ko_tail", "after_match" }) do m[k] = m[k] == true end
    mode = m
end

-- battle frames with inputs in each round of the replay being played: the round ends on that stage_timer (checked on
-- captures: fight_st 5 starts exactly there). The replay's InputData is a byte stream: one opcode per battle frame
-- (00 no change, 80-BF one button changed, 4p-7p the low 1-4 bytes of the inputs of player p, both when p = 3) between
-- the marks 01 (round starts, 1 more byte) and 03 (round over); 06 is the header (21 more bytes), 07 and 08 carry 1 byte.
local function input_lengths(bytes)
    local lengths, count = {}, nil
    local i, n = 1, #bytes
    while i <= n do
        local op = bytes[i]
        local kind, who, skip = op // 16, op % 16, 0
        if op == 0x01 then count, skip = 0, 1
        elseif op == 0x03 then
            if count then lengths[#lengths + 1] = count end
            count = nil
        elseif op == 0x06 then skip = 21
        elseif op == 0x07 or op == 0x08 then skip = 1
        elseif op == 0x00 or (kind >= 8 and kind <= 11) then
            if count then count = count + 1 end
        elseif kind >= 4 and kind <= 7 and who >= 1 and who <= 3 then
            skip = (kind - 3) * (who == 3 and 2 or 1)
            if count then count = count + 1 end
        elseif op ~= 0x04 then
            return nil, string.format("unknown code %02X at byte %d", op, i - 1)
        end
        i = i + 1 + skip
    end
    return lengths
end

-- round lengths and how each round ends (super or not), from the replay the game is playing
local function read_plan()
    local data = current_replay().ReplayData
    local bytes = {}
    for i, v in ipairs(to_list(data.InputData)) do
        local b = to_number(v)
        if type(b) ~= "number" then return nil, "the replay's input bytes can't be read" end
        bytes[i] = b
    end
    if bytes[1] ~= 0x06 then return nil, "the replay's input data doesn't start as expected" end
    local lengths, why = input_lengths(bytes)
    if not lengths then return nil, why end
    if #lengths == 0 then return nil, "no round in the replay's input data" end
    -- super: the round ends on a super (6 = Super Art, 7 = Critical Art) or its ending can't be read. hidden: the code names something
    -- else (4 = double K.O., 8 likely a perfect), but a super can have been behind it; only super_live looks at that
    local plan = { lengths = lengths, super = {}, hidden = {}, art = {} }
    local rounds = to_list(safe(function() return data.ReplayInfo.RoundInfo end))
    for r = 1, #lengths do
        local finish = rounds[r] and safe(function() return rounds[r].FinishType end)
        plan.super[r] = type(finish) ~= "number" or finish == 0 or finish == 6 or finish == 7
        plan.hidden[r], plan.art[r] = finish == 4 or finish == 8, finish == 6
    end
    return plan
end

-- fast-forward is off for the rest of this match
local function ff_stop(why)
    ff.go, ff.on = false, false
    if cap and not cap.fast_stopped then cap.fast_stopped = why end
end

-- decide how this match is read, once, on its first frame
function decide_source()
    source = "drawn"
    if mode.mode ~= "battle_frame" or not (hooks and hooks.frame) or not is_replay() then return end
    source = "battle"
    queue, over, fresh = {}, false, false
    cap = { version = VERSION, mode = "battle_frame", read_at = mode.read_at, fast_forward = mode.fast_forward, max_per_draw = mode.max_per_draw,
            end_margin = mode.end_margin, super_margin = mode.super_margin, round_call = mode.round_call == true,
            intro = mode.intro == true, short_tail = mode.short_tail == true, wait_pace = mode.wait_pace,
            ko_tail = mode.ko_tail == true, flow_changes = 0,
            super_live = mode.super_live, ca_margin = mode.super_live and mode.ca_margin or nil, last_ko_tail = mode.last_ko_tail,
            after_match = mode.after_match, slowed = {},
            battle_frames = 0, drawn_frames = 0, added_frames = 0, missing_frames = 0, resimulated = 0, resimulated_late = 0, timer_restarts = 0,
            read_errors = 0, hook_seconds = 0, check = { frames = 0, unmatched = 0, different = {} } }
    ff = { go = false, on = mode.fast_forward and hooks.loop, fight_draws = 0, tries = 0, credit = 0 }
    if mode.fast_forward and not hooks.loop then ff_stop("app.BattleRollback.UpdateLoopCondition not found") end
end

-- super_live: when did the last super of this round start? Called for every battle frame that was read.
local function watch_super(f)
    local w = ff.watch
    if not w or w.round ~= f.round then w = { round = f.round }; ff.watch = w end
    if f.fight_st ~= 4 then return end
    local now = { f.p1.super, f.p2.super }
    if type(now[1]) ~= "number" or type(now[2]) ~= "number" then w.blind = true; return end
    if w.last and (w.last[1] - now[1] >= BAR or w.last[2] - now[2] >= BAR) then w.at = f.stage_timer end
    w.last = now
end

-- super_live: the timer the round's last stretch starts on, and whether it plays at normal speed: "super" = one has started, "gauge" = can't be
-- told. nil = nothing yet, or a round that isn't watched
local function last_stretch(round)
    local plan, w = ff.plan, ff.watch
    if not mode.super_live or not (plan.super[round + 1] or plan.hidden[round + 1]) then return end
    local from = plan.lengths[round + 1] - (plan.art[round + 1] and mode.super_margin or mode.ca_margin)
    if not w or w.round ~= round or w.blind then return from, "gauge" end
    return from, w.at and w.at >= from - SUPER_LASTS and "super" or nil
end

-- may the game add another battle frame to this drawn frame, given the state it just reached?
local function ff_allowed(fight_st, round, timer)
    if not ff.on or not ff.plan or not mode.fast_forward then return false end
    -- the intro has 260 battle frames, timers 5 to 264 (the same in 700 captures); the last 20 at normal speed
    if fight_st == 2 then return mode.intro == true and timer >= 10 and timer < 245 end
    local len = ff.plan.lengths[round + 1]
    if not len then return false end
    local from, slow = last_stretch(round)
    if fight_st == 5 or fight_st == 6 then
        local last = round + 1 >= #ff.plan.lengths
        if ff.plan.super[round + 1] or slow then return false end
        if fight_st == 6 then return not last and ff.credit >= 1 end
        -- fight_st 5 took 124 to 350 frames in our captures: only a part every round has
        return (last and mode.last_ko_tail or not last and mode.ko_tail == true) and timer >= len + 30 and timer < len + 110
    end
    local stop = len - (ff.plan.super[round + 1] and not from and mode.super_margin or mode.end_margin)
    if from and slow and timer >= from then
        if fight_st == 4 and ff.slowed ~= round then
            ff.slowed = round
            table.insert(cap.slowed, { round = round + 1, stage_timer = timer, why = slow })
        end
        return false
    end
    if timer >= stop then return false end
    if fight_st == 4 then return ff.fight_draws >= 10 end     -- let the replay's own flow reach the fight first
    return fight_st == 3 and mode.round_call == true and timer >= 2
end

local function section(f) return (f.fight_st == 1 or f.fight_st == 2) and "intro" or "round" end

-- one battle frame (called from the hook): read it and queue it. No file, no text output here.
local function read_battle_frame()
    ff.go = false
    local gBattle, sRound, sGame = open_battle()
    if not gBattle then return end
    local fight_st = sGame.fight_st
    if fight_st == 7 then
        if source == "battle" and not game_saved then over = true end
        return
    end
    if fight_st == 0 then return end
    if not source then decide_source() end
    if source ~= "battle" then
        -- the game may say "replay" only a little after the battle has started: start over if it does so during the intro
        if mode.mode ~= "battle_frame" or fight_st > 2 or not is_replay() then return end
        clear(); decide_source()
        if source ~= "battle" then return end
        cap.late_start = true
    end
    idle_frames, game_saved = 0, false
    cap.battle_frames = cap.battle_frames + 1

    local prev = queue[#queue] or last_rec
    local round, timer = sRound.RoundNo, sGame.stage_timer
    if round == nil or timer == nil then return end
    if prev and prev.frame.round == round and section(prev.frame) == section({ fight_st = fight_st }) then
        local back = prev.frame.stage_timer - timer
        if back >= 0 and back < KEEP then
            -- the same frame again: paused, or simulated a second time by the rollback. The last version counts.
            if back > 0 then cap.resimulated = cap.resimulated + 1 end
            fresh = false
            while #queue > 0 and queue[#queue].frame.round == round and section(queue[#queue].frame) == section({ fight_st = fight_st })
                  and queue[#queue].frame.stage_timer >= timer do
                table.remove(queue)
            end
            prev = queue[#queue] or last_rec
            if prev and prev.frame.round == round and section(prev.frame) == section({ fight_st = fight_st }) and prev.frame.stage_timer >= timer then
                if back > 0 then cap.resimulated_late = cap.resimulated_late + 1; ff_stop("a written frame was simulated again") end
                return
            end
        elseif back >= KEEP then
            cap.timer_restarts = cap.timer_restarts + 1       -- the game waited, then started the round's timer again
        elseif back < -1 then
            cap.missing_frames = cap.missing_frames - back - 1
            ff_stop("battle frames were missed")
        end
    end
    local rec = sample(gBattle, sRound, sGame, prev)
    if rec then queue[#queue + 1] = rec; fresh = true end
    if rec then watch_super(rec.frame) end
    ff.waiting = fight_st == 6
    ff.go = ff_allowed(fight_st, round, timer)
end

-- Read the last battle frame again, now that the match's flow has moved on: fight_st, a timer that starts again, the
-- players' first intro pose. The regular mode reads the game at this moment, so the frame is the same in both modes.
-- A frame the flow has left altogether (its timer started again, or the match ended) goes, as nobody ever saw it drawn.
local function read_again(gBattle, sRound, sGame)
    local old
    if fresh then old = table.remove(queue); fresh = false end
    local fight_st = sGame.fight_st
    if fight_st == 7 or fight_st == 0 then return end
    local rec = sample(gBattle, sRound, sGame, queue[#queue] or last_rec)
    if rec then queue[#queue + 1] = rec end
    if not old or not rec then return end
    local a, b = old.frame, rec.frame
    if a.fight_st ~= b.fight_st or a.stage_timer ~= b.stage_timer or a.round ~= b.round then cap.flow_changes = cap.flow_changes + 1 end
    if a.round == b.round and section(a) == section(b) and b.stage_timer < a.stage_timer then cap.timer_restarts = cap.timer_restarts + 1 end
    if a.round ~= b.round or a.stage_timer ~= b.stage_timer then cap.check.unmatched = cap.check.unmatched + 1; return end
    if mode.self_check == false then return end
    cap.check.frames = cap.check.frames + 1
    for _, side in ipairs({ "p1", "p2" }) do
        local seen = {}
        for _, t in ipairs({ a[side], b[side] }) do for k in pairs(t) do seen[k] = true end end
        for k in pairs(seen) do
            if a[side][k] ~= b[side][k] then cap.check.different[k] = (cap.check.different[k] or 0) + 1 end
        end
    end
end

-- between two battle frames of one drawn frame: the flow can have moved on there too when the game was behind
local function between_battle_frames()
    if source ~= "battle" or not fresh or not recording or #queue == 0 then return end
    local gBattle, sRound, sGame = open_battle()
    if not gBattle then return end
    local f = queue[#queue].frame
    if f.fight_st ~= sGame.fight_st or f.stage_timer ~= sGame.stage_timer or f.round ~= sRound.RoundNo then
        ff.go = false
        read_again(gBattle, sRound, sGame)
    end
end

-- the match is over and its capture saved: the rest up to the result menu may be fast. True while that is so.
local function after_match_frame()
    local _, _, sGame = open_battle()
    if not sGame or sGame.fight_st ~= 7 or after.left <= 0 or not mode.fast_forward or not mode.after_match then after = nil; return false end
    after.go = true
    return true
end

local function battle_frame_hook()
    in_draw = in_draw + 1
    if after then
        local ok, yes = pcall(after_match_frame)
        if ok and yes then return end
        after = nil
    end
    if not recording or mode.mode ~= "battle_frame" and source ~= "battle" then ff.go = false; return end
    local t0 = os.clock()
    local ok, err = pcall(read_battle_frame)
    if cap then cap.hook_seconds = cap.hook_seconds + (os.clock() - t0) end
    if not ok then
        last_error = tostring(err)
        if cap then cap.read_errors = cap.read_errors + 1; cap.first_error = cap.first_error or last_error end
        ff_stop("a read failed")
    end
end

-- the two hooks, installed the first time battle_frame mode is asked for. A missing method leaves the regular reader.
local function install_hooks()
    hooks = { frame = false, loop = false }
    local function method(type_name, name)
        local t = sdk.find_type_definition(type_name)
        return t and safe(function() return t:get_method(name) end)
    end
    local frame_end = method("app.BattleFlow", "UpdateFrameEnd()") or method("app.BattleFlow", "UpdateFrameEnd")
    if frame_end then
        hooks.frame = pcall(function()
            sdk.hook(frame_end,
                function(args) if mode.read_at == "before" then battle_frame_hook() end end,
                function(retval) if mode.read_at ~= "before" then battle_frame_hook() end; return retval end)
        end)
    end
    -- The battle's update loop asks this after each battle frame whether to run another one before drawing. Normally yes
    -- only when the game is behind. Saying yes adds a normal battle frame; it only follows a frame the game ran by itself,
    -- so a paused replay stays paused.
    local again = method("app.BattleRollback", "UpdateLoopCondition()") or method("app.BattleRollback", "UpdateLoopCondition")
    if again then
        hooks.loop = pcall(function()
            sdk.hook(again, function(args)
                local ok, err = pcall(between_battle_frames)
                if not ok then
                    last_error = tostring(err)
                    if cap then cap.read_errors = cap.read_errors + 1; cap.first_error = cap.first_error or last_error end
                    ff_stop("a read failed")
                end
            end, function(retval)
                if after and after.go and in_draw >= 1 and in_draw < mode.max_per_draw and (sdk.to_int64(retval) & 0xFF) == 0 then
                    after.go, after.left, after_frames = false, after.left - 1, after_frames + 1
                    return sdk.to_ptr(1)
                end
                if ff.go and in_draw >= 1 and in_draw < mode.max_per_draw and source == "battle" and (sdk.to_int64(retval) & 0xFF) == 0 then
                    ff.go = false      -- one yes per battle frame read: if the reader stops, so does this
                    if ff.waiting then ff.credit = ff.credit - 1 end
                    cap.added_frames = cap.added_frames + 1
                    return sdk.to_ptr(1)
                end
                return retval
            end)
        end)
    end
    if not hooks.frame then last_error = "battle-frame mode: app.BattleFlow.UpdateFrameEnd not found, reading per drawn frame" end
end

local function flush(keep)
    local n = #queue - keep
    if n <= 0 then return end
    for i = 1, n do commit(queue[i]) end
    local rest = {}
    for i = n + 1, #queue do rest[#rest + 1] = queue[i] end
    queue = rest
end

local function measure_rate()
    local t = os.clock()
    if not rate.t then rate.t, rate.n = t, 0; return end
    rate.n = rate.n + 1
    if t - rate.t >= 0.25 then rate.now = rate.n / (t - rate.t); rate.t, rate.n = t, 0 end
end

-- battle-frame mode, once per drawn frame: write the queued frames, read what doesn't need every battle frame, save
local function drawn_frame_of_battle_mode()
    local gBattle, sRound, sGame = open_battle()
    local fight_st = gBattle and sGame.fight_st or 0
    if gBattle then read_again(gBattle, sRound, sGame) end
    if over or fight_st == 7 then
        flush(0)
        over = false
        local fast = ff.on and mode.fast_forward and mode.after_match
        after_frames = 0
        if match_over() and fast then after = { left = AFTER_MATCH, go = false } end      -- only once the file is written
        return
    end
    if fight_st == 0 then
        flush(0); no_fight()
        if frames_captured == 0 then source, cap = nil, nil end
        return
    end
    idle_frames = 0
    cap.drawn_frames = cap.drawn_frames + 1
    ff.since = ff.since or os.clock()
    if os.clock() > ff.since then cap.draw_rate = math.floor(10 * (cap.drawn_frames - 1) / (os.clock() - ff.since) + 0.5) / 10 end
    if cap.battle_frames == 0 and cap.drawn_frames > 120 then
        clear(); source = "drawn"; last_error = "battle-frame mode: the hook never ran, reading per drawn frame"
        return
    end
    ff.fight_draws = fight_st == 4 and ff.fight_draws + 1 or 0
    -- the wait after a round: this drawn frame's share of extra battle frames (2.5 = 1 and 2 in turn). Never more than one drawn
    -- frame's worth is kept, so a stutter isn't made up for later. Above 60 drawn frames a second the share shrinks with the rate (v4.4).
    local share = mode.wait_pace
    if (rate.now or 0) > MORE_THAN_USUAL then share = share * USUAL_RATE / rate.now end
    ff.credit = fight_st == 6 and math.max(0, math.min(ff.credit % 1 + share - 1, 14)) or 0
    if ff.on and not ff.plan then
        ff.tries = ff.tries + 1
        local ok, plan, why = pcall(read_plan)
        if ok and plan then ff.plan = plan; cap.round_lengths = plan.lengths
        elseif ff.tries >= 60 then ff_stop("round lengths: " .. tostring(ok and why or plan)) end
    end
    read_live_info(gBattle)
    read_match_ends()
    flush(KEEP)
end

-- what batch_record.py watches: how far the reading is. Never results.
local function write_status()
    local f = (queue[#queue] or last_rec or {}).frame or {}
    json.dump_file(STATUS_FILE, { version = VERSION, time = os.time(), mode = mode.mode, fast_forward = mode.fast_forward, token = mode.token,
        saved = saved and saved.id, saved_at = saved and saved.at, after_frames = after_frames,
        hooks = hooks or { frame = false, loop = false }, source = source, frames = frames_captured + #queue, round = f.round, stage_timer = f.stage_timer,
        fast_stopped = cap and cap.fast_stopped, read_errors = cap and cap.read_errors, last_error = last_error })
end

local function check_mode()
    local now = os.time()
    if now >= mode_time + 2 then
        mode_time = now
        local before, token = mode.mode, mode.token
        load_mode()
        if mode.mode == "battle_frame" and not hooks then install_hooks() end
        if mode.mode ~= before or mode.token ~= token then status_time = 0 end
    end
    if (mode.mode == "battle_frame" and now ~= status_time) or status_time == 0 then status_time = now; write_status() end
end

local function mode_ui()
    imgui.text("Reading: " .. (mode.mode == "battle_frame" and ("every battle frame" .. (mode.fast_forward and ", fast-forward" or "")) or "regular (every drawn frame)")
        .. (source and ("   this match: " .. (source == "battle" and "battle frames" or "drawn frames")) or ""))
    if cap and cap.fast_stopped then imgui.text("Fast-forward stopped: " .. cap.fast_stopped) end
    if mode.mode == "battle_frame" and imgui.button("Back to regular") then
        refused = mode.token
        json.dump_file(MODE_FILE, { mode = "regular" })
        load_mode(); ff_stop("switched off in the menu")
    end
end

re.on_frame(function()
    local ok_m, err_m = pcall(check_mode)
    if not ok_m then last_error = tostring(err_m) end
    measure_rate()
    if recording then
        local ok, err = pcall(source == "battle" and drawn_frame_of_battle_mode or read_frame)
        if not ok then
            last_error = tostring(err)
            if source == "battle" and cap then cap.read_errors = cap.read_errors + 1; cap.first_error = cap.first_error or last_error end
        end
    end
    if saved and saved.new then saved.new = nil; pcall(write_status) end      -- whoever waits for the file needn't open it
    in_draw = 0
end)


-- UI lives under "Script Generated UI" in the REFramework menu (Insert), like Batch replays.
-- Recording runs in on_frame above whether or not the menu is open.
re.on_draw_ui(function()
    if not imgui.tree_node("Replay Capture v" .. VERSION) then return end
    local changed
    changed, autosave = imgui.checkbox("Auto-save <replayid>.json at match end", autosave)
    changed, capture_projectiles = imgui.checkbox("Record projectiles (untick if the replay stutters)", capture_projectiles)
    if imgui.button(recording and "Pause recording" or "Resume recording") then recording = not recording end
    imgui.same_line()
    if imgui.button("Clear Buffer") then clear() end
    imgui.text("Frames: " .. frames_captured .. "   Hits: " .. hits_captured .. "   Stat changes: " .. #replay.stats)
    if char_names_count == 0 then imgui.text("No character names: copy data/sf6_moves/char_names.json into reframework/data/sf6_moves/") end
    mode_ui()
    if last_saved then imgui.text("Last saved: " .. last_saved) end
    if last_error then imgui.text("Last error: " .. last_error) end
    if imgui.tree_node("Manual save") then
        filename_changed, manual_filename = imgui.input_text("Filename", manual_filename)
        if imgui.button("Save now") then
            flush(0)
            read_replay_info()
            save(manual_filename)
        end
        imgui.tree_pop()
    end
    imgui.tree_pop()
end)
