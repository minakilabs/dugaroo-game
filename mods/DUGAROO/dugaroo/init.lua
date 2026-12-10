-- Dugaroo mod (G8). Earns real DUGL on Dingo testnet (and mainnet when live).
--
-- Chain: Duglet Ore → dig → 1 Duglet credited to server-side Pouch immediately.
--        No nuggets. No smelting. No items.
--
-- G8 changes from G7:
--   • Simplified to 1 ore block = 1 Duglet, straight to pouch. Andrew: "you find
--     1 block = 1 duglet, no smelting." on_dignode now calls pouch_add(1) directly.
--   • Nugget and bar items/recipes removed. Items kept registered (legacy stacks stay
--     visible) but moved to _old section; no recipes; no on_craft interceptor.
--   • Legacy conversion on join: nuggets ÷ 9 (floor) + bars → Duglets, logged.
--   • Non-placeable ore: on_place returns itemstack unchanged + player message.
--   • Rich vein tier (3rd ore registration): very rare deep cluster, 5-8 ore.
--   • /dig_test command for local testing (admin: places ore near you, dig it).
--
-- ── Ore rarity + payout math (documented per Andrew's order) ──────────────────
--   Shallow  (y -16  to -128): scarcity 7³=343  → ~0.0058 ore/m³, 2 ore/cluster
--   Standard (y -129 to -512): scarcity 5³=125  → ~0.024  ore/m³, 3 ore/cluster
--   Rich vein(y -200 to -400): scarcity 60³=216k→ ~0.000005 ore/m³, 5-8 ore/cluster
--
--   Practical yield (stone-tunneling player, ~25 blocks/min):
--     Shallow:   25 × 0.0058 × 2 ≈  0.3 Duglets/min ≈  18/hr
--     Standard:  25 × 0.024  × 3 ≈  1.8 Duglets/min ≈ 108/hr  (not all reachable)
--     Blended active miner estimate: ~30-50 Duglets/hr worst-case
--     Payout service enforces its own daily cap per player (dugaroo ledger).
--   Rich veins: ~1 per 216,000 m³ — roughly 1 per large mine, 5-8 Duglets each.
--   Lucky Strike: admin-triggered, mirrors real chain block find, no supply impact
--   beyond the server's treasury.

local EVENTS_DIR   = minetest.get_worldpath() .. "/dugaroo_events"
local ANTIBOT_URL  = "http://172.168.1.219:18431"
local RATE_LIMIT_S = 60

-- ── Bootstrap ─────────────────────────────────────────────────────────────────

local stone = minetest.registered_nodes["mcl_core:stone"] and "mcl_core:stone" or "default:stone"
minetest.mkdir(EVENTS_DIR)

local http = minetest.request_http_api()
if not http then
  minetest.log("warning", "[dugaroo] HTTP API not available — antibot integration disabled")
end

local mod_store = minetest.get_mod_storage()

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
  }, function() end)
end

-- ── Server-side Duglet Pouch ──────────────────────────────────────────────────

local function pouch_get(name)
  return tonumber(mod_store:get_string("pouch_" .. name)) or 0
end

local function pouch_set(name, amount)
  mod_store:set_string("pouch_" .. name, tostring(math.max(0, math.floor(amount))))
end

local function pouch_add(name, amount, reason)
  local old = pouch_get(name)
  local new = old + math.floor(amount)
  pouch_set(name, new)
  write_event({event="pouch_add", player=name, amount=amount, reason=reason or "", balance=new})
  return new
end

local function pouch_deduct(name, amount, reason)
  local old = pouch_get(name)
  if old < amount then return false end
  local new = old - math.floor(amount)
  pouch_set(name, new)
  write_event({event="pouch_deduct", player=name, amount=amount, reason=reason or "", balance=new})
  return true
end

-- ── Account-bound item registry (for STORE) ───────────────────────────────────

dugaroo = dugaroo or {}
local account_bound = {}

function dugaroo.register_account_bound(itemname)
  account_bound[itemname] = true
  minetest.log("action", "[dugaroo] account-bound registered: " .. itemname)
end

