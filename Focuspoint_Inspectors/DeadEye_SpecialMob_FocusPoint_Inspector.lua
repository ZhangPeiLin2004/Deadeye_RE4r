-- RE4R Dead Eye - Special Mob Focus Point Inspector
-- Standalone REFramework diagnostic. Does NOT alter aim, damage, critical rate,
-- time scale, enemy state, or weapon behavior.
--
-- Inspect all enemy contexts and their enabled/disabled Aim NoticePoints.
-- Intended for: Garrador, El Gigante (including armored Los Dos Gigantes),
-- and Saddler Stage II. It deliberately does not assume their internal type names.

local LOG_PREFIX = "[DeadEye Focus Inspector] "
local MAX_UI_ENEMIES = 40
local SCAN_INTERVAL = 1.0

local function log(s)
    log.info(LOG_PREFIX .. tostring(s))
end

local function safe_call(obj, name, ...)
    if not obj then return nil end
    local args = {...}
    local ok, result = pcall(function()
        local td = obj:get_type_definition()
        if not td then return nil end
        local m = td:get_method(name)
        if not m then return nil end
        return m:call(obj, table.unpack and table.unpack(args) or unpack(args))
    end)
    if ok then return result end
    return nil
end

local function safe_field(obj, name)
    if not obj then return nil end
    local ok, result = pcall(function() return obj:get_field(name) end)
    if ok then return result end
    return nil
end

local function safe_type(obj)
    if not obj then return "<nil>" end
    local ok, name = pcall(function()
        return obj:get_type_definition():get_full_name()
    end)
    return ok and tostring(name) or "<unknown type>"
end

local function safe_address(obj)
    if not obj then return "?" end
    local ok, value = pcall(function() return obj:get_address() end)
    return ok and tostring(value) or "?"
end

local function read_vec(v)
    if not v then return nil end
    local ok, x, y, z = pcall(function() return v.x, v.y, v.z end)
    if ok and type(x) == "number" and type(y) == "number" and type(z) == "number" then
        return { x = x, y = y, z = z }
    end
    return nil
end

local function vec_string(v)
    if not v then return "(position unavailable)" end
    return string.format("(%.3f, %.3f, %.3f)", v.x, v.y, v.z)
end

local function field_bool(obj, name)
    local v = safe_field(obj, name)
    if v == nil then return "?" end
    return tostring(v)
end

local cm_t = sdk.find_type_definition("chainsaw.CharacterManager")
local npc_t = sdk.find_type_definition("chainsaw.NoticePointController")
local notice_type_t = sdk.find_type_definition("chainsaw.NoticeDefine.Type")
local selector_t = sdk.find_type_definition("chainsaw.PlayerAimAssistTargetSelector")
local get_enemy_list_m = cm_t and cm_t:get_method("get_EnemyContextList")
local get_notice_points_m = npc_t and npc_t:get_method("getEnableNoticePointList(chainsaw.NoticeDefine.Type)")
local aim_point_type = nil
local npc_typeof = nil

pcall(function()
    aim_point_type = notice_type_t:get_field("Aim"):get_data(nil)
end)
pcall(function() npc_typeof = sdk.typeof("chainsaw.NoticePointController") end)

local selector_info = {}
local controller_cache = {}
local results = {}
local last_scan = 0
local scan_status = "Not scanned yet"
local scan_count = 0
local scan_errors = {}

-- The selector hook is read-only: it remembers NoticePointControllers already
-- exposed by the game's own aim-assist collection, as in the working Proto V.
if selector_t then
    local collect = selector_t:get_method("collectTarget")
    if collect then
        sdk.hook(collect, function(args)
            pcall(function()
                thread.get_hook_storage().focus_inspector_selector = sdk.to_managed_object(args[2])
            end)
        end, function(retval)
            local selector = thread.get_hook_storage().focus_inspector_selector
            if selector then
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
                                time = now
                            }
                        end
                    end
                end)
            end
            return retval
        end)
    end
end

local function get_body_go(ctx)
    return safe_call(ctx, "get_BodyGameObject") or safe_call(ctx, "get_GameObject")
end

local function get_controller(ctx)
    local key = safe_address(ctx)
    local go = get_body_go(ctx)
    local body_key = safe_address(go)
    local cached = controller_cache[key]
    if cached and cached.body == body_key then return cached.obj end

    local found = safe_call(ctx, "get_NoticePointController")
    if not found and npc_typeof then
        local getters = { "get_BodyGameObject", "get_GameObject", "get_OwnerGameObject", "get_HeadGameObject" }
        for _, getter in ipairs(getters) do
            local candidate_go = safe_call(ctx, getter)
            if candidate_go then
                local ok, comp = pcall(function()
                    return candidate_go:call("getComponent(System.Type)", npc_typeof)
                end)
                if ok and comp then found = comp; break end
            end
        end
    end

    if not found then
        local info = selector_info[key]
        if info and info.controller and (os.clock() - info.time) < 3.0 then
            found = info.controller
        end
    end

    if found then controller_cache[key] = { obj = found, body = body_key } end
    return found
end

local function get_root_position(ctx)
    local p = read_vec(safe_call(ctx, "get_Position"))
    if p then return p end
    local go = get_body_go(ctx)
    local tr = go and safe_call(go, "get_Transform")
    return tr and read_vec(safe_call(tr, "get_Position")) or nil
end

local function get_hp_text(ctx)
    local hp = safe_call(ctx, "get_HitPoint")
    local current = hp and safe_call(hp, "get_CurrentHitPoint")
    if type(current) == "number" then return string.format("%.2f", current) end
    return "?"
end

