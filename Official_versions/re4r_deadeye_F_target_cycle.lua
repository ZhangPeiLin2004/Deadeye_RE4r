-- RE4R Dead Eye - Weak-Point Lock-On Aimbot + Slow Motion
-- RESIDENT EVIL 4 (2023) / REFramework autorun plugin
--
-- Controls:
--   Hold RMB                  : vanilla aiming (Dead Eye inactive)
--   Hold RMB + press Caps Lock: arm Dead Eye (slow motion + weak-point lock-on + bullet steering)
--   Caps Lock again           : exit Dead Eye (aiming continues)
--   X  (while locked)         : cycle to the next weak point on the locked enemy
--   F  (during Dead Eye)      : switch lock to the next eligible enemy
--   V                         : cycle shootout mode (Infinite / Burst 5 s / Burst 15 s)
--   LMB                       : fire normally through the game
--   Release RMB               : exit Dead Eye; it stays off until RMB is held and Caps Lock
--                               is pressed again
--   Burst modes end on their own; release RMB and re-arm. A pulsing on-screen hint
--   appears shortly before a burst runs out.
--
-- Weak-point targets:
--   Ganados / Zealots / Soldiers : head
--   Plaga mutations              : exposed plaga (head object), falls back to neck
--   Garrador                     : plaga on the spine (exposed from behind)
--   Regenerador / Iron Maiden    : internal plagas (several; cycle with X)
--   Saddler                      : eyes inside the tentacles (several; cycle with X)
--
-- While Dead Eye is active every gun shot is a guaranteed critical (3.5x) and
-- player-to-enemy damage is additionally multiplied by CFG.damage_mult (5.5x),
-- i.e. ~19.25x a normal non-crit hit.

-- ------------------------------------------------------------
-- Configuration
-- ------------------------------------------------------------
local CFG = {
    caps_lock_vk = 0x14,
    rmb_vk = 0x02,
    cycle_vk = 0x58, -- X: cycle weak points on the current enemy
    target_cycle_vk = 0x46, -- F: cycle to the next eligible enemy during Dead Eye
    mode_vk = 0x56,  -- V
    mode_index = 1,  -- index into MODES
    time_scale = 0.55,
    steer_bullets = true,    -- re-aim each spawned bullet shell at the locked weak point (removes reticle RNG)
    zero_spread = true,      -- WeaponCustomManager.getRandomRadius_* -> 0 during Dead Eye (no shot RNG)
    fire_rate_mult = 1.9,    -- rate-of-fire multiplier during Dead Eye
    fire_rate_is_interval = true, -- true: getter returns seconds between shots (value / mult); false: shots per second (value * mult)
    force_critical = true,
    critical_rate = 100.0,
    damage_mult = 5.5,       -- applied on top of the game's own crit multiplier
    enemy_victims_only = true,
    require_player_attacker = true,  -- HitController.AttackOwner must be Leon; enemy attacks (axes, grabs) are never boosted
    boost_unresolved = false,        -- never boost when the attacker cannot be resolved
    locked_target_is_victim = true,  -- treat the Dead Eye lock as the victim when the hook args don't expose one
    one_tap_regulars = true, -- Ganado/Plaga-profile enemies die to any Dead Eye hit
    one_tap_overkill = 2.0,  -- lethal floor = current HP x this (covers later part/difficulty scaling)
    pre_chip_hp = 1.0,       -- HP removed from a full-health enemy so the first-hit survival floor does not apply
    pre_chip_on_lock = false, -- chipping from the camera hook made enemies untargetable; off by default
    pre_chip_on_hit = false, -- chip inside the damage pre-hook (superseded by the finisher)
    finish_regulars = true,  -- if a Ganado/Plaga survives a Dead Eye hit, kill it a few frames later
    finish_check_frames = { 3, 6, 10, 16, 24, 32 },
    instant_snap = false,
    pull_speed = 35.0,
    front_dot_min = 0.0,     -- 0.0 = front hemisphere only
    max_lock_distance = 60.0,
    max_point_offset = 4.0,  -- weak point must lie within this radius of the enemy root
    skeleton_refresh = 2.0,  -- seconds between joint-list rescans per enemy
    forward_axis_sign = 1.0, -- flip to -1.0 if the "BEHIND" readout is inverted
    debug_ui = true,
}

-- Shootout modes. duration/warn are real seconds (unaffected by the time scale).
local MODES = {
    { name = "Infinite",   duration = 0,  warn = 0 },
    { name = "Burst 5 s",  duration = 5,  warn = 1.5 },
    { name = "Burst 15 s", duration = 15, warn = 3.0 },
}
local MODE_NAMES = {}
for i, m in ipairs(MODES) do MODE_NAMES[i] = m.name end

-- Joint-name keywords (lowercase substring match). Earlier entries win.
-- `fallback` is only used when no `keywords` entry matches.
-- `multi` = several equally-ranked points; nearest-to-crosshair is picked, X cycles.
local PROFILES = {
    ganado = {
        label = "Ganado (head)",
        keywords = { "head", "neck_1", "neck" },
        multi = false,
    },
    plaga = {
        label = "Plaga mutation",
        keywords = { "plaga", "parasite", "pla_", "tentacle", "weak" },
        fallback = { "neck_1", "neck", "head" },
        multi = true,
    },
    garrador = {
        label = "Garrador (spine plaga)",
        keywords = { "plaga", "parasite", "weak", "spine_2", "spine2", "spine_1", "spine1", "spine" },
        multi = false,
        rear_only = true,
    },
    regenerador = {
        label = "Regenerador (internal plagas)",
        keywords = { "plaga", "parasite", "weak" },
        fallback = { "spine_1", "spine", "hips" },
        multi = true,
    },
    saddler = {
        label = "Saddler (tentacle eyes)",
        keywords = { "eye", "weak" },
        fallback = { "head" },
        multi = true,
    },
}

-- Lua patterns matched against the context type name AND the CharacterKindID enum name.
-- Add entries using the "Type / Kind" readout from the debug panel, e.g.
--   { pattern = "ch1_f0", profile = "garrador" },
local TYPE_PATTERNS = {
    { pattern = "[Gg]arrador",   profile = "garrador" },
    { pattern = "[Rr]egenerad",  profile = "regenerador" },
    { pattern = "[Ii]ron[Mm]aiden", profile = "regenerador" },
    { pattern = "[Ss]addler",    profile = "saddler" },
    { pattern = "[Pp]laga",      profile = "plaga" },
}

-- ------------------------------------------------------------
-- State & helpers
-- ------------------------------------------------------------
local state = {
    rmb_held = false,
    caps_on = false,
    last_caps_down = false,
    deadeye_active = false,
    aiming = false,
    locked_entity = nil,
    point_name = nil,
    cycle_request = false,
    last_cycle_down = false,
    target_cycle_request = false,
    last_target_cycle_down = false,
    candidate = nil,
    points = {},
    status = "Hold RMB to aim",
    camera_error = nil,
    enemy_count = 0,
    candidate_count = 0,
    slowmo_error = nil,
    snap_count = 0,
    last_snap_target = "None",
    snap_error = nil,
    pull_time = nil,
    dump_request = false,
    critical_overrides = 0,
    critical_hook_status = "Initializing...",
    boosted_hits = 0,
    skipped_hits = 0,
    one_tap_hits = 0,
    last_dmg_info = "None",
    dmg_hook_status = "Initializing...",
    chip_count = 0,
    chip_status = "No full-HP enemy chipped yet",
    hp_dump_request = false,
    frame_error = nil,
    last_log = 0,
    dmg_calls = 0,
    dmg_attacker_miss = 0,
    dmg_victim_miss = 0,
    dmg_player_victim = 0,
    dmg_dumped = false,
    hp_dumped = false,
    pending_finish = {},
    finish_count = 0,
    finish_status = "none",
    last_diag = 0,
    diag = "none",
    enter_time = nil,
    remaining = nil,
    warning = false,
    rearm_needed = false,
    last_mode_down = false,
    toast = nil,
    toast_until = 0,
    steered_shells = 0,
    steer_status = "Initializing...",
    shell_dumped = false,
    last_attacker = "none",
    forced_crits = 0,
    check_crit_forced = 0,
    check_crit_status = "Initializing...",
    spread_overrides = 0,
    spread_status = "Initializing...",
    fire_rate_overrides = 0,
    fire_rate_status = "Initializing...",
    fire_rate_sample = "none",
}

-- Real-time clock: via.Application up-time (unscaled wall seconds), os.clock() as fallback.
local app_td = sdk.find_type_definition("via.Application")
local app_singleton = sdk.get_native_singleton("via.Application")
local has_uptime = app_td and app_td:get_method("get_UpTimeSecond") ~= nil

local function now_seconds()
    if has_uptime and app_singleton then
        local ok, v = pcall(sdk.call_native_func, app_singleton, app_td, "get_UpTimeSecond")
        if ok and type(v) == "number" and v == v then return v end
    end
    return os.clock()
end

local function current_mode()
    return MODES[CFG.mode_index] or MODES[1]
end

local function show_toast(text, seconds)
    state.toast = text
    state.toast_until = now_seconds() + (seconds or 1.5)
end

local function dlog(fmt, ...)
    local ok, msg = pcall(string.format, fmt, ...)
    log.info("[DeadEye] " .. (ok and msg or tostring(fmt)))
end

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

local function enum_name(td, value)
    if not td or value == nil then return nil end
    local ok, fields = pcall(td.get_fields, td)
    if not ok or not fields then return nil end
    for _, f in ipairs(fields) do
        local ok_s, is_static = pcall(f.is_static, f)
        if ok_s and is_static then
            local ok_v, v = pcall(f.get_data, f, nil)
            if ok_v and v == value then return f:get_name() end
        end
    end
    return nil
end

local kind_enum_t = sdk.find_type_definition("chainsaw.CharacterKindID")
local kind_name_cache = {}

local function kind_name(ctx)
    local v = try_call(ctx, "get_KindID")
    if v == nil then return nil end
    if type(v) ~= "number" then return tostring(v) end
    local n = kind_name_cache[v]
    if n == nil then
        n = enum_name(kind_enum_t, v) or ("Kind_" .. tostring(v))
        kind_name_cache[v] = n
    end
    return n
