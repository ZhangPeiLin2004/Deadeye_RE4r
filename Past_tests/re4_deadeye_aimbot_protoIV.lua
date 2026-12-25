-- Dead Eye - Violent Headshot Aimbot + One-Shot Kill
-- RE4 Remake / REFramework
--
-- State Flow:
--   1. Hold RMB                  : Vanilla aiming (Dead Eye inactive, normal damage)
--   2. Hold RMB + Caps Lock ON   : Enter Dead Eye (50% slow-mo + head snap + one-shot damage)
--   3. LMB                       : Fire normally (one-shot damage while Dead Eye is active)
--   4. Release RMB / Caps OFF    : Exit Dead Eye, restore normal speed & normal damage

local CAPS_LOCK_VK = 0x14
local RMB_VK = 0x02
local DEAD_EYE_TIME_SCALE = 0.50
local DEADEYE_ONE_SHOT_MULT = 300.0

local INSTANT_SNAP = false
local AIM_PULL_SPEED = 35.0
local FRONT_HEMISPHERE_DOT_MIN = 0.0

-- ------------------------------------------------------------
-- Caps Lock Toggle State Helper
-- ------------------------------------------------------------
local has_ffi, ffi = pcall(require, "ffi")
local user32 = nil

if has_ffi and ffi then
    pcall(function()
        ffi.cdef[[
            short GetKeyState(int nVirtKey);
        ]]
        user32 = ffi.load("user32")
    end)
end

local fallback_caps_on = false
local last_caps_down = false

local function is_caps_lock_on()
    if user32 then
        local ok, state_val = pcall(function()
            return user32.GetKeyState(CAPS_LOCK_VK)
        end)
        if ok and type(state_val) == "number" then
            return (state_val % 2) ~= 0
        end
    end

    local down = reframework:is_key_down(CAPS_LOCK_VK)
    if down and not last_caps_down then
        fallback_caps_on = not fallback_caps_on
    end
    last_caps_down = down
    return fallback_caps_on
end

-- ------------------------------------------------------------
-- State & Fast Method Cache
-- ------------------------------------------------------------
local state = {
    rmb_held = false,
    caps_on = false,
    deadeye_active = false,
    aiming = false,
    locked_entity = nil,
    candidate = nil,
    status = "Hold RMB to aim",
    camera_error = nil,
    enemy_count = 0,
    candidate_count = 0,
    slowmo_error = nil,
    snap_count = 0,
    last_snap_target = "None",
    snap_error = nil,
    pull_time = nil,
    boosted_hits = 0,
    last_dmg_info = "None",
    dmg_hook_status = "Initializing..."
}

local method_cache = setmetatable({}, { __mode = "k" })
local function find_method(obj, name)
    local td = obj:get_type_definition()
    if not td then return nil end
    local per = method_cache[td]
    if not per then per = {}; method_cache[td] = per end
    local m = per[name]
    if m == nil then
        m = td:get_method(name) or false
        per[name] = m
    end
    return m or nil
end

local function try_call(obj, name, ...)
    if not obj then return nil end
    local ok, m = pcall(find_method, obj, name)
    if not ok or not m then return nil end
    local ok2, r = pcall(m.call, m, obj, ...)
    if ok2 then return r end
    return nil
end

local function safe_field(obj, field)
    if not obj then return nil end
    local ok, result = pcall(obj.get_field, obj, field)
    if ok then return result end
    return nil
end

local function finite(n)
    return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

local function vec(v)
    if not v then return nil end
    local x, y, z = v.x, v.y, v.z
    if finite(x) and finite(y) and finite(z) then
        return { x = x, y = y, z = z }
    end
    return nil
end

local function wrap(a)
    while a > math.pi do a = a - 2 * math.pi end
    while a < -math.pi do a = a + 2 * math.pi end
    return a
end

local function distance(a, b)
    local dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local function angles_to(from, to)
    local dx, dy, dz = to.x - from.x, to.y - from.y, to.z - from.z
    local h = math.sqrt(dx * dx + dz * dz)
    return math.atan(dx, dz), math.atan(dy, h), math.sqrt(h * h + dy * dy)
end