local function is_account_bound(itemname)
  return account_bound[itemname] == true
end

-- ── Ore node ─────────────────────────────────────────────────────────────────

minetest.register_node("dugaroo:duglet_ore", {
  description = "Duglet Ore\n\nMine it — each ore adds 1 Duglet to your pouch.",
  tiles = {"default_stone.png^dugaroo_ore_overlay.png"},
  is_ground_content = true,
  groups = {
    pickaxey = 1, building_block = 1, material_stone = 1, cracky = 2,
    not_in_creative_inventory = 1,  -- never appears in creative menu
  },
  drop = "",   -- no item drop; on_dignode credits pouch
  sounds = minetest.registered_nodes[stone] and minetest.registered_nodes[stone].sounds or nil,
  _mcl_hardness = 3,
  _mcl_blast_resistance = 3,
  _mcl_silk_touch_drop = "",   -- no silk-touch exploit: even with silk touch, no drop

  -- Prevent players from placing this ore (anti-farm: can't re-place and re-dig).
  on_place = function(itemstack, placer, pointed_thing)
    if placer and placer:is_player() then
      minetest.chat_send_player(placer:get_player_name(),
        "Duglet ore cannot be placed. It only appears underground naturally.")
    end
    return itemstack   -- return unchanged — item not consumed
  end,
})

-- Ore spawn tiers
minetest.register_ore({   -- shallow: accessible to new players
  ore_type = "scatter", ore = "dugaroo:duglet_ore", wherein = stone,
  clust_scarcity = 7*7*7, clust_num_ores = 2, clust_size = 2,
  y_min = -128, y_max = -16,
})
minetest.register_ore({   -- standard deep tier
  ore_type = "scatter", ore = "dugaroo:duglet_ore", wherein = stone,
  clust_scarcity = 5*5*5, clust_num_ores = 3, clust_size = 2,
  y_min = -512, y_max = -129,
})
minetest.register_ore({   -- rich vein: very rare, deep, 5-8 ore per cluster
  ore_type = "scatter", ore = "dugaroo:duglet_ore", wherein = stone,
  clust_scarcity = 60*60*60, clust_num_ores = 7, clust_size = 4,
  y_min = -400, y_max = -200,
})

-- ── Ore-dig: 1 ore = 1 Duglet, server-side only ───────────────────────────────
--
-- Security:
--   • claimed_pos prevents double-credit if two callbacks fire for same node
--     (Luanti is single-threaded, but belt-and-suspenders)
--   • drop="" and on_place prevent item → re-dig farming
--   • antibot check runs before credit (challenge_pending → hold credit)
--   • event logged with position, so payout service can audit for duplication

local claimed_pos = {}

local function do_ore_credit(name, pos, event_tbl)
  local new_bal = pouch_add(name, 1, "ore_dig")
  minetest.chat_send_player(name, minetest.colorize("#F2B632",
    "+1 Duglet. Pouch: " .. new_bal .. ". (/pouch for details)"))
  -- Play a subtle reward sound (mcl experience orb if available)
  minetest.sound_play("mcl_experience_orb", {pos=pos, gain=0.6, max_hear_distance=5}, true)
  write_event(event_tbl)
  ab_post({event="ore_mined", player=name, x=pos.x, y=pos.y, z=pos.z, balance=new_bal})
end

minetest.register_on_dignode(function(pos, oldnode, digger)
  if not digger or oldnode.name ~= "dugaroo:duglet_ore" then return end
  local name = digger:get_player_name()
  if not name or name == "" then return end

  -- Idempotency: each node position credited at most once per server session
  local key = pos.x .. "," .. pos.y .. "," .. pos.z
  if claimed_pos[key] then return end
  claimed_pos[key] = true

  local event_tbl = {
    event = "ore_mined", player = name,
    block_x = pos.x, block_y = pos.y, block_z = pos.z,
  }

  if not http then
    do_ore_credit(name, pos, event_tbl)
    return
  end

  http.fetch({
    url = ANTIBOT_URL .. "/check/" .. minetest.urlencode(name), timeout = 2,
  }, function(res)
    if res.code == 200 then
      local cp = res.data:match('"challenge_pending"%s*:%s*(true)')
      if cp then
        event_tbl.held = 1
        write_event(event_tbl)
        minetest.chat_send_player(name, minetest.colorize("#FF4444",
          "Verification needed before this ore counts. Check your screen."))
        ab_post({event="ore_held", player=name, x=pos.x, y=pos.y, z=pos.z})
        return
      end
    end
    do_ore_credit(name, pos, event_tbl)
  end)
end)

-- ── Legacy items (kept registered so old stacks display; no longer craftable) ──
--
-- Players who had nuggets or bars will have them converted to Duglets on login
-- (see register_on_joinplayer below). Items are kept registered so the stacks
-- show their texture instead of "Unknown Item" until conversion fires.

minetest.register_craftitem("dugaroo:nugget", {
  description = "Duglet Nugget (legacy — will convert to Duglets on login)",
  inventory_image = "dugaroo_ore_overlay.png",
  groups = {not_in_creative_inventory = 1},
  stack_max = 64,
})

minetest.register_craftitem("dugaroo:bar", {
  description = "Duglet Bar (legacy — will convert to Duglets on login)",
  inventory_image = "dugaroo_duglet.png",
  groups = {not_in_creative_inventory = 1},
  stack_max = 64,
})

minetest.register_craftitem("dugaroo:duglet", {
  description = "Duglet (legacy — will convert to Duglets on login)",
  inventory_image = "dugaroo_duglet.png",
  groups = {not_in_creative_inventory = 1},
  stack_max = 64,
})
-- No recipes registered for any of the above. No on_craft interceptor needed.

-- ── Legacy conversion on login ────────────────────────────────────────────────
--
-- Conversion rates (old system → new):
--   9 nuggets → 1 Duglet (original craft rate)
--   1 bar     → 1 Duglet (bar = crafted from 9 nuggets)
--   1 duglet  → 1 Duglet (direct legacy item)
--   leftover nuggets (< 9) → 1 Duglet per 1 nugget, rounded up at 1 (generous)

local function convert_legacy_items(player)
  local name = player:get_player_name()
  local inv = player:get_inventory()
  local nuggets, bars, duglets_legacy = 0, 0, 0

  -- Scan all inv lists that could hold items
  for _, listname in ipairs({"main", "craft"}) do
    local list = inv:get_list(listname)
    if list then
      for i, st in ipairs(list) do
        local iname = st:get_name()
        if iname == "dugaroo:nugget" then
          nuggets = nuggets + st:get_count()
          inv:set_stack(listname, i, ItemStack(""))
        elseif iname == "dugaroo:bar" then
          bars = bars + st:get_count()
          inv:set_stack(listname, i, ItemStack(""))
        elseif iname == "dugaroo:duglet" then
          duglets_legacy = duglets_legacy + st:get_count()
          inv:set_stack(listname, i, ItemStack(""))
        end
      end
    end
  end

  if nuggets == 0 and bars == 0 and duglets_legacy == 0 then return end

  -- Conversion: generous rounding — any partial set of nuggets rounds up to 1
  local from_nuggets = math.floor(nuggets / 9)
  local leftover     = nuggets % 9
  if leftover > 0 then from_nuggets = from_nuggets + 1 end  -- round up, player earned them

  local total = from_nuggets + bars + duglets_legacy

  pouch_add(name, total, "legacy_conversion")
  write_event({
    event   = "legacy_conversion",
    player  = name,
    nuggets = nuggets,
    bars    = bars,
    duglets_legacy = duglets_legacy,
    duglets_added  = total,
  })
  minetest.chat_send_player(name, minetest.colorize("#F2B632",
    "Legacy items converted: " ..
    (nuggets > 0 and nuggets .. " nugget" .. (nuggets~=1 and "s" or "") .. " + " or "") ..
    (bars > 0 and bars .. " bar" .. (bars~=1 and "s" or "") .. " + " or "") ..
    (duglets_legacy > 0 and duglets_legacy .. " Duglet item" .. (duglets_legacy~=1 and "s" or "") .. " + " or "") ..
    "→ +" .. total .. " Duglet" .. (total~=1 and "s" or "") ..
    " in your pouch. The game no longer uses items for Duglets."))
end

-- ── /link command ─────────────────────────────────────────────────────────────

local link_cooldown = {}

minetest.register_chatcommand("link", {
  description = "Link your payout address: /link <SS58_address>",
  params      = "<SS58_address>",
  func = function(name, param)
    local addr = param:match("^%s*(%S+)%s*$")
    if not addr or addr == "" then return false, "Usage: /link <SS58_address>" end
    local now = os.time()
    if link_cooldown[name] and (now - link_cooldown[name]) < RATE_LIMIT_S then
      return false, "Please wait " .. (RATE_LIMIT_S - (now - link_cooldown[name])) .. "s before linking again."
    end
    if not addr:match("^[123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz]{46,50}$") then
      return false, "Invalid SS58 address (46-50 chars, no 0/O/I/l)."
    end
    link_cooldown[name] = now
    local ev = {event = "link", player = name, address = addr}
    write_event(ev); ab_post(ev)
    return true, minetest.colorize("#F2B632",
      "Payout address registered. Credits will be sent to: " .. addr)
  end,
})

-- ── /pouch command ────────────────────────────────────────────────────────────

minetest.register_chatcommand("pouch", {
  description = "Check your Duglet pouch balance",
  func = function(name)
    local bal = pouch_get(name)
    return true, minetest.colorize("#F2B632",
      "Your pouch: " .. bal .. " Duglet" .. (bal ~= 1 and "s" or "") ..
      ". This balance is kept on the server — it never drops when you die.")
  end,
})

-- ── /town command ─────────────────────────────────────────────────────────────

local function parse_town_pos()
  local s = minetest.settings:get("dugaroo_town_pos") or "0,8,0"
  local x, y, z = s:match("^(-?%d+),(-?%d+),(-?%d+)$")
  if x then return {x=tonumber(x), y=tonumber(y), z=tonumber(z)} end
  return {x=0, y=8, z=0}
end

minetest.register_chatcommand("town", {
  description = "Teleport to the community hub",
  func = function(name)
    local player = minetest.get_player_by_name(name)
    if not player then return false, "Player not found." end
    player:set_pos(parse_town_pos())
    return true, minetest.colorize("#F2B632",
      "Welcome to town! Use /pay <player> <amount> to trade Duglets with other players.")
  end,
})

-- ── Safe Duglet transfer: /pay + /pay_accept + /pay_cancel ───────────────────

local PAY_TIMEOUT      = 90
local PAY_COOLDOWN     = 10
local PAY_MAX          = 10000
local PAY_RECV_CAP     = 5    -- max pending requests a single player can receive (G7-F2)

local pay_pending      = {}   -- sender → {target, amount, nonce, ts}
local pay_cooldown     = {}   -- sender → last_send_ts
local pay_recv_count   = {}   -- target → count of pending requests addressed to them

minetest.register_chatcommand("pay", {
  description = "Propose a Duglet transfer: /pay <player> <amount>",
  params      = "<player> <amount>",
  func = function(sender, param)
    local target, amt_s = param:match("^(%S+)%s+(%d+)$")
    if not target or not amt_s then return false, "Usage: /pay <player> <amount>" end
    local amount = tonumber(amt_s)
    if not amount or amount < 1 then return false, "Amount must be a positive whole number." end
    if amount > PAY_MAX then return false, "Maximum single transfer is " .. PAY_MAX .. " Duglets." end
    if target == sender then return false, "You can't pay yourself." end
    if not minetest.get_player_by_name(target) then return false, "Player '" .. target .. "' is not online." end

    local now = os.time()
    if pay_cooldown[sender] and (now - pay_cooldown[sender]) < PAY_COOLDOWN then
      return false, "Please wait " .. (PAY_COOLDOWN - (now - pay_cooldown[sender])) .. "s before sending another /pay."
    end

    local bal = pouch_get(sender)
    if bal < amount then return false, "Insufficient Duglets. Your pouch: " .. bal .. "." end

    -- Per-recipient cap: prevent multi-sender grief spam (G7-F2)
    local recv_count = pay_recv_count[target] or 0
    if recv_count >= PAY_RECV_CAP then
      return false, target .. " already has too many pending requests. Try again later."
    end

    -- Cancel any existing outgoing request from this sender first
    if pay_pending[sender] then
      local old = pay_pending[sender]
      pay_recv_count[old.target] = math.max(0, (pay_recv_count[old.target] or 1) - 1)
      pay_pending[sender] = nil
    end

    local nonce = uuid()
    pay_pending[sender] = {target=target, amount=amount, nonce=nonce, ts=now}
    pay_cooldown[sender] = now
    pay_recv_count[target] = recv_count + 1

    minetest.chat_send_player(target, minetest.colorize("#F2B632",
      sender .. " wants to send you " .. amount ..
      " Duglet" .. (amount ~= 1 and "s" or "") ..
      ". Type /pay_accept " .. sender .. " to confirm, or /pay_cancel to decline. (Expires in 90s)"))

    return true, minetest.colorize("#F2B632",
      "Pay request sent to " .. target .. " for " .. amount ..
      " Duglet" .. (amount ~= 1 and "s" or "") .. ". Waiting for confirmation. /pay_cancel to withdraw.")
  end,
})

minetest.register_chatcommand("pay_accept", {
  description = "Accept a pending Duglet transfer: /pay_accept <player>",
  params      = "<player>",
  func = function(recipient, param)
    local sender = param:match("^%s*(%S+)%s*$")
    if not sender or sender == "" then return false, "Usage: /pay_accept <player>" end

    local req = pay_pending[sender]
    if not req then return false, "No pending transfer from '" .. sender .. "'." end
    if req.target ~= recipient then return false, "That transfer is not addressed to you." end

    local now = os.time()
    if (now - req.ts) > PAY_TIMEOUT then
      pay_pending[sender] = nil
      return false, "That transfer has expired (over 90s old)."
    end

    -- Re-verify sender balance at execution time (anti-dupe)
    local sender_bal = pouch_get(sender)
    if sender_bal < req.amount then
      pay_pending[sender] = nil
      return false, "Transfer failed: " .. sender .. " no longer has enough Duglets."
    end

    -- Consume pending FIRST (prevents double-accept)
    local amount = req.amount
    local nonce  = req.nonce
    pay_pending[sender] = nil
    pay_recv_count[recipient] = math.max(0, (pay_recv_count[recipient] or 1) - 1)

    pouch_deduct(sender,    amount, "pay_sent nonce=" .. nonce)
    pouch_add(recipient, amount, "pay_received nonce=" .. nonce)

    write_event({event="duglet_transfer", from=sender, to=recipient, amount=amount, nonce=nonce})

    minetest.chat_send_player(sender, minetest.colorize("#F2B632",
      recipient .. " accepted. You sent " .. amount ..
      " Duglet" .. (amount ~= 1 and "s" or "") ..
      ". Your new balance: " .. pouch_get(sender) .. "."))
    return true, minetest.colorize("#F2B632",
      "You received " .. amount .. " Duglet" .. (amount ~= 1 and "s" or "") ..
      " from " .. sender .. ". Your new balance: " .. pouch_get(recipient) .. ".")
  end,
})

minetest.register_chatcommand("pay_cancel", {
  description = "Cancel your outgoing /pay, or decline: /pay_cancel [sender_name]",
  func = function(name, param)
    if pay_pending[name] then
      local req = pay_pending[name]
      pay_pending[name] = nil
      pay_recv_count[req.target] = math.max(0, (pay_recv_count[req.target] or 1) - 1)
      if minetest.get_player_by_name(req.target) then
        minetest.chat_send_player(req.target, minetest.colorize("#AAAAAA",
          name .. " cancelled their Duglet transfer to you."))
      end
      return true, "Pay request cancelled."
    end
    local sender = param:match("^%s*(%S+)%s*$")
    if sender and pay_pending[sender] and pay_pending[sender].target == name then
      pay_pending[sender] = nil
      pay_recv_count[name] = math.max(0, (pay_recv_count[name] or 1) - 1)
      if minetest.get_player_by_name(sender) then
        minetest.chat_send_player(sender, minetest.colorize("#AAAAAA",
          name .. " declined your Duglet transfer."))
      end
      return true, "Transfer declined."
    end
    return false, "No pending transfer to cancel. If declining: /pay_cancel <sender_name>"
  end,
})

-- ── Welcome screen ────────────────────────────────────────────────────────────

local function welcome(name)
  local msg = "Welcome to Dugaroo, " .. name .. "!\n\n"
    .. "Dig the outback. Keep what you find.\n\n"
    .. "Find Duglet ore underground — each ore adds\n"
    .. "1 Duglet directly to your secure pouch.\n"
    .. "Rare veins hold more.\n\n"
    .. "Press I for inventory. /pouch to check balance.\n"
    .. "/town for the hub. /pay <player> <n> to trade.\n"
    .. "/link <address> to register your DUGL payout."
  local fs = "formspec_version[4]size[10,12]no_prepend[]bgcolor[#00000080;true]"
    .. "box[0,0;10,12;#2B1A12FF]"
    .. "image[2.5,0.2;5,5;dugaroo_logo.png]"
    .. "style_type[textarea;textcolor=#F6E7C8]"
    .. "textarea[0.6,5.4;8.8,4.5;;;" .. minetest.formspec_escape(msg) .. "]"
    .. "style[ok;bgcolor=#F2B632;textcolor=#2B1A12]"
    .. "button_exit[3.5,10.8;3,0.9;ok;Let us dig]"
  minetest.show_formspec(name, "dugaroo:welcome", fs)
end

-- ── Pouch HUD (shows Duglet balance) ─────────────────────────────────────────

local huds = {}

local function pouch_hud_text(name)
  local bal = pouch_get(name)
  if bal == 0 then return "Pouch: empty — dig Duglet ore" end
  return "Pouch: " .. bal .. " Duglet" .. (bal ~= 1 and "s" or "")
end

-- ── AFK tracking ──────────────────────────────────────────────────────────────

local last_pos  = {}
local afk_state = {}
local AFK_SECS  = 30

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
  interact=true, shout=true, teleport=true, settime=true,
  fly=true, fast=true, noclip=true, debug=true, ban=true, kick=true,
  server=true, privs=true,
  -- give intentionally excluded: a compromised admin with give+on_place could
  --   grant themselves ore items (blocked by on_place, but defense-in-depth).
  --   Admins who need give can be granted it manually by another admin.
  -- creative intentionally excluded: switches VoxeLibre to creative inventory.
}