end

-- ------------------------------------------------------------
-- Slow motion (scene time scale)
-- ------------------------------------------------------------
local slowmo = { enabled = false, scene = nil, original = 1.0 }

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
        local ok, orig = pcall(function() return s:call("get_TimeScale") end)
        slowmo.original = (ok and type(orig) == "number" and orig > 0) and orig or 1.0
    end

    local applied, err = pcall(function() s:call("set_TimeScale", CFG.time_scale) end)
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
-- Game type lookups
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
local aim_point_type = nil
if notice_type_t then
    pcall(function() aim_point_type = notice_type_t:get_field("Aim"):get_data(nil) end)
end
local npc_typeof = npc_t and sdk.typeof("chainsaw.NoticePointController")

local selector_info = {}
local controller_cache = {}

-- Harvest NoticePointControllers from the game's own aim-assist selector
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

-- ------------------------------------------------------------
-- Gun critical rate override (Dead Eye only)
-- chainsaw.WeaponCustomManager:getCriticalRate_Normal / getCriticalRate_Fit
-- ------------------------------------------------------------
local function deadeye_shot_active()
    return state.deadeye_active and state.rmb_held
end

local weapon_custom_manager_t = sdk.find_type_definition("chainsaw.WeaponCustomManager")
local critical_rate_normal_m = weapon_custom_manager_t and weapon_custom_manager_t:get_method("getCriticalRate_Normal")
local critical_rate_fit_m = weapon_custom_manager_t and weapon_custom_manager_t:get_method("getCriticalRate_Fit")

local function critical_rate_post_hook(retval)
    if CFG.force_critical and deadeye_shot_active() then
        state.critical_overrides = state.critical_overrides + 1
        return sdk.float_to_ptr(CFG.critical_rate)
    end
    return retval
end

local critical_hooks_installed = 0
for _, entry in ipairs({ { "Normal", critical_rate_normal_m }, { "Fit", critical_rate_fit_m } }) do
    local label, m = entry[1], entry[2]
    if m then
        local ok, err = pcall(function() sdk.hook(m, nil, critical_rate_post_hook) end)
        if ok then
            critical_hooks_installed = critical_hooks_installed + 1
        else
            state.critical_hook_status = label .. " hook failed: " .. tostring(err)
        end
    end
end

if critical_hooks_installed == 2 then
    state.critical_hook_status = "Active (Normal + Fit; 100% during Dead Eye)"
elseif critical_hooks_installed == 1 then
    state.critical_hook_status = "Partial (only one critical-rate getter hooked)"
elseif not state.critical_hook_status:find("failed") then
    state.critical_hook_status = "WeaponCustomManager critical-rate methods not found"
end

