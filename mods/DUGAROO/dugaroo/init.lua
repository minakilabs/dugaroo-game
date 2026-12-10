-- Dugaroo mod (G5). Earns real DUGL on Dingo testnet (and mainnet when live).
--
-- Chain: Duglet Ore → dig → Nuggets (2-4) → craft 9×3×3 → Bar → 1 DUGL credit
--
-- Honesty: players do NOT mine chain blocks. Real DUGL is mined by GPU/pool.
-- The game wallet is funded from those rewards; this is what pays players.
-- A Lucky Strike event mirrors a real block find but never claims player mined it.
--
-- Events: ore_mined, bar_crafted, link, lucky_strike, pos_sample, player_afk,
--         player_active, player_join → dugaroo_events/ AND antibot HTTP API.

local EVENTS_DIR   = minetest.get_worldpath() .. "/dugaroo_events"
local ANTIBOT_URL  = "http://172.168.1.219:18431"
local RATE_LIMIT_S = 60

-- ── Bootstrap ─────────────────────────────────────────────────────────────────

local stone = minetest.registered_nodes["mcl_core:stone"] and "mcl_core:stone" or "default:stone"
minetest.mkdir(EVENTS_DIR)

-- HTTP API (available because secure.http_mods = dugaroo in minetest.conf).
local http = minetest.request_http_api()
if not http then
  minetest.log("warning", "[dugaroo] HTTP API not available — antibot integration disabled")
end

-- ── Helpers ───────────────────────────────────────────────────────────────────

local function uuid()
  local t = {}
  for i = 1, 16 do t[i] = string.format("%02x", math.random(0, 255)) end
  return table.concat(t)
end

local function json_escape(s)
  return s:gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('\n', '\\n'):gsub('\r', '\\r')
end

