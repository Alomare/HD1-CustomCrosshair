-- Custom Crosshair: the aim cursor of the game replaced with a crosshair drawn from shapes, one look
-- between shots (idle) and one while aiming, set in the Options tab of the mod in Obsidian, and a
-- hitmarker that flashes around the crosshair on hits and kills.
--
-- The game shows the aim cursor as a hardware cursor: CursorManager hands a path to
-- Window.set_cursor, "hud/cursors/game" while aiming, "game_inactive" between shots, five
-- "game_transition_0N" frames from one to the other, "menu" in menus, and "invisible" to hide it, each
-- with "_large" after it when the large cursor is on. A hook on Window.set_cursor swaps the game
-- cursor of each state whose shape isn't "game" for the invisible one, and leaves every other cursor
-- alone. Every frame the crosshair is drawn with obsidian.ui.canvas at the mouse, in the look of the
-- state CursorManager asked for. With Eyes of Liberty steering the view, it is drawn where that
-- mod says shots go instead.
--
-- With the game option that keeps the crosshair up turned off, the game hides the cursor between
-- shots and draws the cursor image flying back to the Helldiver (InputComponent.update_masters,
-- Gui.bitmap_uv with "cursor_game"). That image is caught while the input code runs, and the aiming
-- crosshair flies back in place of the image, shrinking and fading the same way.
--
-- The hitmarker hears hits from Obsidian API (combat.on_hit, every hit a player of this machine lands
-- that costs health, whichever machine runs the enemy) and kills from the event the game sends to the
-- machine of the killer (on_enemy_killed). Only the main player of this machine counts, never a
-- teammate, a bot or a second controller. With the hitmarker off, nothing listens.
local shapes = obsidian.module("src/shapes")
local hitmarker = obsidian.module("src/hitmarker")
local spin = obsidian.module("src/spin")

local VERSION = "1.1.1"
local MOD_ID = "alomare.customcrosshair"
-- Eyes of Liberty: the id it has now, then the ids it had before (Eyes of Liberty from 0.8.0 to 0.9.1,
-- Integrated Third Person before that).
local ITP_IDS = { "alomare.eyesofliberty", "alomare.unleashedcamera", "alomare.integratedthirdperson" }
local API_ID = "obsidian.api"

-- Under the in-game menu of Obsidian (876). The shadow with the blur copies, the outline and the lines
-- take one layer each, then the outline and the lines of the hitmarker.
local LAYER = 860
local ROLE_LAYER = { blur = 0, shadow = 0, outline = 1, fill = 2 }
local MARK_LAYER = { outline = 3, fill = 4 }

local GAME = "hud/cursors/game"
local INACTIVE = "hud/cursors/game_inactive"
local MENU = "hud/cursors/menu"
local HIDDEN = "hud/cursors/invisible"
local TRANSITION = "hud/cursors/game_transition_"
local LARGE = "_large"
local SPRITE = "cursor_game"
local SPRITE_SIZE = 32

local export = { version = VERSION }

local function option(id, default)
	local v = obsidian.settings.get(id)
	if v == nil then return default end
	return v
end

if option("enabled", true) == false then return export end

local ui = obsidian.ui
if not (type(ui) == "table" and type(ui.canvas) == "function") then
	obsidian.log("custom crosshair: this Obsidian has no obsidian.ui canvas, so the game cursor stays")
	return export
end

local settings = {
	idle = shapes.settings("idle", obsidian.settings.get),
	aim = shapes.settings("aim", obsidian.settings.get),
}
-- States whose game cursor goes: every shape but "game".
local hide = { idle = settings.idle.shape ~= "game", aim = settings.aim.shape ~= "game" }
local crosshair = hide.idle or hide.aim

-- The hitmarker settings, or nil while it is off or Obsidian API can't tell hits.
local marker = hitmarker.settings(obsidian.settings.get)
local api = nil
if hitmarker.shown(marker) then
	local ok, mod = pcall(obsidian.import, API_ID)
	if ok and type(mod) == "table" and type(mod.combat) == "table" and type(mod.combat.on_hit) == "function"
		and type(mod.events) == "table" and type(mod.game) == "table" then
		api = mod
	else
		obsidian.log("custom crosshair: the hitmarker needs Obsidian API 1.14.0 or later, so it stays off")
	end