-- Log reticle/accuracy-related WeaponCustomManager methods once so the reticle size can be bound later.
if weapon_custom_manager_t then
    pcall(function()
        local names = {}
        for _, m in ipairs(weapon_custom_manager_t:get_methods()) do
            local n = m:get_name()
            if n:find("[Rr]eticle") or n:find("[Ff]it") or n:find("[Bb]lur") or n:find("[Aa]ccur") or n:find("[Ss]pread") or n:find("[Ss]hake") or n:find("[Rr]andom") then
                names[#names + 1] = n
            end
        end
        dlog("WeaponCustomManager reticle-ish methods: %s", table.concat(names, ", "))
    end)
end

-- ------------------------------------------------------------
-- Zero shot spread (Dead Eye only)
-- WeaponCustomManager.getRandomRadius_* is the radius inside the reticle the game picks the
-- shot offset from. Returning 0 makes every Dead Eye shot land exactly on the aim ray.
-- ------------------------------------------------------------
local function spread_post_hook(retval)
    if CFG.zero_spread and deadeye_shot_active() then
        state.spread_overrides = state.spread_overrides + 1
        return sdk.float_to_ptr(0.0)
    end
    return retval
end

local spread_hooks = {}
if weapon_custom_manager_t then
    for _, m in ipairs(weapon_custom_manager_t:get_methods()) do
        local n = m:get_name()
        if n:find("^get.*RandomRadius") then
            local rt = m:get_return_type()
            if rt and rt:get_full_name() == "System.Single" then
                local ok = pcall(sdk.hook, m, nil, spread_post_hook)
                if ok then spread_hooks[#spread_hooks + 1] = n end
            end
        end
    end
end
state.spread_status = #spread_hooks > 0 and ("Active: " .. table.concat(spread_hooks, ", ")) or "no getRandomRadius_* methods found"

-- ------------------------------------------------------------
-- Rate of fire (Dead Eye only)
-- WeaponCustomManager "Rapid" getters hold the weapon's rate-of-fire stat. RE4R stores it as
-- the interval between shots, so the value is divided by CFG.fire_rate_mult; flip
-- CFG.fire_rate_is_interval if the sampled raw value turns out to be shots-per-second.
-- ------------------------------------------------------------
local function fire_rate_post_hook(retval)
    if CFG.fire_rate_mult > 0 and CFG.fire_rate_mult ~= 1.0 and deadeye_shot_active() then
        local raw = sdk.to_float(retval)
        if type(raw) == "number" and raw == raw and raw > 0 then
            local out = CFG.fire_rate_is_interval and (raw / CFG.fire_rate_mult) or (raw * CFG.fire_rate_mult)
            state.fire_rate_overrides = state.fire_rate_overrides + 1
            state.fire_rate_sample = string.format("%.3f -> %.3f", raw, out)
            return sdk.float_to_ptr(out)
        end
    end
    return retval
end

local fire_rate_hooks = {}
if weapon_custom_manager_t then
    local all = {}
    for _, m in ipairs(weapon_custom_manager_t:get_methods()) do
        local n = m:get_name()
        all[#all + 1] = n
        if (n:find("^get.*[Rr]apid") or n:find("^get.*[Ff]ire[Ii]nterval") or n:find("^get.*[Ss]hot[Ii]nterval") or n:find("^get.*[Ff]ire[Rr]ate"))
            and not n:find("[Ll]evel$") then
            local rt = m:get_return_type()
            if rt and rt:get_full_name() == "System.Single" then
                local ok = pcall(sdk.hook, m, nil, fire_rate_post_hook)
                if ok then fire_rate_hooks[#fire_rate_hooks + 1] = n end
            end
        end
    end
    dlog("WeaponCustomManager methods: %s", table.concat(all, ", "))
end
state.fire_rate_status = #fire_rate_hooks > 0 and ("Active: " .. table.concat(fire_rate_hooks, ", ")) or "no rapid/fire-interval getters found (see method list in log)"

-- ------------------------------------------------------------
-- Bullet steering (Dead Eye only)
-- Each spawned bullet shell is re-oriented at the locked weak point, so the reticle's
-- spread RNG no longer decides where the shot lands.
-- chainsaw.BulletShellGenerator.onSetupShellAdvance(via.GameObject, bool): args[3] = shell GO
-- chainsaw.BulletShell.setupParamOnActivate: args[2] = shell
-- ------------------------------------------------------------
local dump_object -- defined in the damage section below
local function norm3(x, y, z)
    local length = math.sqrt(x * x + y * y + z * z)
    if length < 1e-6 then return nil end
    return x / length, y / length, z / length
end

-- Rotates `rotation` so its forward (+Z) axis points along (bx, by, bz). Returns x, y, z, w.
local function aim_quaternion(rotation, bx, by, bz)
    local x, y, z, w = rotation.x, rotation.y, rotation.z, rotation.w
    local ax = 2 * (x * z + w * y)
    local ay = 2 * (y * z - w * x)
    local az = 1 - 2 * (x * x + y * y)
    local length = math.sqrt(ax * ax + ay * ay + az * az)
    if length < 1e-6 then return nil end
    ax, ay, az = ax / length, ay / length, az / length

    local cx = ay * bz - az * by
    local cy = az * bx - ax * bz
    local cz = ax * by - ay * bx
    local dot = ax * bx + ay * by + az * bz
    if dot < -0.999 then return nil end

    local dw = 1 + dot
    length = math.sqrt(cx * cx + cy * cy + cz * cz + dw * dw)
    if length < 1e-6 then return nil end
    cx, cy, cz, dw = cx / length, cy / length, cz / length, dw / length
    return
        dw * x + cx * w + cy * z - cz * y,
        dw * y - cx * z + cy * w + cz * x,
        dw * z + cx * y - cy * x + cz * w,
        dw * w - cx * x - cy * y - cz * z
end

local function steer_shell_transform(transform)
    local t = state.candidate
    if not t or not t.pos then return end
    local pos = vec(try_call(transform, "get_Position"))
    local rot = try_call(transform, "get_Rotation")
    if not pos or not rot then return end
    local bx, by, bz = norm3(t.pos.x - pos.x, t.pos.y - pos.y, t.pos.z - pos.z)
    if not bx then return end
    local nx, ny, nz, nw = aim_quaternion(rot, bx, by, bz)
    if not nx then return end
    local ok = pcall(function() transform:call("set_Rotation", Quaternion.new(nw, nx, ny, nz)) end)
    if ok then
        state.steered_shells = state.steered_shells + 1
        state.steer_status = string.format("last shell -> %s/%s (%.1f m)", tostring(t.type), tostring(t.joint),
            math.sqrt((t.pos.x - pos.x) ^ 2 + (t.pos.y - pos.y) ^ 2 + (t.pos.z - pos.z) ^ 2))
    end
    return bx, by, bz
end

-- Direction-like vec3 fields on the shell (velocity / dir / forward) are re-pointed too, keeping their magnitude.
local shell_dir_fields_cache = {}

local function shell_direction_fields(shell)
    local td = shell:get_type_definition()
    local key = td:get_full_name()
    local cached = shell_dir_fields_cache[key]
    if cached then return cached end
    local out = {}
    local t = td
    while t do
        local ok, fields = pcall(t.get_fields, t)
        if ok and fields then
            for _, f in ipairs(fields) do
                local ok_t, ft = pcall(f.get_type, f)
                local ftn = ok_t and ft and ft:get_full_name() or ""
                local n = f:get_name()
                if ftn == "via.vec3" and (n:find("[Dd]ir") or n:find("[Vv]eloc") or n:find("[Ff]orward") or n:find("[Vv]ector") or n:find("[Aa]im")) then
                    out[#out + 1] = n
                end
            end
        end
        t = t:get_parent_type()
        if t and t:get_full_name() == "System.Object" then t = nil end
    end
    shell_dir_fields_cache[key] = out
    return out
end

local function steer_shell_fields(shell, bx, by, bz)
    if not shell or not bx then return end
    for _, name in ipairs(shell_direction_fields(shell)) do
        local v = vec(safe_field(shell, name))
        if v then
            local mag = math.sqrt(v.x * v.x + v.y * v.y + v.z * v.z)
            if mag > 1e-4 then
                pcall(shell.set_field, shell, name, Vector3f.new(bx * mag, by * mag, bz * mag))
            end
        end
    end
end

local function steer_shell(shell, go)
    local tr = go and try_call(go, "get_Transform")
    if not tr then return end
    local bx, by, bz = steer_shell_transform(tr)
    if shell then
        if not state.shell_dumped then
            state.shell_dumped = true
            pcall(dump_object, "BulletShell", shell)
        end
        steer_shell_fields(shell, bx, by, bz)
    end
end

local function steering_active()
    return CFG.steer_bullets and deadeye_shot_active() and state.candidate ~= nil
end

local steer_hooks = 0
local shell_gen_t = sdk.find_type_definition("chainsaw.BulletShellGenerator")
local shell_gen_setup = shell_gen_t and shell_gen_t:get_method("onSetupShellAdvance(via.GameObject, System.Boolean)")
if shell_gen_setup then
    local ok = pcall(sdk.hook, shell_gen_setup, function(args)
        if not steering_active() then return end
        pcall(function()
            local go = sdk.to_managed_object(args[3])
            steer_shell(nil, go)
        end)
    end, nil)
    if ok then steer_hooks = steer_hooks + 1 end
end

local bullet_shell_t = sdk.find_type_definition("chainsaw.BulletShell")
local shell_activate = bullet_shell_t and bullet_shell_t:get_method("setupParamOnActivate")
if shell_activate then
    local ok = pcall(sdk.hook, shell_activate, function(args)
        if not steering_active() then return end
        pcall(function()
            local shell = sdk.to_managed_object(args[2])
            local go = shell and try_call(shell, "get_GameObject")
            steer_shell(shell, go)
        end)
    end, nil)
    if ok then steer_hooks = steer_hooks + 1 end
end
state.steer_status = steer_hooks > 0 and string.format("Active (%d shell hooks)", steer_hooks) or "BulletShellGenerator/BulletShell methods not found"

-- ------------------------------------------------------------
-- Player-to-enemy damage multiplier (Dead Eye only)
-- chainsaw.HitController.callbackCalculateDamageByAttacker; DamageInfo is args[3].
-- Damage *= CFG.damage_mult, stacking with the forced critical. Applied only when the
-- attacker resolves to Leon's context and the victim is an entry of
-- CharacterManager.EnemyContextList.
-- ------------------------------------------------------------
local function player_address()
    local cm = sdk.get_managed_singleton("chainsaw.CharacterManager")
    local ctx = cm and try_call(cm, "getPlayerContextRef")
    if not ctx then return nil end
    local ok, addr = pcall(ctx.get_address, ctx)
    return ok and addr or nil
end

local function address_of(obj)
    if type(obj) ~= "userdata" then return nil end
    local ok, addr = pcall(obj.get_address, obj)
    return ok and addr or nil
end

-- Addresses of the player's context plus its body/head game objects and transforms.
local function player_address_set()
    local set = {}
    local cm = sdk.get_managed_singleton("chainsaw.CharacterManager")
    local ctx = cm and try_call(cm, "getPlayerContextRef")
    local a = address_of(ctx)
    if not a then return set end
    set[a] = true
    for _, getter in ipairs({ "get_BodyGameObject", "get_HeadGameObject", "get_GameObject" }) do
        local go = try_call(ctx, getter)
        local ga = address_of(go)
        if ga then
            set[ga] = true
            local ta = address_of(try_call(go, "get_Transform"))
            if ta then set[ta] = true end
        end
    end
    return set
end

local function object_touches_set(obj, set)
    if not obj then return false end
    if set[address_of(obj)] then return true end
    if set[address_of(try_call(obj, "get_GameObject"))] then return true end
    if set[address_of(safe_field(obj, "_GameObject"))] then return true end
    local nested = try_call(obj, "get_Context") or safe_field(obj, "Context") or safe_field(obj, "CharaContext")
    return set[address_of(nested)] == true
end

local ATTACKER_FIELDS = { "Attacker", "AttackOwner", "Owner", "UserData", "Context", "CharaContext", "CharacterContext", "ActionInfo" }
local ATTACKER_METHODS = { "get_Attacker", "get_AttackOwner", "get_Owner", "get_Context", "get_CharaContext", "get_CharacterContext" }
local VICTIM_FIELDS = { "Context", "CharaContext", "CharacterContext", "Owner", "Target", "Damaged", "DamagedContext" }
local VICTIM_METHODS = { "get_Context", "get_CharaContext", "get_CharacterContext", "get_Owner", "get_GameObject", "get_Target" }

local function resolves_to(val, target_addr)
    if not val then return false end
    if address_of(val) == target_addr then return true end
    local nested = try_call(val, "get_Context") or safe_field(val, "Context") or safe_field(val, "CharaContext")
    return address_of(nested) == target_addr
end

local function is_player_attacker(hit_ctrl, damage_info)
    local target = player_address()
    if not target then return false end
    local pset = player_address_set()

    -- args[2] is the attacker-side HitController; AttackOwner is the attacker's GameObject.
    local owner = safe_field(hit_ctrl, "<AttackOwner>k__BackingField") or try_call(hit_ctrl, "get_AttackOwner")
    if owner then
        local oname = try_call(owner, "get_Name")
        local hit = object_touches_set(owner, pset)
        if not hit then
            local tr = try_call(owner, "get_Transform")
            local parent = tr and try_call(tr, "get_Parent")
            local pgo = parent and try_call(parent, "get_GameObject")
            hit = pgo ~= nil and object_touches_set(pgo, pset)
            if not hit and pgo then oname = tostring(oname) .. "<" .. tostring(try_call(pgo, "get_Name")) end
        end
        state.last_attacker = string.format("%s (%s)", tostring(oname), hit and "player" or "not player")
        return hit
    end

    for _, obj in ipairs({ damage_info, hit_ctrl }) do
        if obj then
            if object_touches_set(obj, pset) then return true end
            for _, f in ipairs(ATTACKER_FIELDS) do
                if resolves_to(safe_field(obj, f), target) then return true end
            end
            for _, m in ipairs(ATTACKER_METHODS) do
                if resolves_to(try_call(obj, m), target) then return true end
            end
        end
    end
    state.last_attacker = "unresolved"
    return false
end

-- True when the HitController belongs to the player (i.e. the player is the one being hit).
local function is_player_victim(hit_ctrl)
    if not hit_ctrl then return false end
    local pset = player_address_set()
    if next(pset) == nil then return false end
    if object_touches_set(hit_ctrl, pset) then return true end
    for _, f in ipairs(VICTIM_FIELDS) do
        if object_touches_set(safe_field(hit_ctrl, f), pset) then return true end
    end
    for _, m in ipairs(VICTIM_METHODS) do
        if object_touches_set(try_call(hit_ctrl, m), pset) then return true end
    end
    return false
end

function dump_object(label, obj)
    if not obj then dlog("%s = nil", label); return end
    local ok, td = pcall(obj.get_type_definition, obj)
    if not ok or not td then dlog("%s: no type", label); return end
    dlog("---- %s: %s ----", label, td:get_full_name())
    local t, depth = td, 0
    while t and depth < 4 do
        local ok_f, fields = pcall(t.get_fields, t)
        if ok_f and fields then
            for _, f in ipairs(fields) do
                local ok_v, v = pcall(f.get_data, f, obj)
                local vs = ok_v and tostring(v) or "?"
                if ok_v and type(v) == "userdata" then vs = type_name(v) .. "@" .. tostring(address_of(v)) end
                dlog("  field  %-44s = %s", f:get_name(), vs)
            end
        end
        local ok_m, methods = pcall(t.get_methods, t)
        if ok_m and methods then
            local names = {}
            for _, m in ipairs(methods) do names[#names + 1] = m:get_name() end
            dlog("  methods: %s", table.concat(names, ", "))
        end
        t = t:get_parent_type()
        if t and t:get_full_name() == "System.Object" then t = nil end
        depth = depth + 1
    end
    dlog("---- end %s ----", label)
end

-- map of address -> enemy context for every live enemy context and its body/head game objects/transforms
local function enemy_address_map()
    local map = {}
    local cm = sdk.get_managed_singleton("chainsaw.CharacterManager")
    local list = cm and try_call(cm, "get_EnemyContextList")
    local n = list and try_call(list, "get_Count") or 0
    for i = 0, n - 1 do
        local ctx = try_call(list, "get_Item", i)
        local a = address_of(ctx)
        if a then
            map[a] = ctx
            for _, getter in ipairs({ "get_BodyGameObject", "get_HeadGameObject", "get_GameObject" }) do
                local go = try_call(ctx, getter)
                local ga = address_of(go)
                if ga then
                    map[ga] = ctx
                    local tr = try_call(go, "get_Transform")
                    local ta = address_of(tr)
                    if ta then map[ta] = ctx end
                end
            end
        end
    end
    return map
end

-- Returns the victim EnemyContext, or nil when the victim is not a registered enemy.
local function enemy_victim(hit_ctrl, damage_info)
    local map = enemy_address_map()
    if next(map) == nil then return nil end

    local function hit(val)
        if not val then return nil end
        local c = map[address_of(val)]
        if c then return c end
        local nested = try_call(val, "get_Context") or safe_field(val, "Context") or safe_field(val, "CharaContext")
        c = map[address_of(nested)]
        if c then return c end
        local go = try_call(val, "get_GameObject")
        return map[address_of(go)]
    end

    for _, obj in ipairs({ hit_ctrl, damage_info }) do
        if obj then
            local c = hit(obj)
            if c then return c end
            for _, f in ipairs(VICTIM_FIELDS) do
                c = hit(safe_field(obj, f))
                if c then return c end
            end
            for _, m in ipairs(VICTIM_METHODS) do
                c = hit(try_call(obj, m))
                if c then return c end
            end
        end
    end
    return nil
end

local classify -- defined in the weak-point section below
local enemy_active, enemy_alive -- defined in the enemy accessors section below
local ONE_TAP_PROFILES = { ganado = true, plaga = true }

local function victim_current_hp(ctx)
    local hp = try_call(ctx, "get_HitPoint")
    local cur = hp and try_call(hp, "get_CurrentHitPoint")
    return type(cur) == "number" and cur or nil
end

-- ------------------------------------------------------------
-- Full-HP pre-chip
-- RE4R keeps a full-health Ganado alive through its first hit. Taking a sliver of HP
-- off beforehand means the shot lands on an already "touched" enemy and can kill.
-- ------------------------------------------------------------
local HP_MAX_GETTERS = { "get_DefaultHitPoint", "get_MaxHitPoint", "get_InitialHitPoint", "get_BaseHitPoint" }
local HP_SETTERS = { "set_CurrentHitPoint", "setCurrentHitPoint", "setHitPoint", "set_HitPoint" }
local HP_FIELDS = { "_CurrentHitPoint", "<CurrentHitPoint>k__BackingField", "CurrentHitPoint", "_HitPoint" }
local HP_REDUCERS = { "reduceHitPoint", "subtractHitPoint", "reduce", "damage", "addHitPoint" }

local function hp_max(hp)
    for _, g in ipairs(HP_MAX_GETTERS) do
        local v = try_call(hp, g)
        if type(v) == "number" and v > 0 then return v end
    end
    return nil
end

-- Returns true when HP was lowered. Only acts when the enemy is at (or above) full HP.
local function chip_enemy_hp(ctx, amount, reason)
    local hp = try_call(ctx, "get_HitPoint")
    local cur = hp and try_call(hp, "get_CurrentHitPoint")
    if type(cur) ~= "number" or cur <= amount then return false end
    local max = hp_max(hp)
    if max and cur < max then return false end

    local target = cur - amount
    local how = nil

    for _, s in ipairs(HP_SETTERS) do
        local m = find_method(hp, s)
        if m then
            local ok = pcall(m.call, m, hp, target)
            local now = ok and try_call(hp, "get_CurrentHitPoint")
            if type(now) == "number" and now < cur then how = s; break end
        end
    end

    if not how then
        for _, f in ipairs(HP_FIELDS) do
            local v = safe_field(hp, f)
            if type(v) == "number" then
                local ok = pcall(hp.set_field, hp, f, target)
                local now = ok and try_call(hp, "get_CurrentHitPoint")
                if type(now) == "number" and now < cur then how = "field " .. f; break end
            end
        end
    end

    if not how then
        for _, r in ipairs(HP_REDUCERS) do
            local m = find_method(hp, r)
            if m then
                local arg = (r == "addHitPoint") and -amount or amount
                local ok = pcall(m.call, m, hp, arg)
                local now = ok and try_call(hp, "get_CurrentHitPoint")
                if type(now) == "number" and now < cur then how = r; break end
            end
        end
    end

    if how then
        state.chip_count = state.chip_count + 1
        state.chip_status = string.format("%s via %s (%.0f -> %.0f, %s)", reason, how, cur, cur - amount, type_name(ctx))
        return true
    end
    state.chip_status = "FAILED: no working HitPoint setter (" .. type_name(hp) .. ") - use 'Dump HitPoint'"
    return false
end

local function dump_hitpoint(ctx)
    local hp = try_call(ctx, "get_HitPoint")
    if not hp then log.info("[DeadEye] no HitPoint on " .. type_name(ctx)); return end
    local td = hp:get_type_definition()
    log.info("[DeadEye] ---- HitPoint dump: " .. td:get_full_name() .. " on " .. type_name(ctx) .. " ----")
    local t = td
    while t do
        for _, f in ipairs(t:get_fields()) do
            local ok, v = pcall(f.get_data, f, hp)
            log.info(string.format("[DeadEye] field  %-40s = %s", f:get_name(), ok and tostring(v) or "?"))
        end
        for _, m in ipairs(t:get_methods()) do
            log.info("[DeadEye] method " .. m:get_name() .. " / " .. tostring(m:get_num_params()) .. " params")
        end
        t = t:get_parent_type()
        if t and t:get_full_name() == "System.Object" then t = nil end
    end
    log.info("[DeadEye] ---- end HitPoint dump ----")
end

local CRIT_FLAG_FIELDS = { "<IsCritical>k__BackingField", "IsCritical", "_IsCritical", "<Critical>k__BackingField", "Critical" }

-- ------------------------------------------------------------
-- Post-hit finisher
-- RE4R keeps a full-HP Ganado alive through its first hit regardless of damage. Instead of
-- fighting that inside the damage path, the hit is recorded and a few frames later, if the
-- enemy is still alive, it is killed through the context's own kill request (or HP := 0).
-- ------------------------------------------------------------
local KILL_METHODS = { "requestDead", "requestKill", "requestForceDead", "forceDead", "forceKill", "kill", "setDead", "dead", "requestDie", "die" }

local function finish_enemy(ctx)
    local hp_obj = try_call(ctx, "get_HitPoint")
    for _, name in ipairs(KILL_METHODS) do
        local m = find_method(ctx, name)
        if m then
            local ok_n, nparams = pcall(m.get_num_params, m)
            if ok_n and nparams == 0 then
                local ok = pcall(m.call, m, ctx)
                if ok then return "ctx." .. name end
            end
        end
    end
    if hp_obj then
        for _, name in ipairs(KILL_METHODS) do
            local m = find_method(hp_obj, name)
            if m then
                local ok_n, nparams = pcall(m.get_num_params, m)
                if ok_n and nparams == 0 and pcall(m.call, m, hp_obj) then return "hp." .. name end
            end
        end
        for _, s in ipairs({ "set_CurrentHitPoint", "setCurrentHitPoint" }) do
            local m = find_method(hp_obj, s)
            if m and pcall(m.call, m, hp_obj, 0.0) then
                local now = try_call(hp_obj, "get_CurrentHitPoint")
                if type(now) == "number" and now <= 0 then return "hp." .. s .. "(0)" end
            end
        end
    end
    return nil
end

local function schedule_finish(ctx, hp_before)
    local addr = address_of(ctx)
    if not addr then return end
    for _, p in ipairs(state.pending_finish) do
        if p.addr == addr then p.frame, p.step, p.hp_before = 0, 1, hp_before; return end
    end
    state.pending_finish[#state.pending_finish + 1] = { ctx = ctx, addr = addr, frame = 0, step = 1, hp_before = hp_before }
end

local function process_pending_finish()
    if #state.pending_finish == 0 then return end
    local keep = {}
    local checks = CFG.finish_check_frames
    for _, p in ipairs(state.pending_finish) do
        p.frame = p.frame + 1
        local done = false
        if p.step <= #checks and p.frame >= checks[p.step] then
            p.step = p.step + 1
            local alive = enemy_active(p.ctx) and enemy_alive(p.ctx)
            if not alive then
                done = true
            else
                local hp = victim_current_hp(p.ctx)
                local damaged = (hp == nil) or (p.hp_before == nil) or (hp < p.hp_before)
                if damaged then
                    local how = finish_enemy(p.ctx)
                    state.finish_count = state.finish_count + 1
                    state.finish_status = string.format("%s hp=%s via %s (frame %d)", type_name(p.ctx), tostring(hp), tostring(how or "FAILED"), p.frame)
                    dlog("finisher: %s", state.finish_status)
                    done = how ~= nil or p.step > #checks
                end
            end
        end
        if p.step > #checks then done = true end
        if not done then keep[#keep + 1] = p end
    end
    state.pending_finish = keep
end

-- Returns true/false when the DamageInfo exposes a crit flag; nil when unknown.
local function damage_is_critical(damage_info)
    for _, f in ipairs(CRIT_FLAG_FIELDS) do
        local v = safe_field(damage_info, f)
        if type(v) == "boolean" then return v end
    end
    return nil
end

local function effective_damage_mult(damage_info)
    local crit = damage_is_critical(damage_info)
    if crit == nil then crit = CFG.force_critical end
    return CFG.damage_mult, crit
end

local hit_ctrl_t = sdk.find_type_definition("chainsaw.HitController")
local calculate_by_attacker_m = hit_ctrl_t and hit_ctrl_t:get_method("callbackCalculateDamageByAttacker")
local calculate_num_params = 0

if calculate_by_attacker_m then
    pcall(function()
        calculate_num_params = calculate_by_attacker_m:get_num_params() or 0
        local names = {}
        for _, pt in ipairs(calculate_by_attacker_m:get_param_types() or {}) do names[#names + 1] = pt:get_full_name() end
        dlog("callbackCalculateDamageByAttacker(%s) -> %s", table.concat(names, ", "),
            tostring(calculate_by_attacker_m:get_return_type() and calculate_by_attacker_m:get_return_type():get_full_name()))
    end)
end

if calculate_by_attacker_m then
    local ok, err = pcall(function()
        sdk.hook(calculate_by_attacker_m, function(args)
            if not deadeye_shot_active() then return end
            state.dmg_calls = state.dmg_calls + 1

            local hit_ctrl = sdk.to_managed_object(args[2])
            local damage = sdk.to_managed_object(args[3])
            local info = calculate_num_params >= 2 and sdk.to_managed_object(args[4]) or nil
            if not damage then return end

            if not state.dmg_dumped then
                state.dmg_dumped = true
                pcall(dump_object, "HitController (args[2])", hit_ctrl)
                pcall(dump_object, "DamageInfo (args[3])", damage)
                if info then pcall(dump_object, "CalculateInfo (args[4])", info) end
            end

            local pset = player_address_set()

            -- Attacker: CalculateInfo.AttackOwnerGameObject, else HitController.AttackOwner.
            local attacker_go = info and (try_call(info, "get_AttackOwnerGameObject") or try_call(info, "get_AttackGameObject"))
            local player_hit
            if attacker_go then
                player_hit = object_touches_set(attacker_go, pset)
                state.last_attacker = string.format("%s (%s)", tostring(try_call(attacker_go, "get_Name")), player_hit and "player" or "not player")
            else
                player_hit = is_player_attacker(hit_ctrl, damage)
            end
            if not player_hit then state.dmg_attacker_miss = state.dmg_attacker_miss + 1 end
            if CFG.require_player_attacker and not player_hit then return end

            -- Victim: CalculateInfo.DamageGameObject mapped to an EnemyContext.
            local victim, victim_source = nil, "none"
            local victim_go = info and try_call(info, "get_DamageGameObject")
            if victim_go then
                if object_touches_set(victim_go, pset) then
                    state.dmg_player_victim = state.dmg_player_victim + 1
                    return
                end
                local map = enemy_address_map()
                local go, depth = victim_go, 0
                while go and depth < 4 and not victim do
                    victim = map[address_of(go)] or map[address_of(try_call(go, "get_Transform"))]
                    if not victim then
                        local parent = try_call(try_call(go, "get_Transform"), "get_Parent")
                        go = parent and try_call(parent, "get_GameObject") or nil
                        depth = depth + 1
                    end
                end
                if victim then victim_source = "info" end
            elseif is_player_victim(hit_ctrl) then
                state.dmg_player_victim = state.dmg_player_victim + 1
                return
            end
            if not victim then
                victim = enemy_victim(hit_ctrl, damage)
                if victim then victim_source = "args" end
            end
            if not victim then
                state.dmg_victim_miss = state.dmg_victim_miss + 1
                local locked = state.candidate and state.candidate.context
                if CFG.locked_target_is_victim and not victim_go and locked and enemy_active(locked) and enemy_alive(locked) then
                    victim, victim_source = locked, "lock"
                end
            end
            if CFG.enemy_victims_only and not victim and not CFG.boost_unresolved then
                state.skipped_hits = state.skipped_hits + 1
                return
            end

            -- Force the critical flag the game itself consults for head-pop / crit damage.
            local forced_crit = false
            if info and CFG.force_critical then
                local was = try_call(info, "get_IsCritical")
                local okc = pcall(function() info:call("set_IsCritical", true) end)
                forced_crit = okc and try_call(info, "get_IsCritical") == true
                if forced_crit and was ~= true then state.forced_crits = state.forced_crits + 1 end
            end

            if victim and CFG.pre_chip_on_hit and CFG.pre_chip_hp > 0 then
                pcall(chip_enemy_hp, victim, CFG.pre_chip_hp, "on-hit")
            end

            if victim and CFG.finish_regulars and classify and ONE_TAP_PROFILES[classify(victim)] then
                schedule_finish(victim, victim_current_hp(victim))
            end

            pcall(function()
                local base = damage:get_field("<Damage>k__BackingField")
                if type(base) == "number" and base > 0 and CFG.damage_mult > 0 then
                    local mult = CFG.damage_mult
                    local boosted = base * mult
                    local tag = forced_crit and "crit forced" or (damage_is_critical(damage) and "crit" or "crit?")

                    if CFG.one_tap_regulars and victim and classify then
                        local profile = classify(victim)
                        local hp = victim_current_hp(victim)
                        if ONE_TAP_PROFILES[profile] and hp and hp > 0 then
                            local lethal = hp * CFG.one_tap_overkill + 1.0
                            if boosted < lethal then
                                boosted = lethal
                                state.one_tap_hits = state.one_tap_hits + 1
                                tag = tag .. string.format(", one-tap hp=%.0f", hp)
                            end
                        end
                    end

                    damage:set_field("<Damage>k__BackingField", boosted)
                    state.boosted_hits = state.boosted_hits + 1
                    local flags = ""
                    if info then
                        flags = string.format(", plDmg=%s enDmg=%s self=%s", tostring(try_call(info, "get_IsPlayerDamage")),
                            tostring(try_call(info, "get_IsEnemyDamage")), tostring(try_call(info, "isSelfDamage")))
                    end
                    state.last_dmg_info = string.format("%.2f -> %.2f (x%.3f, %s, victim=%s%s)", base, boosted, boosted / base, tag, victim_source, flags)
                end
            end)
        end, nil)
    end)
    state.dmg_hook_status = ok and "Active (CalculateInfo attacker/victim, forced crit)" or ("Hook failed: " .. tostring(err))
else
    state.dmg_hook_status = "HitController.callbackCalculateDamageByAttacker not found"
end

-- callbackCheckCritical decides crits before damage calc; force true for the player's attacks during Dead Eye.
local check_critical_m = hit_ctrl_t and hit_ctrl_t:get_method("callbackCheckCritical")
state.check_crit_status = "not hooked"
if check_critical_m then
    pcall(function()
        local rt = check_critical_m:get_return_type()
        local names = {}
        for _, pt in ipairs(check_critical_m:get_param_types() or {}) do names[#names + 1] = pt:get_full_name() end
        dlog("callbackCheckCritical(%s) -> %s", table.concat(names, ", "), tostring(rt and rt:get_full_name()))
        if rt and rt:get_full_name() == "System.Boolean" then
            sdk.hook(check_critical_m, function(args)
                local hs = thread.get_hook_storage()
                hs.deadeye_force_crit = false
                if not (CFG.force_critical and deadeye_shot_active()) then return end
                local hit_ctrl = sdk.to_managed_object(args[2])
                local owner = safe_field(hit_ctrl, "<AttackOwner>k__BackingField") or try_call(hit_ctrl, "get_AttackOwner")
                hs.deadeye_force_crit = owner ~= nil and object_touches_set(owner, player_address_set())
            end, function(retval)
                if thread.get_hook_storage().deadeye_force_crit then
                    state.check_crit_forced = state.check_crit_forced + 1
                    return sdk.to_ptr(1)
                end
                return retval
            end)
            state.check_crit_status = "Active (returns true for player attacks)"
        else
            state.check_crit_status = "skipped (returns " .. tostring(rt and rt:get_full_name()) .. ")"
        end
    end)
end

-- ------------------------------------------------------------
-- Enemy accessors
-- ------------------------------------------------------------
local function enemy_game_objects(ctx)
    local list, seen = {}, {}
    for _, getter in ipairs({ "get_BodyGameObject", "get_HeadGameObject", "get_GameObject" }) do
        local go = try_call(ctx, getter)
        if go then
            local a = go:get_address()
            if not seen[a] then
                seen[a] = true
                list[#list + 1] = go
            end
        end
    end
    return list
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
        for _, go in ipairs(enemy_game_objects(ctx)) do
            local ok, comp = pcall(go.call, go, "getComponent(System.Type)", npc_typeof)
            if ok and comp then found = comp; break end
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

local function joint_list(go)
    local out = {}
    local tr = go and try_call(go, "get_Transform")
    if not tr then return out end
    local ok, joints = pcall(tr.call, tr, "get_Joints")
    if not ok or not joints then return out end

    local ok2, elems = pcall(joints.get_elements, joints)
    if ok2 and type(elems) == "table" then
        for _, j in ipairs(elems) do
            local name = try_call(j, "get_Name")
            if name then out[#out + 1] = { joint = j, name = tostring(name) } end
        end
        return out
    end

    local ok3, n = pcall(joints.get_size, joints)
    if ok3 and type(n) == "number" then
        for i = 0, n - 1 do
            local ok4, j = pcall(joints.get_element, joints, i)
            local name = ok4 and j and try_call(j, "get_Name")
            if name then out[#out + 1] = { joint = j, name = tostring(name) } end
        end
    end
    return out
end

local skeleton_cache = {}

local function enemy_joints(ctx)
    local gos = enemy_game_objects(ctx)
    local key = ""
    for _, go in ipairs(gos) do key = key .. tostring(go:get_address()) .. ";" end

    local addr = ctx:get_address()
    local now = os.clock()
    local c = skeleton_cache[addr]
    if c and c.key == key and now - c.time < CFG.skeleton_refresh then
        return c.joints
    end

    local joints = {}
    for _, go in ipairs(gos) do
        for _, j in ipairs(joint_list(go)) do
            j.lname = j.name:lower()
            joints[#joints + 1] = j
        end
    end
    skeleton_cache[addr] = { key = key, time = now, joints = joints }
    return joints
end

function enemy_alive(ctx)
    local hp = try_call(ctx, "get_HitPoint")
    local cur = hp and try_call(hp, "get_CurrentHitPoint")
    if type(cur) == "number" then return cur > 0 end
    return try_call(ctx, "get_IsLively") ~= false
end

function enemy_active(ctx)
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

-- true when the camera is behind the enemy's facing direction (Garrador spine exposure hint)
local function camera_behind_enemy(ctx, cam_pos, root)
    local go = try_call(ctx, "get_BodyGameObject") or try_call(ctx, "get_GameObject")
    local tr = go and try_call(go, "get_Transform")
    local fwd = tr and vec(try_call(tr, "get_AxisZ"))
    if not fwd or not root then return nil end
    local dx, dz = cam_pos.x - root.x, cam_pos.z - root.z
    local h = math.sqrt(dx * dx + dz * dz)
    if h < 0.001 then return nil end
    return ((dx * fwd.x + dz * fwd.z) / h) * CFG.forward_axis_sign < 0
end

-- ------------------------------------------------------------
-- Weak-point resolution
-- ------------------------------------------------------------
local pattern_profile_cache = {}

function classify(ctx)
    local tname = type_name(ctx)
    local kname = kind_name(ctx) or ""
    local key = tname .. "|" .. kname

    local cached = pattern_profile_cache[key]
    if cached == nil then
        cached = false
        for _, rule in ipairs(TYPE_PATTERNS) do
            if tname:find(rule.pattern) or kname:find(rule.pattern) then
                cached = rule.profile
                break
            end
        end
        pattern_profile_cache[key] = cached
    end
    if cached then return cached, tname, kname end

    -- Heuristic (not cached: a Ganado can mutate mid-fight and grow plaga joints)
    for _, j in ipairs(enemy_joints(ctx)) do
        if j.lname:find("plaga", 1, true) or j.lname:find("parasite", 1, true) then
            return "plaga", tname, kname
        end
    end
    return "ganado", tname, kname
end

local function keyword_rank(lname, keywords)
    if not keywords then return nil end
    for i, kw in ipairs(keywords) do
        if lname:find(kw, 1, true) then return i end
    end
    return nil
end

local function profile_rank(lname, profile)
    local r = keyword_rank(lname, profile.keywords)
    if r then return r end
    local f = keyword_rank(lname, profile.fallback)
    if f then return 100 + f end
    return nil
end

local GENERIC_NOTICE_RANK = 500

-- Returns a sorted list of { pos, name, source, rank, yaw, pitch, distance, angle }
local function collect_weak_points(ctx, profile, cam_pos, yaw, pitch, root)
    local cands, seen = {}, {}

    local function add(pos, name, source, rank)
        if not pos then return end
        if root and distance(pos, root) > CFG.max_point_offset then return end
        local existing = seen[name]
        if existing then
            if source == "notice" and existing.source ~= "notice" then
                existing.pos, existing.source = pos, source
            end
            return
        end
        local ty, tp, d = angles_to(cam_pos, pos)
        local c = {
            pos = pos, name = name, source = source, rank = rank,
            yaw = ty, pitch = tp, distance = d,
            angle = angle_between(yaw, pitch, ty, tp),
        }
        seen[name] = c
        cands[#cands + 1] = c
    end

    -- 1. Game-defined aim points (enabled only -> destroyed points drop out automatically)
    local controller = notice_controller(ctx)
    if controller and get_points and aim_point_type then
        local ok, list = pcall(get_points.call, get_points, controller, aim_point_type)
        local n = ok and list and try_call(list, "get_Count") or 0
        for i = 0, n - 1 do
            local p = try_call(list, "get_Item", i)
            if p and safe_field(p, "_IsEnable") then
                local pos = vec(try_call(p, "getPosition"))
                local jname = "NoticePoint_" .. tostring(i)
                local j = safe_field(p, "_Joint")
                local jn = j and try_call(j, "get_Name")
                if jn then jname = tostring(jn) end
                add(pos, jname, "notice", profile_rank(jname:lower(), profile) or GENERIC_NOTICE_RANK)
            end
        end
    end

    -- 2. Skeleton joints matching the profile keywords
    for _, j in ipairs(enemy_joints(ctx)) do
        local rank = profile_rank(j.lname, profile)
        if rank then
            add(vec(try_call(j.joint, "get_Position")), j.name, "joint", rank)
        end
    end

    table.sort(cands, function(a, b)
        if a.rank ~= b.rank then return a.rank < b.rank end
        if a.source ~= b.source then return a.source == "notice" end
        return a.name < b.name
    end)
    return cands
end

local function pick_weak_point(cands, profile, sticky_name)
    if #cands == 0 then return nil end
    if sticky_name then
        for _, c in ipairs(cands) do
            if c.name == sticky_name then return c end
        end
    end
    if not profile.multi then return cands[1] end
    local best = cands[1]
    for _, c in ipairs(cands) do
        if c.rank ~= best.rank then break end
        if c.angle < best.angle then best = c end
    end
    return best
end

local function next_weak_point(cands, current_name)
    if #cands == 0 then return nil end
    for i, c in ipairs(cands) do
        if c.name == current_name then
            return cands[(i % #cands) + 1]
        end
    end
    return cands[1]
end

local function build_target(ctx, cam_pos, yaw, pitch, root_dist_hint)
    local root = enemy_root_position(ctx)
    if not root then return nil end

    local profile_key, tname, kname = classify(ctx)
    local profile = PROFILES[profile_key] or PROFILES.ganado
    local cands = collect_weak_points(ctx, profile, cam_pos, yaw, pitch, root)
    if #cands == 0 then return nil end

    local addr = ctx:get_address()
    local sticky = (state.locked_entity == addr) and state.point_name or nil
    local point = pick_weak_point(cands, profile, sticky)
    if state.cycle_request and state.locked_entity == addr then
        point = next_weak_point(cands, point and point.name) or point
        state.cycle_request = false
    end
    if not point then return nil end

    local behind = nil
    if profile.rear_only then behind = camera_behind_enemy(ctx, cam_pos, root) end

    return {
        context = ctx,
        address = addr,
        pos = point.pos,
        joint = point.name,
        source = point.source,
        profile = profile_key,
        profile_label = profile.label,
        behind = behind,
        angle = point.angle,
        distance = point.distance,
        root_distance = root_dist_hint or distance(cam_pos, root),
        yaw = point.yaw,
        pitch = point.pitch,
        type = tname,
        kind = kname,
        points = cands,
    }
end

local function enemy_list()
    local cm = sdk.get_managed_singleton("chainsaw.CharacterManager")
    local list = cm and try_call(cm, "get_EnemyContextList")
    local n = list and try_call(list, "get_Count") or 0
    return cm, list, n
end

local function find_nearest_front_enemy(cam_pos, yaw, pitch)
    local cm, list, n = enemy_list()
    state.enemy_count = n
    state.candidate_count = 0

    local me = cm and try_call(cm, "getPlayerContextRef")
    local player_pos = (me and vec(try_call(me, "get_Position"))) or cam_pos

    local fx, fz = math.sin(yaw), math.cos(yaw)
    local best = nil

    for i = 0, n - 1 do
        local ctx = list:call("get_Item", i)
        if ctx and not type_name(ctx):find("^chainsaw%.Ch8") and enemy_active(ctx) and enemy_alive(ctx) then
            local root = enemy_root_position(ctx)
            if root then
                local dx, dy, dz = root.x - player_pos.x, root.y - player_pos.y, root.z - player_pos.z
                local root_dist = math.sqrt(dx * dx + dy * dy + dz * dz)
                local horiz = math.sqrt(dx * dx + dz * dz)
                local front_dot = horiz > 0.001 and ((dx * fx + dz * fz) / horiz) or 0.0

                if front_dot > CFG.front_dot_min and root_dist <= CFG.max_lock_distance then
                    if not best or root_dist < best.root_distance then
                        local t = build_target(ctx, cam_pos, yaw, pitch, root_dist)
                        if t and t.distance > 0.3 then
                            state.candidate_count = state.candidate_count + 1
                            best = t
                        end
                    else
                        state.candidate_count = state.candidate_count + 1
                    end
                end
            end
        end
    end

    return best
end

-- F-key target cycling. This deliberately uses the SAME eligibility rules as
-- automatic acquisition (active/alive, in front, within max_lock_distance,
-- and with a valid weak point). It does not alter the automatic initial lock.
-- Candidates are ordered nearest-first; F advances from the current enemy.
local function find_next_front_enemy(cam_pos, yaw, pitch)
    local cm, list, n = enemy_list()
    state.enemy_count = n

    local me = cm and try_call(cm, "getPlayerContextRef")
    local player_pos = (me and vec(try_call(me, "get_Position"))) or cam_pos
    local fx, fz = math.sin(yaw), math.cos(yaw)
    local candidates = {}

    for i = 0, n - 1 do
        local ctx = list:call("get_Item", i)
        if ctx and not type_name(ctx):find("^chainsaw%.Ch8") and enemy_active(ctx) and enemy_alive(ctx) then
            local root = enemy_root_position(ctx)
            if root then
                local dx, dy, dz = root.x - player_pos.x, root.y - player_pos.y, root.z - player_pos.z
                local root_dist = math.sqrt(dx * dx + dy * dy + dz * dz)
                local horiz = math.sqrt(dx * dx + dz * dz)
                local front_dot = horiz > 0.001 and ((dx * fx + dz * fz) / horiz) or 0.0

                if front_dot > CFG.front_dot_min and root_dist <= CFG.max_lock_distance then
                    local target = build_target(ctx, cam_pos, yaw, pitch, root_dist)
                    if target and target.distance > 0.3 then
                        candidates[#candidates + 1] = target
                    end
                end
            end
        end
    end

    table.sort(candidates, function(a, b)
        return a.root_distance < b.root_distance
    end)
    state.candidate_count = #candidates

    if #candidates == 0 then return nil end
    if #candidates == 1 then return candidates[1] end

    local current_index = nil
    for i, target in ipairs(candidates) do
        if target.address == state.locked_entity then
            current_index = i
            break
        end
    end

    if not current_index then return candidates[1] end
    return candidates[(current_index % #candidates) + 1]
end

local function refresh_locked_target(cam_pos, yaw, pitch)
    if not state.locked_entity then return nil end
    local _, list, n = enemy_list()
    for i = 0, n - 1 do
        local ctx = list:call("get_Item", i)
        if ctx and ctx:get_address() == state.locked_entity then
            if enemy_active(ctx) and enemy_alive(ctx) then
                return build_target(ctx, cam_pos, yaw, pitch, nil)
            end
            return nil
        end
    end
    return nil
end

-- One-line explanation of why the nearest enemies are not targetable (logged while Dead Eye finds nothing).
local function diagnose_targets(cam_pos, yaw, pitch)
    local cm, list, n = enemy_list()
    local me = cm and try_call(cm, "getPlayerContextRef")
    local player_pos = (me and vec(try_call(me, "get_Position"))) or cam_pos
    local fx, fz = math.sin(yaw), math.cos(yaw)
    local parts = {}
    for i = 0, math.min(n, 3) - 1 do
        local ctx = list:call("get_Item", i)
        if ctx then
            local root = enemy_root_position(ctx)
            local fd, rd = -9, -1
            if root then
                local dx, dz = root.x - player_pos.x, root.z - player_pos.z
                local h = math.sqrt(dx * dx + dz * dz)
                fd = h > 0.001 and ((dx * fx + dz * fz) / h) or 0
                rd = distance(root, player_pos)
            end
            local profile = PROFILES[classify(ctx)] or PROFILES.ganado
            local cands = root and collect_weak_points(ctx, profile, cam_pos, yaw, pitch, root) or {}
            local controller = notice_controller(ctx)
            local np = 0
            if controller and get_points and aim_point_type then
                local ok, l = pcall(get_points.call, get_points, controller, aim_point_type)
                np = ok and l and try_call(l, "get_Count") or 0
            end
            parts[#parts + 1] = string.format("[%s act=%s alive=%s hp=%s valid=%s setup=%s elim=%s dead=%s draw=%s upd=%s root=%s dist=%.1f front=%.2f joints=%d notice=%d cands=%d]",
                type_name(ctx), tostring(enemy_active(ctx)), tostring(enemy_alive(ctx)), tostring(victim_current_hp(ctx)),
                tostring(try_call(ctx, "get_Valid")), tostring(try_call(ctx, "get_Setupped")),
                tostring(try_call(ctx, "get_IsEliminated")), tostring(try_call(ctx, "get_IsRegisteredDeadBody")),
                tostring(try_call(try_call(ctx, "get_BodyGameObject") or try_call(ctx, "get_GameObject"), "get_DrawSelf")),
                tostring(try_call(try_call(ctx, "get_BodyGameObject") or try_call(ctx, "get_GameObject"), "get_UpdateSelf")),
                root and "ok" or "nil", rd, fd, #enemy_joints(ctx), np, #cands)
        end
    end
    return table.concat(parts, " ")
end

-- ------------------------------------------------------------
-- Camera hook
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
                state.point_name = nil
                return
            end

            if try_call(camera, "get_IsControlEnable") == false then return end

            local cam_pos = vec(safe_field(camera, "_CameraPosition"))
            local yaw = safe_field(camera, "_Yaw")
            local pitch = safe_field(camera, "_Pitch")
            if not cam_pos or not finite(yaw) or not finite(pitch) then return end

            local t = nil
            if state.target_cycle_request then
                state.target_cycle_request = false
                t = find_next_front_enemy(cam_pos, yaw, pitch)
                if t then
                    state.locked_entity = t.address
                    state.point_name = t.joint
                    state.pull_time = os.clock()
                    state.status = "Dead Eye target switched (F)"
                end
            end

            if not t then
                t = refresh_locked_target(cam_pos, yaw, pitch)
            end
            if not t then
                state.point_name = nil
                t = find_nearest_front_enemy(cam_pos, yaw, pitch)
                state.locked_entity = t and t.address or nil
            end

            state.candidate = t
            state.points = t and t.points or {}
            if not t then
                state.pull_time = os.clock()
                if state.enemy_count > 0 and os.clock() - state.last_diag > 1.0 then
                    state.last_diag = os.clock()
                    state.diag = diagnose_targets(cam_pos, yaw, pitch)
                    dlog("no target: %s", state.diag)
                end
                return
            end
            state.point_name = t.joint

            if not state.hp_dumped then
                state.hp_dumped = true
                pcall(dump_hitpoint, t.context)
            end

            if CFG.pre_chip_on_lock and CFG.pre_chip_hp > 0 then
                pcall(chip_enemy_hp, t.context, CFG.pre_chip_hp, "on-lock")
            end

            local ny, np = t.yaw, t.pitch
            if not CFG.instant_snap then
                local now = os.clock()
                local dt = math.max(0.0, math.min(0.05, now - (state.pull_time or now)))
                state.pull_time = now
                local alpha = 1.0 - math.exp(-CFG.pull_speed * dt)
                ny = wrap(yaw + wrap(t.yaw - yaw) * alpha)
                np = pitch + (t.pitch - pitch) * alpha
            end
            np = math.max(-math.pi * 0.495, math.min(math.pi * 0.495, np))

            set_yaw_pitch:call(camera, ny, np)
            apply_yaw_pitch:call(camera)

            state.snap_count = state.snap_count + 1
            state.last_snap_target = string.format("%s | %s | %s", tostring(t.type), tostring(t.profile), tostring(t.joint))
            state.snap_error = nil
        end)

        if not ok then state.snap_error = tostring(err) end
        return retval
    end)
else
    state.camera_error = "Camera methods not found (PlayerCameraController / TwirlerCameraControllerRoot)"
end

-- ------------------------------------------------------------
-- Session transitions & frame loop
-- ------------------------------------------------------------
local function enter_deadeye()
    state.locked_entity = nil
    state.point_name = nil
    state.pull_time = os.clock()
    if enable_slowmo() then
        state.deadeye_active = true
        state.enter_time = now_seconds()
        state.warning = false
        local mode = current_mode()
        state.remaining = mode.duration > 0 and mode.duration or nil
        state.status = string.format("Dead Eye ACTIVE [%s] | weak-point lock | 100%% crit | x%.1f dmg on top", mode.name, CFG.damage_mult)
        dlog("ENTER Dead Eye (time scale %.2f, mode %s)", CFG.time_scale, mode.name)
    else
        state.deadeye_active = false
        state.status = "Slow-motion error: " .. tostring(state.slowmo_error)
        dlog("ENTER failed: %s", tostring(state.slowmo_error))
    end
end

local function exit_deadeye(reason)
    restore_slowmo()
    dlog("EXIT Dead Eye: %s | snaps=%d crits=%d boosted=%d skipped=%d chips=%d", tostring(reason),
        state.snap_count, state.critical_overrides, state.boosted_hits, state.skipped_hits, state.chip_count)
    state.deadeye_active = false
    state.enter_time = nil
    state.remaining = nil
    state.warning = false
    state.candidate = nil
    state.points = {}
    state.locked_entity = nil
    state.point_name = nil
    state.target_cycle_request = false
    state.pull_time = nil
    state.last_snap_target = "None"
    state.status = reason
end

local function dump_locked_joints()
    local t = state.candidate
    if not t or not t.context then
        log.info("[DeadEye] no locked target to dump")
        return
    end
    log.info(string.format("[DeadEye] ---- joint dump: %s / %s / profile=%s ----", tostring(t.type), tostring(t.kind), tostring(t.profile)))
    for _, j in ipairs(enemy_joints(t.context)) do
        log.info("[DeadEye] joint: " .. j.name)
    end
    for _, p in ipairs(t.points or {}) do
        log.info(string.format("[DeadEye] weakpoint: %-32s src=%-6s rank=%d", p.name, p.source, p.rank))
    end
    log.info("[DeadEye] ---- end dump ----")
end

-- Burst countdown: sets the warning flag and ends Dead Eye when the mode's duration is spent.
local function update_burst_timer()
    if not state.deadeye_active or not state.enter_time then return false end
    local mode = current_mode()
    if mode.duration <= 0 then
        state.remaining, state.warning = nil, false
        return false
    end
    local remaining = mode.duration - (now_seconds() - state.enter_time)
    state.remaining = remaining
    state.warning = remaining <= mode.warn
    if remaining <= 0 then
        state.rearm_needed = true
        exit_deadeye(string.format("%s spent | release RMB to re-arm", mode.name))
        return true
    end
    return false
end

local function screen_size()
    local ok, size = pcall(imgui.get_display_size)
    if ok and size and size.x and size.y and size.x > 0 then return size.x, size.y end
    return 1920, 1080
end

local function draw_overlay()
    if not draw or not draw.text then return end
    local now = now_seconds()
    local w, h = screen_size()

    if state.warning and state.deadeye_active then
        local pulse = 0.55 + 0.45 * math.sin(now * 9.0)
        local alpha = math.floor(90 + 165 * pulse)
        local color = (alpha << 24) | 0xE8D8B0
        local text = "...Dead Eye about to Exit..."
        draw.text(text, w * 0.5 - 100, h * 0.70, color)
        if state.remaining then
            draw.text(string.format("%.1f", math.max(0, state.remaining)), w * 0.5 - 12, h * 0.70 + 18, color)
        end
    end

    if state.toast and now < state.toast_until then
        local fade = math.min(1.0, (state.toast_until - now) / 0.4)
        local alpha = math.floor(255 * fade)
        draw.text(state.toast, w * 0.5 - 80, h * 0.62, (alpha << 24) | 0xFFFFFF)
    elseif state.toast then
        state.toast = nil
    end
end

re.on_frame(function()
    local ok, err = pcall(function()
    local rmb_down = reframework:is_key_down(CFG.rmb_vk)
    local caps_down = reframework:is_key_down(CFG.caps_lock_vk)
    local caps_pressed = caps_down and not state.last_caps_down
    state.last_caps_down = caps_down

    state.rmb_held = rmb_down
    state.caps_on = caps_down

    if state.deadeye_active and os.clock() - state.last_log > 1.0 then
        state.last_log = os.clock()
        local t = state.candidate
        dlog("tick aiming=%s enemies=%d cands=%d locked=%s snaps=%d snap_err=%s crits=%d forced=%d/%d spread0=%d dmg_calls=%d atk_miss=%d victim_miss=%d boosted=%d skipped=%d last_hit=%s attacker=%s",
            tostring(state.aiming), state.enemy_count, state.candidate_count,
            t and (tostring(t.type) .. "/" .. tostring(t.joint)) or "none",
            state.snap_count, tostring(state.snap_error), state.critical_overrides, state.forced_crits, state.check_crit_forced,
            state.spread_overrides, state.dmg_calls,
            state.dmg_attacker_miss, state.dmg_victim_miss, state.boosted_hits,
            state.skipped_hits, tostring(state.last_dmg_info), tostring(state.last_attacker))
    end

    local cycle_down = reframework:is_key_down(CFG.cycle_vk)
    if cycle_down and not state.last_cycle_down and state.deadeye_active then
        state.cycle_request = true
    end
    state.last_cycle_down = cycle_down

    local target_cycle_down = reframework:is_key_down(CFG.target_cycle_vk)
    if target_cycle_down and not state.last_target_cycle_down and state.deadeye_active then
        state.target_cycle_request = true
    end
    state.last_target_cycle_down = target_cycle_down

    local mode_down = reframework:is_key_down(CFG.mode_vk)
    if mode_down and not state.last_mode_down then
        CFG.mode_index = (CFG.mode_index % #MODES) + 1
        show_toast("Dead Eye mode: " .. current_mode().name, 1.5)
        dlog("mode -> %s", current_mode().name)
    end
    state.last_mode_down = mode_down

    pcall(draw_overlay)

    if state.dump_request then
        state.dump_request = false
        pcall(dump_locked_joints)
    end

    if state.hp_dump_request then
        state.hp_dump_request = false
        if state.candidate and state.candidate.context then
            pcall(dump_hitpoint, state.candidate.context)
        end
    end

    pcall(process_pending_finish)

    if not rmb_down then
        state.rearm_needed = false
        if state.deadeye_active or slowmo.enabled then
            exit_deadeye("RMB released | Dead Eye exited - aim and press Caps Lock to re-arm")
        else
            state.status = "Hold RMB to aim, then press Caps Lock for Dead Eye"
        end
        return
    end

    if caps_pressed then
        if state.deadeye_active then
            exit_deadeye("Caps Lock | Dead Eye exited, vanilla aiming continues")
        elseif state.rearm_needed then
            state.status = current_mode().name .. " spent | release RMB, aim again and press Caps Lock"
        else
            enter_deadeye()
        end
        return
    end

    if state.deadeye_active then
        local now = current_scene()
        if slowmo.scene and now ~= slowmo.scene then
            exit_deadeye("Scene changed | Dead Eye exited")
            return
        end
        if update_burst_timer() then return end
        enable_slowmo()
    elseif slowmo.enabled then
        restore_slowmo()
    else
        state.status = state.rearm_needed
            and (current_mode().name .. " spent | release RMB to re-arm")
            or "Vanilla aiming | press Caps Lock for Dead Eye"
    end
    end)
    if not ok then
        local msg = tostring(err)
        if state.frame_error ~= msg then
            state.frame_error = msg
            dlog("on_frame ERROR: %s", msg)
        end
    end
end)

if re.on_script_reset then
    re.on_script_reset(function()
        restore_slowmo()
        state.deadeye_active = false
        state.candidate = nil
        state.locked_entity = nil
        state.point_name = nil
        state.target_cycle_request = false
    end)
end

dlog("loaded | camera hook: %s | crit: %s | checkCrit: %s | spread: %s | fire rate: %s | dmg: %s | steer: %s",
    state.camera_error and ("FAILED - " .. state.camera_error) or "installed",
    tostring(state.critical_hook_status), tostring(state.check_crit_status), tostring(state.spread_status),
    tostring(state.fire_rate_status), tostring(state.dmg_hook_status), tostring(state.steer_status))

-- ------------------------------------------------------------
-- Debug UI
-- ------------------------------------------------------------
re.on_draw_ui(function()
    if not CFG.debug_ui then return end
    if not imgui.tree_node("RE4R Dead Eye (weak-point lock)") then return end

    imgui.text("RMB Held: " .. (state.rmb_held and "YES" or "NO"))
    imgui.text("Caps Lock key: " .. (state.caps_on and "DOWN" or "up") .. " (press while aiming to arm / disarm)")
    imgui.text("Game Aiming State: " .. (state.aiming and "YES" or "NO"))
    imgui.text("Dead Eye: " .. (state.deadeye_active and "ACTIVE" or "INACTIVE"))
    imgui.text(string.format("Slow Motion: %s", slowmo.enabled and string.format("ENABLED (%d%%)", math.floor(CFG.time_scale * 100 + 0.5)) or "OFF"))
    imgui.text("Status: " .. tostring(state.status))
    local mode = current_mode()
    if state.deadeye_active and state.remaining then
        imgui.text(string.format("Mode: %s | remaining %.1f s%s", mode.name, math.max(0, state.remaining), state.warning and "  << about to exit" or ""))
    else
        imgui.text("Mode: " .. mode.name .. " (V cycles)")
    end

    imgui.separator()
    local changed
    changed, CFG.mode_index = imgui.combo("Shootout mode", CFG.mode_index, MODE_NAMES)
    if changed then show_toast("Dead Eye mode: " .. current_mode().name, 1.5) end
    changed, CFG.time_scale = imgui.slider_float("Time scale", CFG.time_scale, 0.05, 1.0)
    changed, CFG.pull_speed = imgui.slider_float("Pull speed", CFG.pull_speed, 1.0, 80.0)
    changed, CFG.instant_snap = imgui.checkbox("Instant snap", CFG.instant_snap)
    changed, CFG.max_lock_distance = imgui.slider_float("Max lock distance", CFG.max_lock_distance, 5.0, 150.0)
    changed, CFG.steer_bullets = imgui.checkbox("Steer bullets to locked weak point", CFG.steer_bullets)
    changed, CFG.zero_spread = imgui.checkbox("Zero shot spread (RandomRadius = 0)", CFG.zero_spread)
    changed, CFG.fire_rate_mult = imgui.slider_float("Fire rate multiplier", CFG.fire_rate_mult, 1.0, 4.0)
    changed, CFG.fire_rate_is_interval = imgui.checkbox("Fire-rate stat is an interval (uncheck if shots got slower)", CFG.fire_rate_is_interval)
    changed, CFG.force_critical = imgui.checkbox("Force 100% critical", CFG.force_critical)
    changed, CFG.damage_mult = imgui.slider_float("Damage multiplier (on top of crit)", CFG.damage_mult, 1.0, 20.0)
    changed, CFG.enemy_victims_only = imgui.checkbox("Enemy victims only", CFG.enemy_victims_only)
    changed, CFG.require_player_attacker = imgui.checkbox("Require player as attacker", CFG.require_player_attacker)
    changed, CFG.one_tap_regulars = imgui.checkbox("One-tap Ganados / Plagas", CFG.one_tap_regulars)
    changed, CFG.one_tap_overkill = imgui.slider_float("One-tap overkill (x HP)", CFG.one_tap_overkill, 1.0, 10.0)
    changed, CFG.pre_chip_on_lock = imgui.checkbox("Pre-chip full HP on lock", CFG.pre_chip_on_lock)
    changed, CFG.pre_chip_on_hit = imgui.checkbox("Pre-chip full HP on hit", CFG.pre_chip_on_hit)
    changed, CFG.pre_chip_hp = imgui.slider_float("Pre-chip amount (HP)", CFG.pre_chip_hp, 0.0, 50.0)
    changed, CFG.finish_regulars = imgui.checkbox("Finish Ganados / Plagas that survive a Dead Eye hit", CFG.finish_regulars)

    imgui.separator()
    imgui.text("Critical hook: " .. tostring(state.critical_hook_status))
    imgui.text("Critical overrides: " .. tostring(state.critical_overrides) .. " | CalculateInfo.IsCritical forced: " .. tostring(state.forced_crits) .. " | checkCritical forced: " .. tostring(state.check_crit_forced))
    imgui.text("checkCritical hook: " .. tostring(state.check_crit_status))
    imgui.text("Spread hook: " .. tostring(state.spread_status) .. " | overrides: " .. tostring(state.spread_overrides))
    imgui.text("Fire-rate hook: " .. tostring(state.fire_rate_status) .. " | overrides: " .. tostring(state.fire_rate_overrides) .. " | last: " .. tostring(state.fire_rate_sample))
    imgui.text("Damage hook: " .. tostring(state.dmg_hook_status))
    imgui.text(string.format("Hook multiplier: x%.2f (x%.2f vs. non-crit incl. 3.5x crit)", CFG.damage_mult, CFG.damage_mult * 3.5))
    imgui.text("Boosted hits: " .. tostring(state.boosted_hits) .. " | one-tap: " .. tostring(state.one_tap_hits) .. " | skipped (non-enemy victim): " .. tostring(state.skipped_hits))
    imgui.text(string.format("Damage callbacks: %d | attacker unresolved: %d | victim unresolved: %d | player-victim skipped: %d", state.dmg_calls, state.dmg_attacker_miss, state.dmg_victim_miss, state.dmg_player_victim))
    imgui.text("Last attacker: " .. tostring(state.last_attacker))
    imgui.text("Last hit: " .. tostring(state.last_dmg_info))
    imgui.text("Pre-chips: " .. tostring(state.chip_count) .. " | " .. tostring(state.chip_status))
    imgui.text("Finisher: " .. tostring(state.finish_count) .. " | " .. tostring(state.finish_status))
    imgui.text("Bullet steering: " .. tostring(state.steer_status) .. " | steered shells: " .. tostring(state.steered_shells))

    imgui.separator()
    imgui.text("Snap applications: " .. tostring(state.snap_count))
    imgui.text("Last snap target: " .. tostring(state.last_snap_target))
    imgui.text("Enemy contexts: " .. tostring(state.enemy_count))
    imgui.text("Candidates in front: " .. tostring(state.candidate_count))

    local t = state.candidate
    if t then
        imgui.separator()
        imgui.text("LOCKED: " .. tostring(t.type))
        imgui.text("Kind: " .. tostring(t.kind ~= "" and t.kind or "?"))
        imgui.text("Profile: " .. tostring(t.profile_label))
        imgui.text(string.format("Point: %s (%s)", tostring(t.joint), tostring(t.source)))
        imgui.text(string.format("Angle: %.2f deg | Dist: %.2f m", math.deg(t.angle), t.distance))
        if t.behind ~= nil then
            imgui.text("Spine exposure: " .. (t.behind and "BEHIND (exposed)" or "FRONT (flank!)"))
        end
        if #state.points > 0 then
            imgui.text(string.format("Weak points (%d) - X cycles:", #state.points))
            for _, p in ipairs(state.points) do
                local mark = (p.name == t.joint) and " > " or "   "
                imgui.text(string.format("%s%-28s %-6s r=%d  %.1f deg", mark, p.name, p.source, p.rank, math.deg(p.angle)))
            end
        end
        if imgui.button("Dump joints to REFramework log") then
            state.dump_request = true
        end
        imgui.same_line()
        if imgui.button("Dump HitPoint to REFramework log") then
            state.hp_dump_request = true
        end
        local hp = victim_current_hp(t.context)
        if hp then imgui.text(string.format("Target HP: %.0f", hp)) end
    end

    if state.camera_error then imgui.text("Camera error: " .. tostring(state.camera_error)) end
    if state.snap_error then imgui.text("Snap error: " .. tostring(state.snap_error)) end
    if state.slowmo_error then imgui.text("Slow-motion error: " .. tostring(state.slowmo_error)) end
    if state.frame_error then imgui.text("Frame error: " .. tostring(state.frame_error)) end
    if not state.candidate and state.deadeye_active then imgui.text_wrapped("Why no target: " .. tostring(state.diag)) end

    imgui.tree_pop()
end)