local function angle_between(yaw, pitch, ty, tp)
    local dy, dp = wrap(ty - yaw), tp - pitch
    return math.sqrt(dy * dy + dp * dp)
end

local function type_name(obj)
    if not obj then return "?" end
    local ok, name = pcall(function()
        return obj:get_type_definition():get_full_name()
    end)
    return ok and name or "?"
end

-- ------------------------------------------------------------
-- Slow Motion
-- ------------------------------------------------------------
local slowmo = {
    enabled = false,
    scene = nil,
    original = 1.0
}

local function current_scene()
    local ok, scene = pcall(function()
        local mgr = sdk.get_native_singleton("via.SceneManager")
        local td = sdk.find_type_definition("via.SceneManager")
        if not mgr or not td then return nil end
        return sdk.call_native_func(mgr, td, "get_CurrentScene")
    end)
    return ok and scene or nil
end

local function restore_slowmo()
    if slowmo.enabled and slowmo.scene then
        pcall(function()
            slowmo.scene:call("set_TimeScale", slowmo.original)
        end)
    end
    slowmo.enabled = false
    slowmo.scene = nil
end

local function enable_slowmo()
    local s = current_scene()
    if not s then
        state.slowmo_error = "Current scene unavailable"
        return false
    end

    if not slowmo.enabled or slowmo.scene ~= s then
        local ok, orig = pcall(function()
            return s:call("get_TimeScale")
        end)
        slowmo.original = (ok and type(orig) == "number" and orig > 0) and orig or 1.0
    end

    local applied, err = pcall(function()
        s:call("set_TimeScale", DEAD_EYE_TIME_SCALE)
    end)

    if not applied then
        state.slowmo_error = tostring(err)
        return false
    end

    slowmo.scene = s
    slowmo.enabled = true
    state.slowmo_error = nil
    return true
end

-- ------------------------------------------------------------
-- Dead Eye One-Shot Kill (Player-Only)
-- Adapted from modsgamer77 All In One Trainer v1.1:
-- chainsaw.HitController.callbackCalculateDamageByAttacker
-- DamageInfo is args[3]; original trainer multiplies Damage by 300.
-- Gated by Dead Eye and verified against Leon's context so enemy
-- attacks/grabs are not boosted.
-- ------------------------------------------------------------
local function get_player_address()
    local cm = sdk.get_managed_singleton("chainsaw.CharacterManager")
    if not cm then return nil end
    local ok, player_ctx = pcall(function()
        return cm:call("getPlayerContextRef")
    end)
    if ok and player_ctx then
        local ok_addr, addr = pcall(function()
            return player_ctx:get_address()
        end)
        if ok_addr then return addr end
    end
    return nil
end

local function extract_address(obj)
    if not obj then return nil end
    if type(obj) == "userdata" then
        local ok, addr = pcall(function()
            return obj:get_address()
        end)
        if ok and addr then return addr end
    end
    return nil
end

local function is_player_damage_event(hit_ctrl, damage_info)
    local player_addr = get_player_address()
    if not player_addr then
        return false
    end

    local candidates = { damage_info, hit_ctrl }
    local prop_names = {
        "Attacker",
        "AttackOwner",
        "Owner",
        "UserData",
        "Context",
        "CharaContext",
        "CharacterContext",
        "ActionInfo",
    }
    local method_names = {
        "get_Attacker",
        "get_AttackOwner",
        "get_Owner",
        "get_Context",
        "get_CharaContext",
        "get_CharacterContext",
    }

    for _, obj in ipairs(candidates) do
        if obj then
            local direct_addr = extract_address(obj)
            if direct_addr == player_addr then
                return true
            end

            for _, field_name in ipairs(prop_names) do
                local val = safe_field(obj, field_name)
                if val then
                    if extract_address(val) == player_addr then
                        return true
                    end
                    local nested_ctx = try_call(val, "get_Context")
                        or safe_field(val, "Context")
                        or safe_field(val, "CharaContext")
                    if extract_address(nested_ctx) == player_addr then
                        return true
                    end
                end
            end

            for _, method_name in ipairs(method_names) do
                local val = try_call(obj, method_name)
                if val then
                    if extract_address(val) == player_addr then
                        return true
                    end
                    local nested_ctx = try_call(val, "get_Context")
                        or safe_field(val, "Context")
                        or safe_field(val, "CharaContext")
                    if extract_address(nested_ctx) == player_addr then
                        return true
                    end
                end
            end
        end
    end

    return false