end
if not api then marker = nil end

if not (crosshair or marker) then
	obsidian.log("custom crosshair: both states keep the game cursor")
	return export
end

-- A look: the layers of shapes.layers with a color each, and a point buffer for every polygon, so
-- drawing a frame makes no tables. `centre` is where the centre of the crosshair sits in the aim
-- pixel, for the hitmarker.
local function compile(s, factor)
	local look = shapes.layers(s, factor, true)
	for _, layer in ipairs(look) do
		layer.color = shapes.color_of(s, layer.role, layer.weight)
		layer.z = LAYER + (ROLE_LAYER[layer.role] or 2)
		for _, item in ipairs(layer.items) do
			if item.kind == "poly" then item.buf = {} end
		end
	end
	-- As shapes.layers works it out.
	look.factor = factor or 1
	look.centre = shapes.centre((s.thickness or 1) * ((s.scale or 1) * (factor or 1)))
	return look
end

-- A state left on "game" compiles to an empty look: the game draws that cursor.
local looks = { idle = compile(settings.idle), aim = compile(settings.aim) }
looks.aim.spreads = true

-- In third person the game shows no cursor, so a state left on "game" takes the default look there.
local third_looks = {
	idle = hide.idle and looks.idle or compile(shapes.DEFAULTS.idle),
	aim = hide.aim and looks.aim or compile(shapes.DEFAULTS.aim),
}

-- The same at the size of a view of split screen (Eyes of Liberty draws the marks smaller there).
local third_sizes = { [1] = third_looks }
local function third_at(factor)
	factor = type(factor) == "number" and factor > 0 and factor or 1
	local pick = third_sizes[factor]
	if not pick then
		pick = { idle = compile(hide.idle and settings.idle or shapes.DEFAULTS.idle, factor),
			aim = compile(hide.aim and settings.aim or shapes.DEFAULTS.aim, factor) }
		pick.aim.spreads = hide.aim and true or nil
		third_sizes[factor] = pick
	end
	return pick
end

-- The aiming look at a tenth of the size at a time, for the cursor flying back.
local flying = {}
local function flying_look(f)
	local step = math.floor(f * 10 + 0.5)
	if step <= 0 then return nil end
	if step >= 10 then return looks.aim end
	local look = flying[step]
	if not look then
		look = compile(settings.aim, step / 10)
		flying[step] = look
	end
	return look
end

-- Aiming gap scales with spread (option aim_gap_spread): the aiming look with the arms at the edge of
-- the weapon's cone on screen, each gap in whole pixels made once.
local spread_on = obsidian.settings.get("aim_gap_spread") ~= false and hide.aim
-- Laser spin (option laser_spin): the crosshair turns while a laser weapon of this player fires.
local spin_on = option("laser_spin", true) ~= false and crosshair
local game_api = nil
if spread_on or spin_on then
	local ok, mod = pcall(obsidian.import, API_ID)
	if ok and type(mod) == "table" and type(mod.game) == "table" and type(mod.game.master) == "function" then game_api = mod end
end
local spread_looks = {}

-- The Helldiver whose crosshair is drawn: the one of a view of split screen, or this player's.
local function shooter(unit)
	if unit ~= nil then return unit end
	local ok, player = pcall(game_api.game.my_unit)
	return ok and player or nil
end

local function spread_now(unit)
	if not game_api then return 0 end
	local player = shooter(unit)
	if player == nil then return 0 end
	local ok_i, inventory = pcall(game_api.game.master, player, "inventory")
	local weapon = ok_i and type(inventory) == "table" and inventory.current_weapon or nil
	if weapon == nil then return 0 end
	local ok_f, firearm = pcall(game_api.game.master, weapon, "firearm")
	if not ok_f then return 0 end
	return shapes.spread_angle(firearm)
end

-- Pixels a tangent of 1 spans at the aim point, set each frame (nil when unknown). In third person the
-- camera sits behind the weapon, so an angle at the weapon is about the same angle at the camera: half
-- the window height over the tangent of half the field of view. In the top-down view a shot's sideways
-- miss grows with the distance, and the screen keeps distances about as they are near the Helldiver, so
-- it is the pixels from the Helldiver to the cursor.
local per_tan = nil