local function write_event(tbl)
  local nonce = uuid()
  local ts = os.time()
  local fname = EVENTS_DIR .. "/" .. ts .. "_" .. nonce .. ".json"
  local f = io.open(fname, "w")
  if not f then
    minetest.log("error", "[dugaroo] could not write event to " .. fname)
    return
  end
  local parts = {}
  for k, v in pairs(tbl) do
    if type(v) == "number" then
      parts[#parts+1] = '"' .. k .. '":' .. v
    else
      parts[#parts+1] = '"' .. k .. '":"' .. json_escape(tostring(v)) .. '"'
    end
  end
  parts[#parts+1] = '"nonce":"' .. nonce .. '"'
  parts[#parts+1] = '"time":' .. ts
  f:write("{" .. table.concat(parts, ",") .. "}\n")
  f:close()
end

-- Fire-and-forget POST to antibot (errors ignored — antibot is never on the
-- critical path for the player experience).
local function ab_post(tbl)
  if not http then return end
  local parts = {}
  for k, v in pairs(tbl) do
    if type(v) == "number" then
      parts[#parts+1] = '"' .. k .. '":' .. v
    else
      parts[#parts+1] = '"' .. k .. '":"' .. json_escape(tostring(v)) .. '"'
    end
  end
  local body = "{" .. table.concat(parts, ",") .. "}"
  http.fetch({
    url     = ANTIBOT_URL .. "/event",
    method  = "POST",
    data    = body,
    extra_headers = {"Content-Type: application/json"},
    timeout = 3,
  }, function() end)   -- discard result
end

-- ── Items ─────────────────────────────────────────────────────────────────────

minetest.register_craftitem("dugaroo:nugget", {
  description = "Duglet Nugget\n\nFound in Duglet ore underground.\nCraft 9 in a 3x3 grid to make a Duglet Bar.",
  inventory_image = "mcl_core_gold_nugget.png^[colorize:#C87020:120",
  stack_max = 64,
})

minetest.register_craftitem("dugaroo:bar", {
  description = "Duglet Bar\n\nMade from 9 Duglet Nuggets.\n"
    .. "One bar = one DUGL credit in your payout queue.\n"
    .. "Credits are funded from real Duglet (DUGL) mining rewards —\n"
    .. "you dig in-game, the coin is mined on the network.\n"
    .. "Use /link <address> to register your payout address.",
  inventory_image = "default_gold_ingot.png^[colorize:#C87020:120",
  stack_max = 64,
})

-- Legacy item kept so existing stacks stay valid.
minetest.register_craftitem("dugaroo:duglet", {
  description = "Duglet (legacy — craft 9 into a Duglet Bar)",
  inventory_image = "dugaroo_duglet.png",
  stack_max = 64,
})

-- 9 old Duglets → 1 Bar (migration path).
minetest.register_craft({
  output = "dugaroo:bar",
  recipe = {
    {"dugaroo:duglet", "dugaroo:duglet", "dugaroo:duglet"},
    {"dugaroo:duglet", "dugaroo:duglet", "dugaroo:duglet"},
    {"dugaroo:duglet", "dugaroo:duglet", "dugaroo:duglet"},
  }
})

-- ── Ore ───────────────────────────────────────────────────────────────────────

minetest.register_node("dugaroo:duglet_ore", {
  description = "Duglet Ore\n\nMine it for Duglet Nuggets.",
  tiles = {"default_stone.png^dugaroo_ore_overlay.png"},
  is_ground_content = true,
  groups = {pickaxey = 1, building_block = 1, material_stone = 1, cracky = 2},
  drop = "",   -- on_dignode gives nuggets; prevent ore block from dropping itself
  sounds = minetest.registered_nodes[stone] and minetest.registered_nodes[stone].sounds or nil,
  _mcl_hardness = 3,
  _mcl_blast_resistance = 3,
})

-- Shallow tier: accessible to new players
minetest.register_ore({
  ore_type       = "scatter",
  ore            = "dugaroo:duglet_ore",
  wherein        = stone,
  clust_scarcity = 7 * 7 * 7,
  clust_num_ores = 2,
  clust_size     = 2,
  y_min          = -128,
  y_max          = -16,
})

-- Deep tier: rewards miners who go further down
minetest.register_ore({
  ore_type       = "scatter",
  ore            = "dugaroo:duglet_ore",
  wherein        = stone,
  clust_scarcity = 5 * 5 * 5,
  clust_num_ores = 3,
  clust_size     = 2,
  y_min          = -512,
  y_max          = -129,
})

-- ── Crafting: 9 nuggets → 1 bar ──────────────────────────────────────────────

minetest.register_craft({
  output = "dugaroo:bar",
  recipe = {
    {"dugaroo:nugget", "dugaroo:nugget", "dugaroo:nugget"},
    {"dugaroo:nugget", "dugaroo:nugget", "dugaroo:nugget"},
    {"dugaroo:nugget", "dugaroo:nugget", "dugaroo:nugget"},
  }
})

-- ── Ore-dig: antibot challenge-first, then credit ─────────────────────────────
--
-- Flow:
--   1. Player digs ore.
--   2. If antibot is available: async GET /check/<player>.
--      - challenge_pending=true  → show challenge formspec; hold event.
--      - challenge_pending=false → give nuggets + write event immediately.
--      - HTTP error/timeout      → fail open (give nuggets, write event).
--   3. If antibot unavailable: give nuggets + write event immediately.
--
-- "pending_digs" accumulates at most a few hundred ms until the LAN roundtrip
-- returns. The player sees a very brief delay, which is acceptable.

local claimed_pos = {}
local pending_digs = {}  -- name → list of {n=nuggets, event_tbl}

local function do_credit(name, n, event_tbl)
  local player = minetest.get_player_by_name(name)
  if player then
    local inv = player:get_inventory()
    for _ = 1, n do inv:add_item("main", "dugaroo:nugget") end
    minetest.chat_send_player(name,
      minetest.colorize("#F2B632",
        "+" .. n .. " Duglet Nugget" .. (n > 1 and "s" or "") .. ". Craft 9 into a Duglet Bar."))
  end
  write_event(event_tbl)
end

minetest.register_on_dignode(function(pos, oldnode, digger)
  if not digger or oldnode.name ~= "dugaroo:duglet_ore" then return end
  local name = digger:get_player_name()
  if not name or name == "" then return end

  local key = pos.x .. "," .. pos.y .. "," .. pos.z
  if claimed_pos[key] then return end
  claimed_pos[key] = true

  local n = math.random(2, 4)
  local event_tbl = {
    event   = "ore_mined",
    player  = name,
    block_x = pos.x,
    block_y = pos.y,
    block_z = pos.z,
    nuggets = n,
  }

  if not http then
    do_credit(name, n, event_tbl)
    return
  end

  -- Async antibot check.
  http.fetch({
    url     = ANTIBOT_URL .. "/check/" .. minetest.urlencode(name),
    timeout = 2,
  }, function(res)
    if res.code == 200 then
      -- Parse challenge_pending out of the JSON without a full JSON parser.
      local cp = res.data:match('"challenge_pending"%s*:%s*(true)')
      if cp then
        -- Hold credit; antibot will show a challenge and clear the flag
        -- when the player passes. We log a "held" event so payout service
        -- knows not to pay until cleared.
        event_tbl.held = 1
        write_event(event_tbl)
        minetest.chat_send_player(name,
          minetest.colorize("#FF4444",
            "Verification needed before this ore counts. Check your screen."))
        ab_post({event="ore_held", player=name, x=pos.x, y=pos.y, z=pos.z})
        return
      end
    end
    -- HTTP error, non-200, or no challenge: fail open.
    do_credit(name, n, event_tbl)
  end)
end)

-- ── Bar-craft event ───────────────────────────────────────────────────────────

minetest.register_on_craft(function(itemstack, player, old_craft_grid, craft_inv)
  if not player then return end
  if itemstack:get_name() ~= "dugaroo:bar" then return end
  local name = player:get_player_name()
  local n = itemstack:get_count()
  write_event({event = "bar_crafted", player = name, bars = n})
  ab_post({event = "bar_crafted", player = name, bars = n})
  minetest.chat_send_player(name,
    minetest.colorize("#F2B632",
      "+" .. n .. " Duglet Bar" .. (n > 1 and "s" or "") .. " added to your payout queue."))
end)

-- ── /link command ─────────────────────────────────────────────────────────────

local link_cooldown = {}

minetest.register_chatcommand("link", {
  description = "Link your payout address: /link <SS58_address>",
  params      = "<SS58_address>",
  func = function(name, param)
    local addr = param:match("^%s*(%S+)%s*$")
    if not addr or addr == "" then
      return false, "Usage: /link <SS58_address>"
    end
    local now = os.time()
    if link_cooldown[name] and (now - link_cooldown[name]) < RATE_LIMIT_S then
      return false, "Please wait " .. (RATE_LIMIT_S - (now - link_cooldown[name])) .. "s before linking again."
    end
    if not addr:match("^[123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz]{46,50}$") then
      return false, "Invalid SS58 address (46-50 chars, no 0/O/I/l)."
    end
    link_cooldown[name] = now
    local ev = {event = "link", player = name, address = addr}
    write_event(ev)
    ab_post(ev)
    return true, minetest.colorize("#F2B632",
      "Payout address registered. Credits will be sent to: " .. addr)
  end,
})

-- ── Welcome screen ────────────────────────────────────────────────────────────

local function welcome(name)
  local msg = "Welcome to Dugaroo, " .. name .. "!\n\n"
    .. "Dig the outback. Keep what you find.\n"
    .. "Find Duglet ore underground — mine it for Duglet Nuggets.\n"
    .. "Craft 9 Nuggets in a 3x3 grid to make a Duglet Bar.\n"
    .. "One bar = one DUGL credit.\n\n"
    .. "Press I to open your inventory.\n"
    .. "Use /link <address> to register your payout address."
  local fs = "formspec_version[4]size[10,11]no_prepend[]bgcolor[#00000080;true]"
    .. "box[0,0;10,11;#2B1A12FF]"
    .. "image[2.5,0.2;5,5;dugaroo_logo.png]"
    .. "style_type[textarea;textcolor=#F6E7C8]"
    .. "textarea[0.6,5.4;8.8,3.8;;;" .. minetest.formspec_escape(msg) .. "]"
    .. "style[ok;bgcolor=#F2B632;textcolor=#2B1A12]"
    .. "button_exit[3.5,9.8;3,0.9;ok;Let us dig]"
  minetest.show_formspec(name, "dugaroo:welcome", fs)
end

-- ── Pouch HUD ─────────────────────────────────────────────────────────────────

local huds = {}

local function pouch_text(nuggets, bars)
  local parts = {}
  if nuggets > 0 then parts[#parts+1] = nuggets .. " Nugget" .. (nuggets ~= 1 and "s" or "") end
  if bars    > 0 then parts[#parts+1] = bars    .. " Bar"    .. (bars    ~= 1 and "s" or "") end
  if #parts == 0 then return "Pouch: empty" end
  return "Pouch: " .. table.concat(parts, " | ")
end

local function count_items(player)
  local nuggets, bars = 0, 0
  for _, st in ipairs(player:get_inventory():get_list("main") or {}) do
    local nm = st:get_name()
    if nm == "dugaroo:nugget" then nuggets = nuggets + st:get_count()
    elseif nm == "dugaroo:bar" then bars = bars + st:get_count() end
  end
  return nuggets, bars
end

-- ── AFK tracking ──────────────────────────────────────────────────────────────

local last_pos  = {}   -- name → {x, y, z, t}  (last seen pos + time)
local afk_state = {}   -- name → bool

local AFK_SECS = 30    -- seconds still before marking AFK

local function check_afk(player, now)
  local name = player:get_player_name()
  local pos  = player:get_pos()
  if not last_pos[name] then
    last_pos[name] = {x=pos.x, y=pos.y, z=pos.z, t=now}
    return
  end
  local lp = last_pos[name]
  local moved = math.abs(pos.x-lp.x) > 0.5 or math.abs(pos.y-lp.y) > 0.5 or math.abs(pos.z-lp.z) > 0.5
  if moved then
    last_pos[name] = {x=pos.x, y=pos.y, z=pos.z, t=now}
    if afk_state[name] then
      afk_state[name] = false
      ab_post({event="player_active", player=name, t=now})
    end
  elseif not afk_state[name] and (now - lp.t) >= AFK_SECS then
    afk_state[name] = true
    ab_post({event="player_afk", player=name, t=now})
  end
end

-- ── Admin auto-priv ───────────────────────────────────────────────────────────

local DUGAROO_ADMINS = { poopadoup = true, andrew = true }

local ADMIN_PRIVS = {
  interact=true, shout=true, give=true, teleport=true, settime=true,
  fly=true, fast=true, noclip=true, debug=true, ban=true, kick=true,
  server=true, privs=true,
}

-- ── Starter kit ───────────────────────────────────────────────────────────────

local function give_starter_kit(player)
  local inv = player:get_inventory()
  for _, st in ipairs(inv:get_list("main") or {}) do
    if not st:is_empty() then return end  -- not a new player
  end
  inv:add_item("main", "mcl_tools:pick_wood")
  inv:add_item("main", "mcl_torches:torch 8")
  inv:add_item("main", "mcl_core:bread 4")
  minetest.chat_send_player(player:get_player_name(),
    minetest.colorize("#F2B632",
      "Starter kit: wooden pickaxe, 8 torches, 4 bread. Dig deep for Duglet ore!"))
end

minetest.register_on_newplayer(function(player) give_starter_kit(player) end)

-- ── Join ──────────────────────────────────────────────────────────────────────

minetest.register_on_joinplayer(function(player, last_login)
  local name = player:get_player_name()

  huds[name] = player:hud_add({
    hud_elem_type = "text", type = "text",
    position  = {x=1, y=0},
    offset    = {x=-20, y=40},
    alignment = {x=-1, y=1},
    text      = pouch_text(0, 0),
    number    = 0xF2B632,
    scale     = {x=100, y=20},
  })

  minetest.after(0.5, function()
    if minetest.get_player_by_name(name) then welcome(name) end
  end)

  minetest.chat_send_player(name, minetest.colorize("#F2B632",
    "Dugaroo. Mine Duglet ore → craft 9 Nuggets into a Bar → earn DUGL. "
    .. "Press I for inventory. /link <address> to register."))

  if DUGAROO_ADMINS[name] then
    minetest.set_player_privs(name, ADMIN_PRIVS)
    minetest.chat_send_player(name, minetest.colorize("#F2B632",
      "Admin on. /duglet_test for items. /lucky_strike to spawn a vein."))
  end

  -- Tell antibot about the join
  local info = minetest.get_player_information(name) or {}
  ab_post({
    event      = "player_join",
    player     = name,
    address    = info.address or "unknown",
    version    = tostring(info.version_string or ""),
    first_join = last_login == nil and 1 or 0,
  })
end)

minetest.register_on_leaveplayer(function(player)
  local name = player:get_player_name()
  huds[name]      = nil
  last_pos[name]  = nil
  afk_state[name] = nil
end)

-- ── Global step: HUD + antibot telemetry ─────────────────────────────────────

local hud_t  = 0   -- HUD refresh every 2 s
local ab_t   = 0   -- antibot pos sample + AFK check every 8 s

minetest.register_globalstep(function(dtime)
  hud_t = hud_t + dtime
  ab_t  = ab_t  + dtime

  local do_hud = hud_t >= 2
  local do_ab  = ab_t  >= 8

  if not (do_hud or do_ab) then return end
  if do_hud then hud_t = 0 end
  if do_ab  then ab_t  = 0 end

  local now = os.time()
  for _, player in ipairs(minetest.get_connected_players()) do
    local name = player:get_player_name()

    if do_hud then
      local id = huds[name]
      if id then
        local n, b = count_items(player)
        player:hud_change(id, "text", pouch_text(n, b))
      end
    end

    if do_ab then
      check_afk(player, now)
      if http then
        local pos = player:get_pos()
        ab_post({
          event  = "pos_sample",
          player = name,
          x      = math.floor(pos.x),
          y      = math.floor(pos.y),
          z      = math.floor(pos.z),
          t      = now,
        })
      end
    end
  end
end)

-- ── Admin commands ────────────────────────────────────────────────────────────

minetest.register_chatcommand("duglet_test", {
  description = "Give yourself test Duglet items (admin)",
  privs       = {give = true},
  func = function(name)
    local p = minetest.get_player_by_name(name); if not p then return false end
    local inv = p:get_inventory()
    inv:add_item("main", "dugaroo:duglet_ore 9")
    inv:add_item("main", "dugaroo:nugget 27")
    inv:add_item("main", "dugaroo:bar 3")
    return true, "Gave 9 ore, 27 nuggets, 3 bars."
  end,
})

minetest.register_chatcommand("lucky_strike", {
  description = "Spawn a Duglet vein near a player. /lucky_strike [player] [block_number]",
  privs       = {server = true},
  func = function(caller, params)
    local target_name, block_num = params:match("^(%S*)%s*(%d*)$")
    local target
    if target_name and target_name ~= "" then
      target = minetest.get_player_by_name(target_name)
      if not target then return false, "Player not found: " .. target_name end
    else
      local players = minetest.get_connected_players()
      if #players == 0 then return false, "No players online." end
      target = players[math.random(#players)]
    end

    local pos  = target:get_pos()
    local base = {x=math.floor(pos.x), y=math.floor(pos.y)-32, z=math.floor(pos.z)}
    local placed = 0
    for _ = 1, 24 do
      local p = {
        x = base.x + math.random(-4, 4),
        y = base.y + math.random(-3, 3),
        z = base.z + math.random(-4, 4),
      }
      if minetest.get_node(p).name == stone then
        minetest.set_node(p, {name = "dugaroo:duglet_ore"})
        placed = placed + 1
        if placed >= 12 then break end
      end
    end

    local suffix = (block_num and block_num ~= "") and (" (network found block #"..block_num..")") or ""
    minetest.chat_send_all(minetest.colorize("#F2B632",
      "⛏ Lucky Strike! A rich Duglet vein appeared underground near "
      .. target:get_player_name() .. "!" .. suffix
      .. " Duglets come from real DUGL mining rewards — keep digging!"))
    write_event({event="lucky_strike", near=target:get_player_name(), placed=placed, block=block_num or ""})
    ab_post({event="lucky_strike", near=target:get_player_name(), placed=placed})
    return true, "Placed "..placed.." ore nodes near "..target:get_player_name().."."
  end,
})

minetest.log("action", "[dugaroo] mod loaded (G5: antibot integration)")