end

local hit_ctrl_t = sdk.find_type_definition("chainsaw.HitController")
local calculate_by_attacker_m = hit_ctrl_t
    and hit_ctrl_t:get_method("callbackCalculateDamageByAttacker")

if calculate_by_attacker_m then
    sdk.hook(calculate_by_attacker_m, function(args)
        if not (state.deadeye_active and state.rmb_held) then
            return
        end

        local hit_ctrl = sdk.to_managed_object(args[2])
        local damage = sdk.to_managed_object(args[3])
        if not damage then return end

        if not is_player_damage_event(hit_ctrl, damage) then
            return
        end

        pcall(function()
            local base_damage = damage:get_field("<Damage>k__BackingField")
            if type(base_damage) == "number" and base_damage > 0 then
                local one_shot_damage = base_damage * DEADEYE_ONE_SHOT_MULT
                damage:set_field("<Damage>k__BackingField", one_shot_damage)

                state.boosted_hits = state.boosted_hits + 1
                state.last_dmg_info = string.format(
                    "%.2f -> %.2f (%.0fx)",
                    base_damage,
                    one_shot_damage,
                    DEADEYE_ONE_SHOT_MULT
                )
            end
        end)
    end, nil)

    state.dmg_hook_status = "Active (Player-Only callbackCalculateDamageByAttacker)"
else
    state.dmg_hook_status = "HitController.callbackCalculateDamageByAttacker not found"
end

-- ------------------------------------------------------------
-- Enemy & Head Detection
-- ------------------------------------------------------------
local cam_t = sdk.find_type_definition("chainsaw.PlayerCameraController")
local root_t = sdk.find_type_definition("chainsaw.TwirlerCameraControllerRoot")
local npc_t = sdk.find_type_definition("chainsaw.NoticePointController")
local notice_type_t = sdk.find_type_definition("chainsaw.NoticeDefine.Type")
local selector_t = sdk.find_type_definition("chainsaw.PlayerAimAssistTargetSelector")

local on_camera_update = cam_t and cam_t:get_method("onCameraUpdate")
local set_yaw_pitch = root_t and root_t:get_method("setYawPitch(System.Single, System.Single)")
local apply_yaw_pitch = root_t and root_t:get_method("applyYawPitch")
local get_points = npc_t and npc_t:get_method("getEnableNoticePointList(chainsaw.NoticeDefine.Type)")
local aim_point_type = notice_type_t and notice_type_t:get_field("Aim"):get_data(nil)
local npc_typeof = npc_t and sdk.typeof("chainsaw.NoticePointController")

local selector_info = {}
local controller_cache = {}
local HEAD_JOINTS = { "Head", "head", "Head_00", "C_Head", "Neck_1", "Neck" }

if selector_t then
    local collect = selector_t:get_method("collectTarget")
    if collect then
        sdk.hook(collect, function(args)
            thread.get_hook_storage().deadeye_selector = sdk.to_managed_object(args[2])
        end, function(retval)
            local selector = thread.get_hook_storage().deadeye_selector
            if not selector then return retval end
            pcall(function()
                local list = selector:call("get_InViewTargetListArray")
                local n = list and list:call("get_Count") or 0
                local now = os.clock()
                for i = 0, n - 1 do
                    local info = list:call("get_Item", i)
                    local ctx = info and info:get_field("EnemyContext")
                    if ctx then
                        selector_info[ctx:get_address()] = {
                            controller = info:get_field("NoticePointController"),
                            time = now,
                        }
                    end
                end
            end)
            return retval
        end)
    end
end

local function body_address(ctx)
    local go = try_call(ctx, "get_BodyGameObject") or try_call(ctx, "get_GameObject")
    return go and go:get_address() or 0
end