local function third_per_tan(spot)
	if spot.camera and type(spot.height) == "number" then
		local angle = rawget(_G, "Camera").vertical_fov(spot.camera)
		if type(angle) ~= "number" or angle <= 0 then return nil end
		return (spot.height / 2) / math.tan(angle / 2)
	end
	local cm, C = rawget(_G, "CameraManager"), rawget(_G, "Camera")
	if type(cm) ~= "table" or not cm.viewport or type(C) ~= "table" then return nil end
	local fov = C.vertical_fov(cm.viewport:get_camera())
	local _, h = cm.viewport:window()
	if type(fov) ~= "number" or fov <= 0 or type(h) ~= "number" then return nil end
	return (h / 2) / math.tan(fov / 2)
end

local function top_per_tan(x, y)
	local cm, U, V3 = rawget(_G, "CameraManager"), rawget(_G, "Unit"), rawget(_G, "Vector3")
	if not (game_api and type(cm) == "table" and cm.viewport and U and V3) then return nil end
	local player = game_api.game.my_unit()
	if player == nil then return nil end
	local at = cm.viewport:world_to_screen(U.world_position(player, 0) + V3(0, 0, 1))
	if not at then return nil end
	local dx, dy = x - at.x, y - at.y
	return math.sqrt(dx * dx + dy * dy)
end

local function measure(spot, x, y)
	if not spread_on then return end
	local ok, value
	if spot then ok, value = pcall(third_per_tan, spot) else ok, value = pcall(top_per_tan, x, y) end
	per_tan = ok and value or nil
end

-- Whether this player's weapon in hand is a laser (a beam weapon) and fires now: firing_auto while the
-- trigger is held, firing_single for a single shot (beamweapon_component.lua command_master).
local function laser_firing(unit)
	if not game_api then return false end
	local player = shooter(unit)
	if player == nil then return false end
	local ok_i, inventory = pcall(game_api.game.master, player, "inventory")
	local weapon = ok_i and type(inventory) == "table" and inventory.current_weapon or nil
	if weapon == nil then return false end
	local ok_b, beam = pcall(game_api.game.master, weapon, "beamweapon")
	return ok_b and type(beam) == "table" and (beam.firing_auto == true or beam.firing_single == true)
end

-- What each view keeps between frames: view 1 is the whole screen, or the first view of split screen.
-- blend runs from 0 (idle) to 1 (aiming) while a crosshair is up, and is nil while none is. spin is the
-- laser spin. hit_at and kill_at are the clock at the last hit and the last kill.
local views = {}
local function view_at(k)
	local v = views[k]
	if not v then
		v = { spin = spin.new(spin.square_for(settings.idle.shape, settings.aim.shape)) }
		views[k] = v
	end
	return v
end

-- The aiming look for the spread now: the plain one at none.
local function spread_look(base, unit)
	if not spread_on or not base.spreads then return base end
	local s, factor = settings.aim, base.factor
	local extra = shapes.spread_extra(spread_now(unit), per_tan, s.gap or 0, (s.scale or 1) * factor)
	if extra <= 0 then return base end
	local sized = spread_looks[factor]
	if not sized then
		sized = {}
		spread_looks[factor] = sized
	end
	local look = sized[extra]
	if not look then
		look = compile(shapes.with_gap(settings.aim, extra), factor)
		sized[extra] = look
	end
	return look
end

local kit = ui.canvas("crosshair", { layer = LAYER })

