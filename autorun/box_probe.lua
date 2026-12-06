-- box_probe.lua v2 (SHOTOKAN, 2026-12-05; v2: the character is read every frame and is part of the key, so switching
-- characters without pressing Clear no longer files one character's moves under another or skips them)
-- Logs every collision box (hitbox, hurtbox, throw box, throw hurtbox, pushbox, clash / proximity) for both players, once
-- per (player, action ID, frame of the action), in Training Mode. The result is a per-character box library that the
-- analyzer joins to replay captures by action_id + action_frame (both already recorded by capture_replay.lua).
--
-- Field paths and box classification follow the community box viewer SheldonsBoxes.lua (SF6_Tools):
--   mcPlayer[i].mpActParam.Collision.Infos._items; rect.OffsetX/OffsetY/SizeX/SizeY (.v / 6553600, the posX scale);
--   HitPos field -> attack-side rect (TypeFlag > 0 strike hitbox; TypeFlag 0 with PoseBit, or CondFlag 0x2C0, throw box;
--   GuardBit 0 clash; else proximity), Attr -> pushbox, HitNo -> hurtbox (TypeFlag > 0; Type 1/2 = invulnerable) or
--   throw hurtbox (TypeFlag 0). Raw Offset/Size values are stored unchanged: the box geometry convention (centre +
--   half-size, or the viewer's corner maths) is checked offline against the idle hurtbox before anything is derived.
--
-- Use (REFramework menu > Script Generated UI > "SHOTOKAN box probe v2"), Training Mode, your character on P1:
--   1. Dummy: Stand. Tick "Record". Do each move once from a neutral stand (list in the menu), with a short pause between.
--   2. Set the dummy to Crouch for a second, then Jump, so its hurtboxes are logged too.
--   3. Press "Save". The file goes to reframework\data\box_probe_<char id>_<time>.json. Tell Claude the file name.
-- New character: Clear is optional in v2 (frames carry their character), but it keeps files small.

local VERSION = "box_probe v2"
local FIX = 6553600.0

local function safe(fn, default)
    local ok, v = pcall(fn)
    if ok then return v end
    return default
end

local function read_sfix(o)
    if o == nil then return nil end
    return tonumber(o:call("ToString()"))
end

local function bitand(a, b)
    local r, bit = 0, 1
    while a > 0 and b > 0 do
        if a % 2 == 1 and b % 2 == 1 then r = r + bit end
        bit = bit * 2; a = math.floor(a / 2); b = math.floor(b / 2)
    end
    return r
end

local recording = false
local data = nil
local seen = {}
local n_keys, n_rects = 0, 0
local last_msg, last_error = "", ""
local last_action = { "-", "-" }

local function reset()
    data = { version = VERSION, made = os.date("%Y-%m-%d %H:%M:%S"), scale = "values are raw / 6553600 (posX scale)",
             note = "rect: k kind, ox oy offset, sx sy size (raw, convention unverified), flags; frames keyed side:char_id:action_id:action_frame",
             players = { {}, {} }, frames = {} }
    seen = {}; n_keys = 0; n_rects = 0
end
reset()

local function kind_of(r)
    if r:get_field("HitPos") ~= nil then
        local tf = r.TypeFlag or 0
        if tf > 0 then return "hit" end
        if (tf == 0 and (r.PoseBit or 0) > 0) or r.CondFlag == 0x2C0 then return "throw" end
        if r.GuardBit == 0 then return "clash" end
        return "proximity"
    elseif r:get_field("Attr") ~= nil then
        return "push"
    elseif r:get_field("HitNo") ~= nil then
        if (r.TypeFlag or 0) > 0 then
            if r.Type == 1 or r.Type == 2 then return "hurt_invuln" end
            return "hurt"
        end
        return "throw_hurt"
    end
    return "other"
end

local FLAG_FIELDS = { "TypeFlag", "CondFlag", "PoseBit", "GuardBit", "Type", "Immune", "HitNo", "Attr" }

local function read_rects(aP)
    local out = {}
    local col = aP and aP.Collision
    if col == nil then return out end
    local items = safe(function() return col.Infos._items end)
    if items == nil then return out end
    for _, r in pairs(items) do
        if r ~= nil and r.OffsetX and r.OffsetX.v and r.SizeX and r.SizeX.v and r.OffsetY and r.SizeY then
            local rec = { k = safe(function() return kind_of(r) end, "error"),
                          ox = r.OffsetX.v / FIX, oy = r.OffsetY.v / FIX, sx = r.SizeX.v / FIX, sy = r.SizeY.v / FIX }
            for _, f in ipairs(FLAG_FIELDS) do
                local v = safe(function() return r[f] end)
                if type(v) == "number" or type(v) == "boolean" then rec[f] = v end
            end
            out[#out + 1] = rec
        end
    end
    return out
end

local function read_frame()
    local gBattle = sdk.find_type_definition("gBattle")
    if not gBattle then return end
    local sPlayer = gBattle:get_field("Player"):get_data(nil)
    local cPlayer = sPlayer and sPlayer.mcPlayer
    if not cPlayer then return end
    local latest = gBattle:get_field("Rollback"):get_data():GetLatestEngine()
    local pos = {}
    for i = 0, 1 do pos[i] = safe(function() return cPlayer[i].pos.x.v / FIX end) end
    for i = 0, 1 do
        local pl = cPlayer[i]
        local engine = safe(function() return latest.ActEngines[i]._Parent._Engine end)
        local aid = engine and safe(function() return engine:get_ActionID() end)
        local af = engine and safe(function() return math.floor(read_sfix(engine:get_ActionFrame())) end)
        if pl and aid and af then
            last_action[i + 1] = tostring(aid) .. " f" .. tostring(af)
            local p = data.players[i + 1]
            local cid = safe(function() return sPlayer.mPlayerType[i].mValue end)
            p.char_id = cid
            p.chars = p.chars or {}
            if cid ~= nil then p.chars[tostring(cid)] = true end
            local key = tostring(i) .. ":" .. tostring(cid) .. ":" .. tostring(aid) .. ":" .. tostring(af)
            if not seen[key] then
                seen[key] = true
                local rects = read_rects(safe(function() return pl.mpActParam end))
                n_keys = n_keys + 1; n_rects = n_rects + #rects
                data.frames[key] = {
                    side = i, char_id = cid, action_id = aid, action_frame = af,
                    end_frame = safe(function() return math.floor(read_sfix(engine:get_ActionFrameNum())) end),
                    posX = pos[i], posY = safe(function() return pl.pos.y.v / FIX end), opp_posX = pos[1 - i],
                    dir = (bitand(pl.BitValue or 0, 128) == 128) and 1 or 0,
                    act_st = safe(function() return pl.act_st end), pose_st = safe(function() return pl.pose_st end),
                    rects = rects }
            end
        end
    end
end

re.on_frame(function()
    if recording then
        local ok, err = pcall(read_frame)
        if not ok then last_error = tostring(err) end
    end
end)

re.on_draw_ui(function()
    if imgui.tree_node("SHOTOKAN box probe v2") then
        local changed
        changed, recording = imgui.checkbox("Record", recording)
        imgui.text(string.format("Logged: %d action frames, %d boxes", n_keys, n_rects))
        imgui.text("P1 action: " .. last_action[1] .. "   P2 action: " .. last_action[2])
        if imgui.button("Save") then
            local cid = tostring(data.players[1].char_id or "x")
            local name = "box_probe_" .. cid .. "_" .. os.date("%Y%m%d_%H%M%S") .. ".json"
            if json.dump_file(name, data) then last_msg = "Saved reframework\\data\\" .. name else last_error = "Save failed: " .. name end
        end
        imgui.same_line()
        if imgui.button("Clear") then reset(); last_msg = "Cleared" end
        if last_msg ~= "" then imgui.text(last_msg) end
        if last_error ~= "" then imgui.text("Error: " .. last_error) end
        imgui.text("Do each once from neutral, short pause between:")
        imgui.text("  5LP 5MP 5HP 5LK 5MK 5HK   2LP 2MP 2HP 2LK 2MK 2HK")
        imgui.text("  forward jump: j.LP j.MP j.HP j.LK j.MK j.HK   neutral jump: j.HP")
        imgui.text("  command normals, target combos, throw, Drive Impact, Drive Rush > 5MP")
        imgui.text("  specials (L/M/H/OD), supers if you want them")
        imgui.text("Then dummy: Stand, Crouch, Jump for a second each. Save.")
        imgui.tree_pop()
    end
end)