local function notice_controller(ctx)
    local key = ctx:get_address()
    local body = body_address(ctx)
    local cached = controller_cache[key]
    if cached and cached.body ~= body then
        controller_cache[key], cached = nil, nil
    end
    if cached then
        cached.seen = os.clock()
        return cached.obj
    end

    local found = try_call(ctx, "get_NoticePointController")
    if not found and npc_typeof then
        for _, getter in ipairs({ "get_BodyGameObject", "get_GameObject", "get_OwnerGameObject", "get_HeadGameObject" }) do
            local go = try_call(ctx, getter)
            if go then
                local ok, comp = pcall(go.call, go, "getComponent(System.Type)", npc_typeof)
                if ok and comp then found = comp; break end
            end
        end
    end
    if not found then
        local info = selector_info[key]
        if info and info.controller and os.clock() - info.time < 0.5 then
            found = info.controller
        end
    end
    if found then
        controller_cache[key] = { obj = found, seen = os.clock(), body = body }
    end
    return found
end

local function is_head_name(name)
    for part in tostring(name):lower():gmatch("[a-z]+") do
        if part == "head" then return true end
    end
    return false
end

local function head_joint_position(ctx)
    for _, getter in ipairs({ "get_BodyGameObject", "get_HeadGameObject", "get_GameObject" }) do
        local go = try_call(ctx, getter)
        local tr = go and try_call(go, "get_Transform")
        if tr then
            for _, name in ipairs(HEAD_JOINTS) do
                local ok, j = pcall(tr.call, tr, "getJointByName", name)
                if ok and j then
                    local p = vec(j:call("get_Position"))
                    if p then return p, name end
                end
            end
        end
    end
    return nil, nil
end

local function enemy_head_point(ctx)
    local controller = notice_controller(ctx)
    if controller and get_points and aim_point_type then
        local ok, list = pcall(get_points.call, get_points, controller, aim_point_type)
        local n = ok and list and list:call("get_Count") or 0
        for i = 0, n - 1 do
            local p = list:call("get_Item", i)
            if p and p:get_field("_IsEnable") then
                local pos = vec(p:call("getPosition"))
                if pos then
                    local jname = "?"
                    pcall(function()
                        local j = p:get_field("_Joint")
                        if j then jname = j:call("get_Name") or "?" end
                    end)
                    if is_head_name(jname) then
                        return pos, jname
                    end
                end
            end
        end
    end

    return head_joint_position(ctx)
end

local function enemy_alive(ctx)
    local hp = try_call(ctx, "get_HitPoint")
    local cur = hp and try_call(hp, "get_CurrentHitPoint")
    if type(cur) == "number" then return cur > 0 end
    return try_call(ctx, "get_IsLively") ~= false
end

local function enemy_active(ctx)
    if try_call(ctx, "get_Valid") == false or try_call(ctx, "get_Setupped") == false then return false end
    if try_call(ctx, "get_IsEliminated") == true or try_call(ctx, "get_IsRegisteredDeadBody") == true then return false end
    local go = try_call(ctx, "get_BodyGameObject") or try_call(ctx, "get_GameObject")
    if go and (try_call(go, "get_DrawSelf") == false or try_call(go, "get_UpdateSelf") == false) then return false end
    return true
end

local function enemy_root_position(ctx)
    local p = vec(try_call(ctx, "get_Position"))
    if p then return p end
    local go = try_call(ctx, "get_BodyGameObject") or try_call(ctx, "get_GameObject")
    local tr = go and try_call(go, "get_Transform")
    return tr and vec(try_call(tr, "get_Position"))
end