-- Draws a look with the aim point on pixel (x, y), from the bottom left. alpha fades all of it.
-- angle: degrees the look turns about the aim point (the laser spin); rects become polygons then.
local function draw(look, x, y, alpha, angle)
	if not look or #look == 0 then return end
	x, y = math.floor(x), math.floor(y)
	if alpha then kit:opacity(alpha) end
	local c, s, cx, cy = nil, nil, nil, nil
	if angle and angle % 360 ~= 0 then
		local r = math.rad(angle)
		c, s = math.cos(r), math.sin(r)
		cx, cy = x + (look.centre or 0.5), y + (look.centre or 0.5)
	end
	for li = 1, #look do
		local layer = look[li]
		kit:layer(layer.z)
		local color, items = layer.color, layer.items
		for i = 1, #items do
			local it = items[i]
			if it.kind == "rect" and not c then
				kit:rect(x + it.x, y + it.y, it.w, it.h, color)
			elseif it.kind == "rect" then
				local x0, y0 = x + it.x, y + it.y
				local corners = it.corners or {}
				it.corners = corners
				corners[1], corners[2], corners[3], corners[4] = x0, y0, x0 + it.w, y0
				corners[5], corners[6], corners[7], corners[8] = x0 + it.w, y0 + it.h, x0, y0 + it.h
				it.turned = spin.turn(corners, cx, cy, c, s, it.turned or {})
				kit:poly(it.turned, color)
			else
				local pts, buf = it.pts, it.buf
				for j = 1, #pts, 2 do
					buf[j], buf[j + 1] = x + pts[j], y + pts[j + 1]
				end
				if c then spin.turn(buf, cx, cy, c, s, buf) end
				kit:poly(buf, color)
			end
		end
	end
	if alpha then kit:opacity(1) end
end