local function inspect_context(ctx, index)
    local row = {
        index = index,
        type = safe_type(ctx),
        address = safe_address(ctx),
        hp = get_hp_text(ctx),
        root = get_root_position(ctx),
        points = {},
        controller_type = "<unavailable>",
        controller_address = "?",
        error = nil
    }

    local controller = get_controller(ctx)
    if not controller then
        row.error = "NoticePointController not found"
        return row
    end
    row.controller_type = safe_type(controller)
    row.controller_address = safe_address(controller)

    if not get_notice_points_m or aim_point_type == nil then
        row.error = "Aim NoticePoint API or enum unavailable"
        return row
    end

    local ok, list = pcall(get_notice_points_m.call, get_notice_points_m, controller, aim_point_type)
    if not ok or not list then
        row.error = "getEnableNoticePointList(Aim) failed"
        return row
    end

    local count = safe_call(list, "get_Count") or 0
    row.point_count = count
    for i = 0, count - 1 do
        local point = safe_call(list, "get_Item", i)
        if point then
            local joint = safe_field(point, "_Joint")
            local joint_name = joint and safe_call(joint, "get_Name") or "<no joint>"
            local pos = read_vec(safe_call(point, "getPosition"))
            row.points[#row.points + 1] = {
                index = i,
                enabled = field_bool(point, "_IsEnable"),
                joint = tostring(joint_name),
                position = pos,
                point_type = safe_type(point),
                joint_type = joint and safe_type(joint) or "<nil>"
            }
        end
    end
    return row
end

local function run_scan()
    results = {}
    scan_errors = {}
    local cm = sdk.get_managed_singleton("chainsaw.CharacterManager")
    if not cm then
        scan_status = "CharacterManager unavailable"
        log(scan_status)
        return
    end

    local list = get_enemy_list_m and safe_call(cm, "get_EnemyContextList") or nil
    if not list then
        scan_status = "EnemyContextList unavailable"
        log(scan_status)
        return
    end

    local count = safe_call(list, "get_Count") or 0
    for i = 0, count - 1 do
        local ctx = safe_call(list, "get_Item", i)
        if ctx then
            local row = inspect_context(ctx, i)
            results[#results + 1] = row
            if row.error then scan_errors[#scan_errors + 1] = row.type .. " @ " .. row.address .. ": " .. row.error end
        end
    end

    last_scan = os.clock()
    scan_count = scan_count + 1
    scan_status = string.format("Scan %d complete | %d enemy contexts | %d without point data", scan_count, #results, #scan_errors)

    log("============================================================")
    log(scan_status)
    for _, row in ipairs(results) do
        log(string.format("ENEMY[%d] type=%s address=%s HP=%s root=%s", row.index, row.type, row.address, row.hp, vec_string(row.root)))
        log("  NoticePointController=" .. row.controller_type .. " @ " .. row.controller_address)
        if row.error then log("  ERROR: " .. row.error) end
        for _, p in ipairs(row.points) do
            log(string.format("  AIM[%d] enabled=%s joint=%s pos=%s | point=%s | jointType=%s", p.index, p.enabled, p.joint, vec_string(p.position), p.point_type, p.joint_type))
        end
        if #row.points == 0 and not row.error then log("  No Aim points returned") end
    end
    log("Scan finished. Search log.txt for 'DeadEye Focus Inspector'.")
end

re.on_frame(function()
    if os.clock() - last_scan >= SCAN_INTERVAL and last_scan > 0 then
        -- No automatic repeated full scan; the UI button controls scans.
        last_scan = os.clock()
    end
end)

re.on_draw_ui(function()
    if not imgui.tree_node("Dead Eye - Special Mob Focus Point Inspector") then return end

    imgui.text("Read-only diagnostic: no aiming, damage, critical-rate, or time-scale changes.")
    imgui.text("Inspect every enemy context; no assumed Garrador / El Gigante / Saddler type names.")
    if imgui.button("Scan / Refresh Enemy Focus Points") then run_scan() end
    imgui.text("Status: " .. tostring(scan_status))
    imgui.text("Aim API: " .. (get_notice_points_m and "found" or "MISSING") .. " | Aim enum: " .. (aim_point_type ~= nil and "found" or "MISSING"))

    local shown = 0
    for _, row in ipairs(results) do
        if shown >= MAX_UI_ENEMIES then break end
        shown = shown + 1
        local label = string.format("[%d] %s | HP %s | %d Aim points", row.index, row.type, row.hp, #row.points)
        if imgui.tree_node(label) then
            imgui.text("Enemy address: " .. row.address)
            imgui.text("Root position: " .. vec_string(row.root))
            imgui.text("Controller: " .. row.controller_type .. " @ " .. row.controller_address)
            if row.error then imgui.text("ERROR: " .. row.error) end
            for _, p in ipairs(row.points) do
                imgui.text(string.format("Aim[%d] enabled=%s | joint=%s", p.index, p.enabled, p.joint))
                imgui.text("  Position: " .. vec_string(p.position))
                imgui.text("  Types: " .. p.point_type .. " / " .. p.joint_type)
            end
            imgui.tree_pop()
        end
    end
    if #results > MAX_UI_ENEMIES then
        imgui.text(string.format("UI shows first %d of %d contexts. Full scan is in log.txt.", MAX_UI_ENEMIES, #results))
    end
    if #scan_errors > 0 then
        imgui.separator()
        imgui.text("Contexts without NoticePoint data: " .. tostring(#scan_errors))
        for i = 1, math.min(#scan_errors, 8) do imgui.text(scan_errors[i]) end
    end
    imgui.tree_pop()
end)

log("Loaded. Open Script Generated UI -> Dead Eye - Special Mob Focus Point Inspector, then click Scan / Refresh.")