local function find_nearest_front_enemy(cam_pos, yaw, pitch)
    local cm = sdk.get_managed_singleton("chainsaw.CharacterManager")
    local list = cm and try_call(cm, "get_EnemyContextList")
    local n = list and try_call(list, "get_Count") or 0

    state.enemy_count = n
    state.candidate_count = 0

    local me = cm and try_call(cm, "getPlayerContextRef")
    local player_pos = (me and vec(try_call(me, "get_Position"))) or cam_pos

    local fx = math.sin(yaw)
    local fz = math.cos(yaw)

    local best = nil

    for i = 0, n - 1 do
        local ctx = list:call("get_Item", i)
        if ctx and not type_name(ctx):find("^chainsaw%.Ch8") and enemy_active(ctx) and enemy_alive(ctx) then
            local root = enemy_root_position(ctx)
            if root then
                local dx = root.x - player_pos.x
                local dz = root.z - player_pos.z
                local dy = root.y - player_pos.y
                local root_dist = math.sqrt(dx * dx + dy * dy + dz * dz)
                local horiz = math.sqrt(dx * dx + dz * dz)

                local front_dot = 0.0
                if horiz > 0.001 then
                    front_dot = (dx * fx + dz * fz) / horiz
                end

                if front_dot > FRONT_HEMISPHERE_DOT_MIN then
                    local head_pos, joint_name = enemy_head_point(ctx)
                    if head_pos and distance(head_pos, root) <= 3.5 then
                        local ty, tp, aim_dist = angles_to(cam_pos, head_pos)
                        if aim_dist > 0.3 then
                            state.candidate_count = state.candidate_count + 1
                            if not best or root_dist < best.root_distance then
                                best = {
                                    context = ctx,
                                    address = ctx:get_address(),
                                    pos = head_pos,
                                    joint = joint_name or "Head",
                                    angle = angle_between(yaw, pitch, ty, tp),
                                    distance = aim_dist,
                                    root_distance = root_dist,
                                    yaw = ty,
                                    pitch = tp,
                                    type = type_name(ctx)
                                }
                            end
                        end
                    end
                end
            end
        end
    end

    return best
end

-- ------------------------------------------------------------
-- Camera Hook
-- ------------------------------------------------------------
local function aim_held(context)
    if not context then return false end
    return try_call(context, "get_IsAiming") == true or try_call(context, "get_IsHoldIdle") == true
end

if on_camera_update and set_yaw_pitch and apply_yaw_pitch then
    sdk.hook(on_camera_update, function(args)
        thread.get_hook_storage().deadeye_cam = sdk.to_managed_object(args[2])
    end, function(retval)
        local camera = thread.get_hook_storage().deadeye_cam
        if not camera then return retval end

        local ok, err = pcall(function()
            local context = try_call(camera, "get_TargetContext")
            state.aiming = aim_held(context)

            if not (state.deadeye_active and state.rmb_held and state.aiming) then
                state.candidate = nil
                state.locked_entity = nil
                return
            end

            if try_call(camera, "get_IsControlEnable") == false then
                return
            end

            local cam_pos = vec(safe_field(camera, "_CameraPosition"))
            local yaw = safe_field(camera, "_Yaw")
            local pitch = safe_field(camera, "_Pitch")
            if not cam_pos or not finite(yaw) or not finite(pitch) then
                return
            end

            local t = nil
            if state.locked_entity then
                local cm = sdk.get_managed_singleton("chainsaw.CharacterManager")
                local list = cm and try_call(cm, "get_EnemyContextList")
                local n = list and try_call(list, "get_Count") or 0
                for i = 0, n - 1 do
                    local ctx = list:call("get_Item", i)
                    if ctx and ctx:get_address() == state.locked_entity then
                        if enemy_active(ctx) and enemy_alive(ctx) then
                            local head_pos, joint_name = enemy_head_point(ctx)
                            local root = enemy_root_position(ctx)
                            if head_pos then
                                local ty, tp, aim_dist = angles_to(cam_pos, head_pos)
                                t = {
                                    context = ctx,
                                    address = state.locked_entity,
                                    pos = head_pos,
                                    joint = joint_name or "Head",
                                    angle = angle_between(yaw, pitch, ty, tp),
                                    distance = aim_dist,
                                    root_distance = root and distance(cam_pos, root) or aim_dist,
                                    yaw = ty,
                                    pitch = tp,
                                    type = type_name(ctx)
                                }
                            end
                        end
                        break
                    end
                end
            end

            if not t then
                t = find_nearest_front_enemy(cam_pos, yaw, pitch)
                state.locked_entity = t and t.address or nil
            end

            state.candidate = t
            if not t then
                state.pull_time = os.clock()
                return
            end

            local ny, np = t.yaw, t.pitch
            if not INSTANT_SNAP then
                local now = os.clock()
                local dt = math.max(0.0, math.min(0.05, now - (state.pull_time or now)))
                state.pull_time = now
                local alpha = 1.0 - math.exp(-AIM_PULL_SPEED * dt)
                ny = wrap(yaw + wrap(t.yaw - yaw) * alpha)
                np = pitch + (t.pitch - pitch) * alpha
            end

            np = math.max(-math.pi * 0.495, math.min(math.pi * 0.495, np))

            set_yaw_pitch:call(camera, ny, np)
            apply_yaw_pitch:call(camera)

            state.snap_count = state.snap_count + 1
            state.last_snap_target = string.format("%s | %s", tostring(t.type), tostring(t.joint))
            state.snap_error = nil
        end)

        if not ok then
            state.snap_error = tostring(err)
        end
        return retval
    end)
