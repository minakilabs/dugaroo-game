-- Dugaroo mod (G3). Earns real DUGL on Dingo testnet (and mainnet when live).
-- Ore digs → credit events written to dugaroo_events/ for the payout service.
-- /link <address> → registers payout address.
-- No private keys here; payout happens in a separate service on sm1u-2.

-- Events are written inside the world dir (always writable by the server process).
-- Host path: ~/dugaroo-game/worlds/world/dugaroo_events/
-- Payout service reads from that path via SSH.
local EVENTS_DIR = minetest.get_worldpath() .. "/dugaroo_events"
local RATE_LIMIT_S = 60   -- min seconds between /link uses per player

local stone = minetest.registered_nodes["mcl_core:stone"] and "mcl_core:stone" or "default:stone"

-- Create events directory (minetest.mkdir is available since Luanti 5.3).
minetest.mkdir(EVENTS_DIR)

-- ── Helpers ──────────────────────────────────────────────────────────────────

local function uuid()
  -- 16 random hex bytes as a UUID-ish nonce.
  local t = {}
  for i = 1, 16 do t[i] = string.format("%02x", math.random(0, 255)) end
  return table.concat(t)
end

local function json_escape(s)
  return s:gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('\n', '\\n'):gsub('\r', '\\r')
end

local function write_event(tbl)
  -- Append-only: one file per event named by timestamp+nonce so races produce separate files.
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

-- ── Item and node ────────────────────────────────────────────────────────────

minetest.register_craftitem("dugaroo:duglet", {
  description = "Duglet\nDug up in the Dugaroo world.",
  inventory_image = "dugaroo_duglet.png",
  stack_max = 64,
})

minetest.register_node("dugaroo:duglet_ore", {
  description = "Duglet Ore",
  tiles = {"default_stone.png^dugaroo_ore_overlay.png"},
  is_ground_content = true,
  groups = {pickaxey = 1, building_block = 1, material_stone = 1, cracky = 2, blast_furnace_smeltable = 1},
  drop = "dugaroo:duglet",
  sounds = minetest.registered_nodes[stone] and minetest.registered_nodes[stone].sounds or nil,
  _mcl_hardness = 3,
  _mcl_blast_resistance = 3,
})

minetest.register_ore({
  ore_type       = "scatter",
  ore            = "dugaroo:duglet_ore",
  wherein        = stone,
  clust_scarcity = 14 * 14 * 14,
  clust_num_ores = 3,
  clust_size     = 2,
  y_min          = -31000,
  y_max          = 16,
})

-- ── Ore-dig event ────────────────────────────────────────────────────────────

-- Track claimed positions (this session only; duplicates across restarts handled by payout service).
local claimed_pos = {}

minetest.register_on_dignode(function(pos, oldnode, digger)
  if not digger or oldnode.name ~= "dugaroo:duglet_ore" then return end
  local name = digger:get_player_name()
  if not name or name == "" then return end

  local key = pos.x .. "," .. pos.y .. "," .. pos.z
  if claimed_pos[key] then
    -- Duplicate dig (two clients racing) — silently ignore the second.
    return
  end
  claimed_pos[key] = true

  write_event({
    event   = "ore_mined",
    player  = name,
    block_x = pos.x,
    block_y = pos.y,
    block_z = pos.z,
  })
  minetest.chat_send_player(name,
    minetest.colorize("#F2B632", "+1 Duglet credit logged."))
end)

-- ── /link command ────────────────────────────────────────────────────────────

local link_cooldown = {}  -- player → last link time

minetest.register_chatcommand("link", {
  description = "Link your payout address: /link <SS58_address>",
  params      = "<SS58_address>",
  func = function(name, param)
    local addr = param:match("^%s*(%S+)%s*$")
    if not addr or addr == "" then
      return false, "Usage: /link <SS58_address>"
    end

    -- Rate limit
    local now = os.time()
    if link_cooldown[name] and (now - link_cooldown[name]) < RATE_LIMIT_S then
      return false, "Please wait " .. (RATE_LIMIT_S - (now - link_cooldown[name])) .. "s before linking again."
    end

    -- Basic SS58 format check: 47-48 chars, starts with digit or letter,
    -- only base58 alphabet (no 0, O, I, l).
    if not addr:match("^[123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz]{46,50}$") then
      return false, "Invalid address format. Paste your full SS58 address (46-50 chars, no 0/O/I/l)."
    end

    link_cooldown[name] = now

    write_event({
      event   = "link",
      player  = name,
      address = addr,
    })
    return true, minetest.colorize("#F2B632",
      "Payout address registered. Credits will be sent to: " .. addr)
  end,
})

