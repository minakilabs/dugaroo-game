-- Dugaroo mod (G4). Earns real DUGL on Dingo testnet (and mainnet when live).
-- Ore digs → credit events written to dugaroo_events/ for the payout service.
-- /link <address> → registers payout address.
-- /shop            → get a time-limited link to the cosmetic store.
-- /refresh         → re-fetch entitlements from the store immediately.
-- Cosmetic entitlements are fetched from the store API (dugaroo-store on sm1u-2).
-- No private keys here; payout happens in a separate service on sm1u-2.

-- Events are written inside the world dir (always writable by the server process).
-- Host path: ~/dugaroo-game/worlds/world/dugaroo_events/
-- Payout service reads from that path via SSH.
local EVENTS_DIR = minetest.get_worldpath() .. "/dugaroo_events"
local RATE_LIMIT_S = 60   -- min seconds between /link uses per player

-- ── Store API config ──────────────────────────────────────────────────────────
-- Store service runs on sm1u-2 (172.168.1.219:18430) on the same LAN.
-- Requests come from the game container (172.168.1.225) which can reach sm1u-2.
local STORE_API = "http://172.168.1.219:18430"
local ENTITLEMENT_POLL_S = 60   -- seconds between automatic entitlement refreshes

-- ── HTTP API (optional — requires secure.http_mods = dugaroo in minetest.conf) ──
-- If the HTTP API is not available (e.g. not listed in secure.http_mods),
-- /shop falls back to showing a static URL and /refresh shows a note.
local http = minetest.request_http_api()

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

-- ── Entitlement state ─────────────────────────────────────────────────────────

-- entitlements[player] = {name_gold=true, cape_duglet_finder=true, supporter=true,
--                          extra_home_slot=2, ...}
-- nil entry = not yet fetched, {} = fetched and owns nothing.
local entitlements = {}
local ent_last_fetch = {}   -- player → timestamp of last successful fetch

-- Parse the JSON entitlement response from the store.
-- Returns table or nil on parse error.
local function parse_entitlements(json_str)
  if not json_str or json_str == "" then return nil end
  -- minetest.parse_json is available in Luanti 5.1+
  local ok, data = pcall(minetest.parse_json, json_str)
  if not ok or type(data) ~= "table" then return nil end
  return data.entitlements  -- {item_id: true|count}
end

-- Apply cosmetic entitlements to a live player object.
local function apply_entitlements(player, ents)
  local name = player:get_player_name()
  if not name or name == "" then return end
  ents = ents or {}

  -- Name colour: last active name_color wins (gold > ruby > sapphire > emerald > default white)
  local color_priority = {
    name_gold      = {hex = "#F2B632", pri = 4},
    name_ruby      = {hex = "#C0392B", pri = 3},
    name_sapphire  = {hex = "#2980B9", pri = 2},
    name_emerald   = {hex = "#27AE60", pri = 1},
  }
  local best_color, best_pri = nil, 0
  for item_id, cp in pairs(color_priority) do
    if ents[item_id] and cp.pri > best_pri then
      best_color = cp.hex
      best_pri   = cp.pri
    end
  end

  -- Supporter rank overrides name colour with gold
  if ents["supporter"] then
    best_color = "#F2B632"
  end

  if best_color then
    player:set_nametag_attributes({
      color = {r = tonumber(best_color:sub(2,3), 16) or 255,
               g = tonumber(best_color:sub(4,5), 16) or 255,
               b = tonumber(best_color:sub(6,7), 16) or 255,
               a = 255},
    })
  else
    -- Reset to default white
    player:set_nametag_attributes({color = {r=255, g=255, b=255, a=255}})
  end
end

-- Fetch entitlements for one player from the store API (async via HTTP API).
-- callback(ents_table_or_nil)
local function fetch_entitlements(player_name, callback)
  if not http then
    callback(nil)
    return
  end
  http.fetch({
    url     = STORE_API .. "/entitlements/" .. player_name,
    timeout = 5,
    method  = "GET",
  }, function(res)
    if res.succeeded and res.code == 200 then
      local ents = parse_entitlements(res.data)
      callback(ents)
    else
      minetest.log("warning", "[dugaroo] entitlement fetch failed for " .. player_name
        .. " (code=" .. tostring(res.code) .. ")")
      callback(nil)
    end
  end)