-- ── Starter kit ───────────────────────────────────────────────────────────────

local function give_starter_kit(player)
  local inv = player:get_inventory()
  for _, st in ipairs(inv:get_list("main") or {}) do
    if not st:is_empty() then return end
  end
  inv:add_item("main", "mcl_tools:pick_wood")
  inv:add_item("main", "mcl_torches:torch 8")
  inv:add_item("main", "mcl_core:bread 4")
  minetest.chat_send_player(player:get_player_name(), minetest.colorize("#F2B632",
    "Starter kit: wooden pickaxe, 8 torches, 4 bread. Dig deep for Duglet ore!"))
end

minetest.register_on_newplayer(function(player) give_starter_kit(player) end)

-- ── Join ──────────────────────────────────────────────────────────────────────

minetest.register_on_joinplayer(function(player, last_login)
  local name = player:get_player_name()

  -- Convert any legacy nuggets/bars in inventory
  convert_legacy_items(player)

  huds[name] = player:hud_add({
    hud_elem_type = "text", type = "text",
    position  = {x=1, y=0},
    offset    = {x=-20, y=40},
    alignment = {x=-1, y=1},
    text      = pouch_hud_text(name),
    number    = 0xF2B632,
    scale     = {x=100, y=20},
  })

  minetest.after(0.5, function()
    if minetest.get_player_by_name(name) then welcome(name) end
  end)

  minetest.chat_send_player(name, minetest.colorize("#F2B632",
    "Dugaroo. Find Duglet ore → 1 Duglet per ore, straight to your pouch. "
    .. "Press I for inventory. /pouch /town /pay"))

  if DUGAROO_ADMINS[name] then
    minetest.set_player_privs(name, ADMIN_PRIVS)
    minetest.chat_send_player(name, minetest.colorize("#F2B632",
      "Admin on. /dig_test /lucky_strike /pouch_admin"))
  end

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

-- ── Global step: HUD + antibot telemetry + pay expiry ────────────────────────

local hud_t      = 0
local ab_t       = 0
local pay_cleanup_t = 0

minetest.register_globalstep(function(dtime)
  hud_t       = hud_t       + dtime
  ab_t        = ab_t        + dtime
  pay_cleanup_t = pay_cleanup_t + dtime

  local do_hud = hud_t >= 2
  local do_ab  = ab_t  >= 8
  local do_pay = pay_cleanup_t >= 60

  if not (do_hud or do_ab or do_pay) then return end
  if do_hud then hud_t = 0 end
  if do_ab  then ab_t  = 0 end
  if do_pay then
    pay_cleanup_t = 0
    local now = os.time()
    for sender, req in pairs(pay_pending) do
      if (now - req.ts) > PAY_TIMEOUT then
        pay_pending[sender] = nil
        pay_recv_count[req.target] = math.max(0, (pay_recv_count[req.target] or 1) - 1)
        minetest.chat_send_player(sender, minetest.colorize("#AAAAAA",
          "Your pay request to " .. req.target .. " expired (not accepted within 90s)."))
      end
    end
  end

  local now = os.time()
  for _, player in ipairs(minetest.get_connected_players()) do
    local name = player:get_player_name()

    if do_hud then
      local id = huds[name]
      if id then player:hud_change(id, "text", pouch_hud_text(name)) end
    end

    if do_ab then
      check_afk(player, now)
      if http then
        local pos = player:get_pos()
        ab_post({event="pos_sample", player=name,
          x=math.floor(pos.x), y=math.floor(pos.y), z=math.floor(pos.z), t=now})
      end
    end
  end
end)

-- ── Admin commands ────────────────────────────────────────────────────────────

minetest.register_chatcommand("dig_test", {
  -- server priv required (not give): placing ore via set_node is a privileged
  -- operation; give is excluded from ADMIN_PRIVS to reduce compromise surface.
  description = "Place 3 Duglet ore blocks below you for QA testing (server priv)",
  privs = {server = true},
  func = function(name)
    local p = minetest.get_player_by_name(name)
    if not p then return false end
    local pos = p:get_pos()
    for dy = -1, -3, -1 do
      local np = {x=math.floor(pos.x), y=math.floor(pos.y+dy), z=math.floor(pos.z)}
      minetest.set_node(np, {name="dugaroo:duglet_ore"})
    end
    return true, "Placed 3 Duglet ore below you. Dig them → +3 Duglets in pouch. /pouch to verify."
  end,
})

minetest.register_chatcommand("pouch_admin", {
  description = "Admin: check or set a player's pouch balance",
  privs = {server = true},
  func = function(caller, param)
    local target, op, val = param:match("^(%S+)%s+(%S+)%s+(%d+)$")
    if not target then target = param:match("^%s*(%S+)%s*$") end
    if not target or target == "" then
      return false, "Usage: /pouch_admin <player>  or  /pouch_admin <player> set <n>"
    end
    local bal = pouch_get(target)
    if op == "set" and val then
      local new = tonumber(val)
      pouch_set(target, new)
      write_event({event="admin_pouch_set", admin=caller, player=target, old=bal, new=new})
      return true, "Set " .. target .. "'s pouch to " .. new .. " (was " .. bal .. ")."
    end
    return true, target .. "'s pouch: " .. bal .. " Duglet" .. (bal ~= 1 and "s" or "") .. "."
  end,
})

minetest.register_chatcommand("lucky_strike", {
  description = "Spawn a Duglet vein near a player. /lucky_strike [player] [block_number]",
  privs = {server = true},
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

minetest.log("action", "[dugaroo] mod loaded (G8.2: removed give from admin privs; redteam hardening)")