-- ── Welcome screen ───────────────────────────────────────────────────────────

local function welcome(name)
  local msg = "Welcome to Dugaroo, " .. name .. "!\n\n"
    .. "Dig the outback. Keep what you find.\n"
    .. "Duglet ore is out there, mostly deep underground.\n\n"
    .. "Link your payout address with /link <address>\n"
    .. "to earn real DUGL on the Dingo testnet."
  local fs = "formspec_version[4]size[10,9.6]no_prepend[]bgcolor[#00000080;true]"
    .. "box[0,0;10,9.6;#2B1A12FF]"
    .. "image[2.5,0.2;5,5;dugaroo_logo.png]"
    .. "style_type[textarea;textcolor=#F6E7C8]"
    .. "textarea[0.6,5.4;8.8,2.6;;;" .. minetest.formspec_escape(msg) .. "]"
    .. "style[ok;bgcolor=#F2B632;textcolor=#2B1A12]"
    .. "button_exit[3.5,8.3;3,0.9;ok;Let us dig]"
  minetest.show_formspec(name, "dugaroo:welcome", fs)
end

-- ── Pouch HUD ────────────────────────────────────────────────────────────────

local huds = {}

local function pouch_text(n)
  if n == 1 then return "Pouch: 1 Duglet"
  else return "Pouch: " .. n .. " Duglets" end
end

local function count_duglets(player)
  local n, inv = 0, player:get_inventory()
  for _, st in ipairs(inv:get_list("main") or {}) do
    if st:get_name() == "dugaroo:duglet" then n = n + st:get_count() end
  end
  return n
end

-- ── Admin auto-priv ──────────────────────────────────────────────────────────

local DUGAROO_ADMINS = { poopadoup = true, andrew = true }

minetest.register_on_joinplayer(function(player)
  local name = player:get_player_name()

  -- HUD
  huds[name] = player:hud_add({
    hud_elem_type = "text", type = "text",
    position  = {x = 1, y = 0},
    offset    = {x = -20, y = 40},
    alignment = {x = -1, y = 1},
    text      = pouch_text(0),
    number    = 0xF2B632,
    scale     = {x = 100, y = 20},
  })

  -- Welcome
  minetest.after(1.5, function()
    if minetest.get_player_by_name(name) then welcome(name) end
  end)

  minetest.chat_send_player(name, minetest.colorize("#F2B632",
    "Dugaroo. Find Duglet ore underground. /link <address> to earn DUGL."))

  -- Admin rights
  if DUGAROO_ADMINS[name] then
    local all = {}
    for priv in pairs(minetest.registered_privileges) do all[priv] = true end
    minetest.set_player_privs(name, all)
    minetest.chat_send_player(name, minetest.colorize("#F2B632",
      "Admin rights on. /duglet_test for a quick test item."))
  end
end)

minetest.register_on_leaveplayer(function(player) huds[player:get_player_name()] = nil end)

-- ── HUD update loop ──────────────────────────────────────────────────────────

local t = 0
minetest.register_globalstep(function(dtime)
  t = t + dtime; if t < 1 then return end; t = 0
  for _, player in ipairs(minetest.get_connected_players()) do
    local id = huds[player:get_player_name()]
    if id then
      player:hud_change(id, "text", pouch_text(count_duglets(player)))
    end
  end
end)

-- ── Admin test command ───────────────────────────────────────────────────────

minetest.register_chatcommand("duglet_test", {
  description = "Give yourself a Duglet ore block and a Duglet item (admin only)",
  privs       = {give = true},
  func        = function(name)
    local p = minetest.get_player_by_name(name); if not p then return false end
    local inv = p:get_inventory()
    inv:add_item("main", "dugaroo:duglet_ore")
    inv:add_item("main", "dugaroo:duglet")
    return true, "Gave 1 Duglet ore + 1 Duglet."
  end,
})

minetest.log("action", "[dugaroo] mod loaded")

-- ── Credits screen ────────────────────────────────────────────────────────────
minetest.register_chatcommand('credits', {
  description = 'Show Dugaroo credits',
  func = function(name)
    local credits = table.concat({
      '=== Dugaroo ===',
      'A MinakiLabs LLC game.',
      'Built on VoxeLibre (GPL-3.0) and Luanti (LGPL-2.1+).',
      'VoxeLibre by Lizzy Fleckenstein, Wuzzy, davedevils and contributors.',
      'Luanti by Perttu Ahola and contributors.',
      'Textures: Pixel Perfection by XSSheep (CC BY-SA 4.0).',
      'Full credits: https://github.com/minakilabs/dugaroo-game',
    }, '\n')
    minetest.chat_send_player(name, credits)
    return true
  end,
})