end

-- Fetch the shop URL token for a player (async).
-- callback(url_string_or_nil)
local function fetch_shop_url(player_name, callback)
  if not http then
    callback(nil)
    return
  end
  http.fetch({
    url     = STORE_API .. "/shop-token/" .. player_name,
    timeout = 5,
    method  = "GET",
  }, function(res)
    if res.succeeded and res.code == 200 then
      local ok, data = pcall(minetest.parse_json, res.data)
      if ok and type(data) == "table" and data.url then
        callback(data.url)
      else
        callback(nil)
      end
    else
      callback(nil)
    end
  end)
end

-- ── Item and node ─────────────────────────────────────────────────────────────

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

-- ── Ore-dig event ─────────────────────────────────────────────────────────────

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

-- ── /link command ─────────────────────────────────────────────────────────────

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

-- ── /shop command ─────────────────────────────────────────────────────────────

minetest.register_chatcommand("shop", {
  description = "Open the Dugaroo cosmetic shop in your browser.",
  func = function(name)
    local function show_formspec(url)
      local display_url = url or (STORE_API .. "/shop")
      local msg = "Open this link in your browser to visit the shop:\n\n" .. display_url
        .. "\n\nThe link expires in 10 minutes."
      local fs = "formspec_version[4]size[11,6]no_prepend[]bgcolor[#00000080;true]"
        .. "box[0,0;11,6;#2B1A12FF]"
        .. "style_type[textarea;textcolor=#F6E7C8]"
        .. "textarea[0.5,0.3;10,4.2;;;  " .. minetest.formspec_escape(msg) .. "]"
        .. "style[ok;bgcolor=#F2B632;textcolor=#2B1A12]"
        .. "button_exit[4,5;3,0.8;ok;Close]"
      minetest.show_formspec(name, "dugaroo:shop", fs)
    end

    if http then
      -- Async: get a personalized signed URL from the store API
      fetch_shop_url(name, function(url)
        if url then
          show_formspec(url)
        else
          -- Store unreachable — show static URL with note
          local fallback = STORE_API .. "/shop"
          minetest.chat_send_player(name, minetest.colorize("#F2B632",
            "Shop: " .. fallback .. "  (store API offline; link will not be personalised)"))
        end
      end)
      return true, ""
    else
      -- No HTTP API: show note about enabling it
      minetest.chat_send_player(name, minetest.colorize("#F2B632",
        "Shop URL: " .. STORE_API .. "/shop"))
      minetest.chat_send_player(name, minetest.colorize("#C8A86E",
        "(Tip: add  secure.http_mods = dugaroo  to minetest.conf for personalized links)"))
      return true, ""
    end
  end,
})

-- ── /refresh command ──────────────────────────────────────────────────────────

minetest.register_chatcommand("refresh", {
  description = "Refresh your store entitlements (cosmetics, rank) right now.",
  func = function(name)
    if not http then
      return false, "Store API not configured (secure.http_mods). Ask an admin."
    end
    local player = minetest.get_player_by_name(name)
    if not player then return false, "Not found." end

    fetch_entitlements(name, function(ents)
      if ents then
        entitlements[name] = ents
        ent_last_fetch[name] = os.time()
        apply_entitlements(player, ents)
        minetest.chat_send_player(name, minetest.colorize("#F2B632", "Entitlements refreshed."))
      else
        minetest.chat_send_player(name, minetest.colorize("#C0392B",
          "Could not reach the store right now. Try again in a moment."))
      end
    end)
    return true, ""
  end,
})

-- ── Welcome screen ────────────────────────────────────────────────────────────

local function welcome(name)
  local msg = "Welcome to Dugaroo, " .. name .. "!\n\n"
    .. "Dig the outback. Keep what you find.\n"
    .. "Duglet ore is out there, mostly deep underground.\n\n"
    .. "Link your payout address with /link <address>\n"
    .. "to earn real DUGL on the Dingo testnet.\n\n"
    .. "Type /shop to visit the cosmetic store."
  local fs = "formspec_version[4]size[10,10.4]no_prepend[]bgcolor[#00000080;true]"
    .. "box[0,0;10,10.4;#2B1A12FF]"
    .. "image[2.5,0.2;5,5;dugaroo_logo.png]"
    .. "style_type[textarea;textcolor=#F6E7C8]"
    .. "textarea[0.6,5.4;8.8,3.4;;;" .. minetest.formspec_escape(msg) .. "]"
    .. "style[ok;bgcolor=#F2B632;textcolor=#2B1A12]"
    .. "button_exit[3.5,9.6;3,0.9;ok;Let us dig]"
  minetest.show_formspec(name, "dugaroo:welcome", fs)