else
    state.camera_error = "Camera methods not found (PlayerCameraController / TwirlerCameraControllerRoot)"
end

-- ------------------------------------------------------------
-- Session Transitions & Frame Loop
-- ------------------------------------------------------------
local function enter_deadeye()
    state.locked_entity = nil
    state.pull_time = os.clock()
    if enable_slowmo() then
        state.deadeye_active = true
        state.status = "Dead Eye ACTIVE | 300x Head-Pop Damage + Snap"
    else
        state.deadeye_active = false
        state.status = "Slow-motion error: " .. tostring(state.slowmo_error)
    end
end

local function exit_deadeye(reason)
    restore_slowmo()
    state.deadeye_active = false
    state.candidate = nil
    state.locked_entity = nil
    state.pull_time = nil
    state.last_snap_target = "None"
    state.status = reason
end

re.on_frame(function()
    local rmb_down = reframework:is_key_down(RMB_VK)
    local caps_on = is_caps_lock_on()

    state.rmb_held = rmb_down
    state.caps_on = caps_on

    if not rmb_down then
        if state.deadeye_active or slowmo.enabled then
            exit_deadeye("RMB released | Dead Eye exited")
        else
            state.status = "Hold RMB to aim"
        end
        return
    end

    if caps_on then
        if not state.deadeye_active then
            enter_deadeye()
        else
            local now = current_scene()
            if slowmo.scene and now ~= slowmo.scene then
                exit_deadeye("Scene changed | Dead Eye exited")
                return
            end
            enable_slowmo()
        end
    else
        if state.deadeye_active or slowmo.enabled then
            exit_deadeye("Caps Lock OFF | Dead Eye exited, vanilla aiming continues")
        else
            state.status = "Vanilla aiming | Turn Caps Lock ON for Dead Eye"
        end
    end
end)

if re.on_script_reset then
    re.on_script_reset(function()
        restore_slowmo()
        state.deadeye_active = false
        state.candidate = nil
        state.locked_entity = nil
    end)
end

-- ------------------------------------------------------------
-- Debug UI
-- ------------------------------------------------------------
re.on_draw_ui(function()
    if not imgui.tree_node("RE4 Dead Eye Aimbot & One-Shot Kill") then
        return
    end

    imgui.text("RMB Held: " .. (state.rmb_held and "YES" or "NO"))
    imgui.text("Caps Lock: " .. (state.caps_on and "ON" or "OFF"))
    imgui.text("Dead Eye: " .. (state.deadeye_active and "ACTIVE" or "INACTIVE"))
    imgui.text("Slow Motion: " .. (slowmo.enabled and "ENABLED (50%)" or "OFF"))
    imgui.text("Status: " .. tostring(state.status))

    imgui.separator()
    imgui.text("DEAD EYE ONE-SHOT KILL (300x Damage)")
    imgui.text("Damage Hook: " .. tostring(state.dmg_hook_status))
    imgui.text("Boosted Hits: " .. tostring(state.boosted_hits))
    imgui.text("Last Hit Damage: " .. tostring(state.last_dmg_info))

    imgui.separator()
    imgui.text("Snap applications: " .. tostring(state.snap_count))
    imgui.text("Last snap target: " .. tostring(state.last_snap_target))

    if state.camera_error then imgui.text("Camera error: " .. tostring(state.camera_error)) end
    if state.snap_error then imgui.text("Snap error: " .. tostring(state.snap_error)) end
    if state.slowmo_error then imgui.text("Slow-motion error: " .. tostring(state.slowmo_error)) end

    imgui.tree_pop()
end)