-- The cursor to set in place of `path`, or nil to keep it.
local function covered(path)
	if type(path) ~= "string" or path:sub(1, #GAME) ~= GAME then return nil end
	local base, large = path, ""
	if base:sub(-#LARGE) == LARGE then base, large = base:sub(1, -#LARGE - 1), LARGE end
	local swap
	if base == GAME then
		swap = hide.aim
	elseif base == INACTIVE then
		swap = hide.idle
	elseif base:sub(1, #TRANSITION) == TRANSITION then
		swap = true
	end
	if swap then return HIDDEN .. large end
	return nil
end

-- With both states on "game" the cursors stay as they are, and only the hitmarker draws.
if crosshair then
	obsidian.hook("Window", "set_cursor", function(original, path, ...)
		return original(covered(path) or path, ...)
	end)
end

-- In the game the cursor does not pass the hook above (0.3.0 playtest), and setting the cursor from a
-- frame function crashes the engine (0.3.1). Every cursor CursorManager sets goes through one local
-- function of cursor_manager.lua, (path, large), shared as an upvalue by every CursorManager method. That
-- function is swapped once for one that passes the invisible cursor in place of a covered game cursor,
-- so the engine gets only the calls the game makes itself when it hides the cursor.
local patched_method = nil
local function patch_cursor_manager(cm)
	local method = cm.set_use_large_cursor
	if method == patched_method then return end
	patched_method = method
	local getup, setup = debug and debug.getupvalue, debug and debug.setupvalue
	if type(method) ~= "function" or not (getup and setup) then
		obsidian.log("custom crosshair: no CursorManager cursor function to swap")
		return
	end
	local index, set = nil, nil
	for i = 1, 255 do
		local name, v = getup(method, i)
		if name == nil then break end
		if type(v) == "function" then
			if index then
				obsidian.log("custom crosshair: CursorManager.set_use_large_cursor holds more than one function, the game cursor stays")
				return
			end
			index, set = i, v
		end
	end
	if not index then
		obsidian.log("custom crosshair: CursorManager.set_use_large_cursor holds no function, the game cursor stays")
		return
	end
	setup(method, index, function(path, ...)
		return set(covered(path) or path, ...)
	end)
	obsidian.log("custom crosshair: game cursors swapped inside CursorManager")
end

-- "idle" or "aim" while CursorManager shows a game cursor, nil otherwise (a menu, the map, hidden).
-- During a transition the cursor it is heading for counts.
local function cursor_state(cm)
	if type(cm) ~= "table" or not cm.shown then return nil end
	local want = cm.next_cursor or cm.current_cursor
	if want == GAME then return "aim" end
	if want == INACTIVE then return "idle" end
	return nil
end

local function menu_up(cm)
	return type(cm) == "table" and cm.shown and (cm.next_cursor or cm.current_cursor) == MENU
end

local mouse_axis = nil
local function mouse()
	local m = rawget(_G, "Mouse")
	if type(m) ~= "table" then return nil end
	if not mouse_axis then mouse_axis = m.axis_index("cursor") end
	local at = m.axis(mouse_axis)
	if not at then return nil end
	return at.x, at.y
end

-- The cursor image flying back: caught in Gui.bitmap_uv while the input code runs, drawn in the next
-- frame function.
local flight = { on = false, x = 0, y = 0, f = 0 }
local real_bitmap, cursor_gui = nil, nil
local function catch_bitmap(gui, material, uv0, uv1, pos, size, ...)
	if material == SPRITE and gui == cursor_gui and pos and size then
		flight.on, flight.f = true, size.x / SPRITE_SIZE
		flight.x, flight.y = pos.x + size.x / 2, pos.y + size.y / 2
		return
	end
	return real_bitmap(gui, material, uv0, uv1, pos, size, ...)
end

if hide.aim then
	local unpack = unpack or table.unpack
	local function pack(...) return { n = select("#", ...), ... } end
	obsidian.hook("InputComponent", "update_masters", function(original, self, ...)
		local gui = rawget(_G, "Gui")
		if type(gui) ~= "table" or type(self) ~= "table" or self.cursor_gui == nil then return original(self, ...) end
		real_bitmap, cursor_gui = gui.bitmap_uv, self.cursor_gui
		gui.bitmap_uv = catch_bitmap
		local r = pack(pcall(original, self, ...))
		gui.bitmap_uv = real_bitmap
		if not r[1] then error(r[2], 0) end
		return unpack(r, 2, r.n)
	end)
end

-- Eyes of Liberty: where shots go while it steers the view. `claimed` while this mod draws the
-- crosshair there; with both states on "game" Eyes of Liberty keeps the built-in crosshair, and
-- the hitmarker goes around that one.
local itp, claimed = nil, false
-- The crosshairs to draw: one for each view of split screen (Eyes of Liberty 1.3.0 and later), or the one
-- of this player. nil in the top-down view.
local one_spot = {}
local function third_person()
	if not itp then return nil end
	if type(itp.crosshairs) == "function" then
		local ok, spots = pcall(itp.crosshairs)
		return ok and type(spots) == "table" and spots or nil
	end
	local ok, spot = pcall(itp.crosshair)
	if ok and type(spot) == "table" and type(spot.x) == "number" and type(spot.y) == "number" then
		one_spot[1] = spot
		return one_spot
	end
	return nil
end

local function join_itp()
	if option("third_person", true) == false then return end
	local ok, mod = false, nil
	for _, id in ipairs(ITP_IDS) do
		ok, mod = pcall(obsidian.import, id)
		if ok and type(mod) == "table" then break end
	end
	if not (ok and type(mod) == "table" and type(mod.crosshair) == "function") then return end
	itp = mod
	if not crosshair then
		obsidian.log("custom crosshair: hitmarker around the crosshair of Eyes of Liberty")
		return
	end
	if type(mod.claim_crosshair) == "function" then
		local done, err = pcall(mod.claim_crosshair, MOD_ID, true)
		if not done then obsidian.log("custom crosshair: Eyes of Liberty refused the crosshair: " .. tostring(err)) end
	end
	claimed = true
	obsidian.log("custom crosshair: drawing the crosshair of Eyes of Liberty")
end

if type(obsidian.after_startup) == "function" then
	obsidian.after_startup(join_itp)
else
	join_itp()
end

-- The idle and aiming looks fade into each other over FADE seconds instead of snapping.
local FADE = 0.08
-- The top-down looks: a state left on "game" has an empty one, as the game draws that cursor.
local top_looks = looks

local function frame_time()
	local dt = rawget(_G, "ENGINE_DT")
	if type(dt) ~= "number" or dt <= 0 then return 1 / 60 end
	return math.min(dt, 0.1)
end

-- Moves the blend of view v toward the state shown now, then draws one look, or both while they cross. Answers
-- where the centre sits in the aim pixel, from the look that shows the most. opacity (0 to 1, 1 when
-- left out) fades the whole crosshair: Eyes of Liberty fades it while sprinting.
local function draw_state(v, pick, aiming, x, y, opacity, unit)
	local o = type(opacity) == "number" and math.max(0, math.min(1, opacity)) or 1
	local target = aiming and 1 or 0
	local blend = v.blend
	if blend == nil then
		blend = target
	elseif blend ~= target then
		local step = frame_time() / FADE
		blend = target > blend and math.min(target, blend + step) or math.max(target, blend - step)
	end
	v.blend = blend
	local aim = blend > 0 and spread_look(pick.aim, unit) or pick.aim
	local centre = (blend >= 0.5 and pick.aim or pick.idle).centre
	if o <= 0.01 then return centre end
	local full = o < 1 and o or nil
	local turn = v.spin.angle ~= 0 and v.spin.angle or nil
	if blend >= 1 then
		draw(aim, x, y, full, turn)
	elseif blend <= 0 then
		draw(pick.idle, x, y, full, turn)
	else
		draw(pick.idle, x, y, (1 - blend) * o, turn)
		draw(aim, x, y, blend * o, turn)
	end
	return centre
end

-- The hitmarker: a look for each kind of mark and each place the centre can sit in the aim pixel, and
-- the clock (seconds), which moves only while the hitmarker is on.
local clock = 0

local function compile_mark(kind, c, factor)
	local look = hitmarker.layers(hitmarker.sized(marker, factor), kind, c)
	for _, layer in ipairs(look) do
		layer.color = shapes.rgba(layer.hex, 1)
		layer.z = LAYER + MARK_LAYER[layer.role]
		for _, item in ipairs(layer.items) do item.buf = {} end
	end
	return look
end

-- The looks of the marks at a size (1 for the options' own).
local mark_sizes = {}
local function marks_at(factor)
	factor = type(factor) == "number" and factor > 0 and factor or 1
	local made = mark_sizes[factor]
	if not made then
		made = {}
		for _, kind in ipairs({ "hit", "kill" }) do
			made[kind] = { [0] = compile_mark(kind, 0, factor), [0.5] = compile_mark(kind, 0.5, factor) }
		end
		mark_sizes[factor] = made
	end
	return made
end

-- The mark showing now around the aim point (x, y), with the centre at c in the aim pixel. A kill
-- shows over a hit.
local function draw_marker(v, x, y, c, factor)
	local look, age, kind
	local marks = marks_at(factor)
	local hit_at, kill_at = v.hit_at, v.kill_at
	if kill_at and clock - kill_at < marker.time then
		look, age, kind = marks.kill, clock - kill_at, "kill"
	elseif hit_at and clock - hit_at < marker.time then
		look, age, kind = marks.hit, clock - hit_at, "hit"
	else
		return
	end
	draw(look[c] or look[0.5], x, y, hitmarker.fade(age, marker.time) * hitmarker.opacity(marker, kind))
end

-- The view of the player `owner` is the unit of: a view of split screen, or the first for the main player
-- of this machine. nil for anybody else.
local shown = nil
local function mine(owner)
	if owner == nil then return nil end
	for i = 1, shown and #shown or 0 do
		if shown[i].unit == owner then return view_at(shown[i].view or i) end
	end
	local ok, player = pcall(api.game.my_unit)
	return ok and player ~= nil and owner == player and view_at(1) or nil
end

local function enemy(unit)
	local aux = rawget(_G, "EntityAux")
	if unit == nil or type(aux) ~= "table" then return false end
	local ok, yes = pcall(aux.has_component, unit, "enemy")
	return ok and yes ~= nil and yes ~= false
end

-- Whether `attacker` is a weapon `owner` holds, as Obsidian API tells the slot of a hit.
local SLOTS = { "primary_weapon", "sidearm_weapon", "support_weapon" }
local function held(owner, attacker)
	if attacker == nil then return false end
	local ok, inventory = pcall(api.game.master, owner, "inventory")
	if not ok or type(inventory) ~= "table" then return false end
	for i = 1, #SLOTS do
		if inventory[SLOTS[i]] == attacker then return true end
	end
	return false
end

-- The hitmarker sound (src/sound.lua), with every mark the hitmarker shows.
local player = nil
if marker and marker.sound and marker.sound_volume > 0 then
	local ok, made, why = pcall(function() return obsidian.module("src/sound").new(obsidian.module("src/hitsound"), marker.sound_volume) end)
	if ok and made then player = made else obsidian.log("custom crosshair: no hitmarker sound (" .. tostring(ok and why or made) .. ")") end
end
local function ping()
	if player then pcall(player.play, clock) end
end

if marker then
	marks_at(1)
	local weapons_only = marker.from ~= "all"
	if marker.hits then
		api.combat.on_hit(function(victim, hit)
			local v = type(hit) == "table" and mine(hit.owner_unit)
			if not v then return end
			if weapons_only and hit.slot == nil then return end
			if enemy(victim) then
				v.hit_at = clock
				ping()
			end
		end)
	end
	if marker.kills then
		local ok, why = api.events.on("on_enemy_killed", function(unit, attacker, owner)
			local v = mine(owner)
			if not v then return end
			if weapons_only and not held(owner, attacker) then return end
			v.kill_at = clock
			ping()
		end)
		if ok == false then obsidian.log("custom crosshair: Obsidian API refused the kill event (" .. tostring(why) .. "), so kills show no mark") end
	end
end

local first_person_on = option("first_person", true) ~= false

-- Whether Eyes of Liberty draws the first person view now.
local function first_person()
	if not (itp and type(itp.mode) == "function") then return false end
	local ok, mode = pcall(itp.mode)
	return ok and mode == "first"
end

-- One crosshair in third person, with the hitmarker around it. split: one of several views.
local function draw_spot(v, spot, split, dt)
	if spin_on then spin.step(v.spin, laser_firing(spot.unit), dt) end
	-- Aiming while the aim button, fire or a throw is held, as the game picks the cursor in the
	-- top-down view. Eyes of Liberty before 0.4.2 reports no firing.
	-- Eyes of Liberty 0.6.0 and later fade the crosshair while sprinting.
	-- First person with First person crosshair off: no crosshair at all.
	local fade = spot.fade
	if not first_person_on and first_person() then fade = 0 end
	-- Eyes of Liberty 0.14.0 and later: no crosshair while the Helldiver can't shoot (dead, in the
	-- Hellpod, putting in a stratagem, on the map). Down and carrying still shoot.
	if spot.armed == false then fade = 0 end
	local centre = 0.5
	if claimed then
		measure(spot)
		centre = draw_state(v, third_at(spot.scale), spot.aiming or spot.firing, spot.x, spot.y, fade, spot.unit)
	end
	-- In split screen a menu covers the view of one player only, and the marks there hide with it.
	if marker and not (split and spot.armed == false) then draw_marker(v, spot.x, spot.y, centre, spot.scale) end
end

local function frame()
	local cm = rawget(_G, "CursorManager")
	if crosshair and type(cm) == "table" then patch_cursor_manager(cm) end
	local dt = frame_time()
	local spots = third_person()
	shown = spots
	if spots then
		-- One player with a menu open sees no crosshair; in split screen the others still do.
		local split = spots[1] and spots[1].view ~= nil
		if menu_up(cm) and not split then
			view_at(1).blend = nil
		else
			for i = 1, #spots do draw_spot(view_at(spots[i].view or i), spots[i], split, dt) end
		end
	else
		local v = view_at(1)
		if spin_on then spin.step(v.spin, laser_firing(), dt) end
		local state = cursor_state(cm)
		local x, y = nil, nil
		if state then x, y = mouse() end
		if x then
			measure(nil, x, y)
			local centre = draw_state(v, top_looks, state == "aim", x, y)
			if marker then draw_marker(v, x, y, centre) end
		else
			v.blend = nil
		end
	end
	if flight.on then
		flight.on = false
		if not spots then draw(flying_look(flight.f), flight.x, flight.y, flight.f * flight.f) end
	end
	if marker then clock = clock + dt end
end

local failed = false
obsidian.on_frame(function()
	local ok, err = pcall(frame)
	if not ok and not failed then
		failed = true
		obsidian.log("custom crosshair: " .. tostring(err))
	end
end)

local function marker_text()
	if not marker then return "hitmarker off" end
	local on = marker.hits and marker.kills and "hits and kills" or marker.hits and "hits" or "kills"
	return "hitmarker on " .. on .. " from " .. (marker.from == "all" and "everything" or "weapons in hand")
end

obsidian.log(string.format("custom crosshair %s: idle %s, aiming %s, %s", VERSION, settings.idle.shape, settings.aim.shape, marker_text()))

return export