end

-- ── Pouch HUD ─────────────────────────────────────────────────────────────────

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

-- ── Admin auto-priv ───────────────────────────────────────────────────────────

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
    "Dugaroo. Find Duglet ore underground. /link <address> to earn DUGL. /shop for cosmetics."))

  -- Admin rights
  if DUGAROO_ADMINS[name] then
    local all = {}
    for priv in pairs(minetest.registered_privileges) do all[priv] = true end
    minetest.set_player_privs(name, all)
    minetest.chat_send_player(name, minetest.colorize("#F2B632",
      "Admin rights on. /duglet_test for a quick test item."))
  end

  -- Fetch entitlements (async; apply immediately after fetch)
  if http then
    fetch_entitlements(name, function(ents)
      if ents and minetest.get_player_by_name(name) then
        entitlements[name] = ents
        ent_last_fetch[name] = os.time()
        apply_entitlements(minetest.get_player_by_name(name), ents)
      end
    end)
  end
end)

minetest.register_on_leaveplayer(function(player)
  local name = player:get_player_name()
  huds[name] = nil
  entitlements[name] = nil
  ent_last_fetch[name] = nil
end)

-- ── Chat intercept: supporter prefix + name colour ────────────────────────────

minetest.register_on_chat_message(function(name, message)
  local ents = entitlements[name] or {}
  local has_supporter = ents["supporter"]
  local has_color = ents["name_gold"] or ents["name_ruby"] or
                    ents["name_sapphire"] or ents["name_emerald"]

  if not has_supporter and not has_color then
    return false  -- default handling
  end

  local color_priority = {
    name_gold      = {hex = "#F2B632", pri = 4},
    name_ruby      = {hex = "#C0392B", pri = 3},
    name_sapphire  = {hex = "#2980B9", pri = 2},
    name_emerald   = {hex = "#27AE60", pri = 1},
  }

  local best_color = "#FFFFFF"
  if has_supporter then
    best_color = "#F2B632"
  else
    local best_pri = 0
    for item_id, cp in pairs(color_priority) do
      if ents[item_id] and cp.pri > best_pri then
        best_color = cp.hex
        best_pri   = cp.pri
      end
    end
  end

  local prefix = has_supporter and minetest.colorize("#F2B632", "[S] ") or ""
  local display = prefix .. minetest.colorize(best_color, "<" .. name .. ">") .. " " .. message
  minetest.chat_send_all(display)
  return true  -- suppress the default message
end)

-- ── HUD + entitlement update loop ─────────────────────────────────────────────

local t_hud = 0
local t_ent = 0

minetest.register_globalstep(function(dtime)
  t_hud = t_hud + dtime
  t_ent = t_ent + dtime

  if t_hud >= 1 then
    t_hud = 0
    for _, player in ipairs(minetest.get_connected_players()) do
      local id = huds[player:get_player_name()]
      if id then
        player:hud_change(id, "text", pouch_text(count_duglets(player)))
      end
    end
  end

  if t_ent >= ENTITLEMENT_POLL_S and http then
    t_ent = 0
    for _, player in ipairs(minetest.get_connected_players()) do
      local name = player:get_player_name()
      local last = ent_last_fetch[name] or 0
      if os.time() - last >= ENTITLEMENT_POLL_S then
        fetch_entitlements(name, function(ents)
          if ents then
            entitlements[name] = ents
            ent_last_fetch[name] = os.time()
            local p = minetest.get_player_by_name(name)
            if p then apply_entitlements(p, ents) end
          end
        end)
      end
    end
  end
end)

-- ── Admin test command ────────────────────────────────────────────────────────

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

minetest.log("action", "[dugaroo] mod loaded (G4 — store entitlements, /shop, /refresh)")
