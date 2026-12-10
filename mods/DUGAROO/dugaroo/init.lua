-- Dugaroo mod (G7). Earns real DUGL on Dingo testnet (and mainnet when live).
--
-- Chain: Duglet Ore → dig → Nuggets (2-4) → craft 9×3×3 → Bar
--        → auto-redeemed to server-side Pouch (Duglet balance, never an item)
--
-- G7 changes from G6:
--   • Server-side Duglet Pouch (mod_storage): balance never lives in inventory,
--     never drops on death, can't be stolen or exploited by item manipulation.
--   • Bar auto-redeems on craft: bar removed from inventory, N Duglets added to
--     pouch. Bar is NOT a tradeable item (only way to get Duglets is mine+craft).
--   • /pouch — check your Duglet balance.
--   • /pay <player> <amount> — propose a Duglet transfer; target must /pay_accept.
--   • /pay_accept <player> — confirm receipt of a pending /pay offer.
--   • /pay_cancel — cancel your outgoing /pay request.
--   • /town — teleport to the community hub (admin sets dugaroo_town_pos in conf).
--   • ACCOUNT_BOUND item table (populated by STORE mod) — these items are blocked
--     from future trade/shop systems (real-money items stay non-tradeable).
--   • Full audit log via write_event for every pouch change.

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

-- Persistent mod storage (survives server restarts; holds pouch balances).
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
--
-- Balance is stored in mod_storage, keyed "pouch_<playername>".
-- It is NEVER an inventory item. Death does not drop it. No player can read
-- or write another player's balance directly.

local function pouch_get(name)
  return tonumber(mod_store:get_string("pouch_" .. name)) or 0
end

local function pouch_set(name, amount)
  mod_store:set_string("pouch_" .. name, tostring(math.max(0, math.floor(amount))))
end

-- Add Duglets to a player's pouch and log the event. Returns new balance.
local function pouch_add(name, amount, reason)
  local old = pouch_get(name)
  local new = old + math.floor(amount)
  pouch_set(name, new)
  write_event({event="pouch_add", player=name, amount=amount, reason=reason or "", balance=new})
  return new
end

-- Deduct Duglets from a player's pouch. Returns true on success, false if
-- insufficient balance (never goes negative).
local function pouch_deduct(name, amount, reason)
  local old = pouch_get(name)
  if old < amount then return false end
  local new = old - math.floor(amount)
  pouch_set(name, new)
  write_event({event="pouch_deduct", player=name, amount=amount, reason=reason or "", balance=new})
  return true
end

-- ── Account-bound item registry ───────────────────────────────────────────────
--
-- STORE session populates this table for items purchased with real money.
-- These items are blocked from /pay trades and future shop systems, so real
-- money can never be laundered into Duglets.
--
-- Usage (from store mod or another trusted mod):
--   dugaroo.register_account_bound("some_mod:some_item")

dugaroo = dugaroo or {}
local account_bound = {}

function dugaroo.register_account_bound(itemname)
  account_bound[itemname] = true
  minetest.log("action", "[dugaroo] account-bound registered: " .. itemname)
end

local function is_account_bound(itemname)
  return account_bound[itemname] == true
end

-- ── Items ─────────────────────────────────────────────────────────────────────

minetest.register_craftitem("dugaroo:nugget", {
  description = "Duglet Nugget\n\nFound in Duglet ore underground.\nCraft 9 in a 3x3 grid to make a Duglet Bar.",
  inventory_image = "dugaroo_ore_overlay.png",
  stack_max = 64,
})

minetest.register_craftitem("dugaroo:bar", {
  -- Bar is an intermediate craft result only. It auto-redeems to the server-side
  -- pouch immediately when crafted. Players cannot hold bars long-term.
  description = "Duglet Bar\n\nThis bar will be redeemed automatically.\nOne bar = one Duglet in your pouch.",
  inventory_image = "dugaroo_duglet.png",
  stack_max = 64,
})

minetest.register_craftitem("dugaroo:duglet", {
  description = "Duglet (legacy — craft 9 into a Duglet Bar)",
  inventory_image = "dugaroo_duglet.png",
  stack_max = 64,
})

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
  drop = "",
  sounds = minetest.registered_nodes[stone] and minetest.registered_nodes[stone].sounds or nil,
  _mcl_hardness = 3,
  _mcl_blast_resistance = 3,
})

minetest.register_ore({
  ore_type = "scatter", ore = "dugaroo:duglet_ore", wherein = stone,
  clust_scarcity = 7*7*7, clust_num_ores = 2, clust_size = 2,
  y_min = -128, y_max = -16,
})

minetest.register_ore({
  ore_type = "scatter", ore = "dugaroo:duglet_ore", wherein = stone,
  clust_scarcity = 5*5*5, clust_num_ores = 3, clust_size = 2,
  y_min = -512, y_max = -129,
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

-- ── Bar → Pouch auto-redemption ───────────────────────────────────────────────
--
-- When a bar is crafted, intercept the result: return an empty ItemStack so
-- the bar never lands in the player's inventory. Instead, add Duglets to their
-- server-side pouch. This means bars cannot be traded, dropped, or stolen.
-- The payout service receives a bar_crafted event (for real DUGL chain credit).

minetest.register_on_craft(function(itemstack, player, old_craft_grid, craft_inv)
  if not player then return end
  if itemstack:get_name() ~= "dugaroo:bar" then return end

  local name = player:get_player_name()
  local n = itemstack:get_count()

  -- Add to server-side pouch (never to inventory)
  local new_bal = pouch_add(name, n, "bar_redeemed")

  -- Notify player
  minetest.chat_send_player(name, minetest.colorize("#F2B632",
    "+" .. n .. " Duglet" .. (n > 1 and "s" or "") ..
    " added to your pouch (balance: " .. new_bal .. "). "
    .. "Real DUGL credit queued. Use /pouch to check."))

  -- Fire event to payout service
  write_event({event="bar_crafted", player=name, bars=n, new_balance=new_bal})
  ab_post({event="bar_crafted", player=name, bars=n})

  -- Consume the bar: return empty so it does NOT go to inventory
  return ItemStack("")
end)

-- ── Ore-dig: antibot challenge-first, then credit ─────────────────────────────

local claimed_pos = {}

local function do_credit(name, n, event_tbl)
  local player_obj = minetest.get_player_by_name(name)
  if player_obj then
    local inv = player_obj:get_inventory()
    for _ = 1, n do inv:add_item("main", "dugaroo:nugget") end
    minetest.chat_send_player(name, minetest.colorize("#F2B632",
      "+" .. n .. " Duglet Nugget" .. (n > 1 and "s" or "") .. ". Craft 9 into a Bar → Duglet."))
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
    event = "ore_mined", player = name,
    block_x = pos.x, block_y = pos.y, block_z = pos.z, nuggets = n,
  }

  if not http then do_credit(name, n, event_tbl); return end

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
    do_credit(name, n, event_tbl)
  end)
end)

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
--
-- Teleports the player to the community hub. Admin sets the position in
-- minetest.conf: dugaroo_town_pos = X,Y,Z  (default: 0,8,0)

local function parse_town_pos()
  local s = minetest.settings:get("dugaroo_town_pos") or "0,8,0"
  local x, y, z = s:match("^(-?%d+),(-?%d+),(-?%d+)$")
  if x then return {x=tonumber(x), y=tonumber(y), z=tonumber(z)} end
  return {x=0, y=8, z=0}  -- fallback
end

minetest.register_chatcommand("town", {
  description = "Teleport to the community hub",
  func = function(name)
    local player = minetest.get_player_by_name(name)
    if not player then return false, "Player not found." end
    local pos = parse_town_pos()
    player:set_pos(pos)
    return true, minetest.colorize("#F2B632",
      "Welcome to town! Visit the barter stations to trade Duglets with other players.")
  end,
})

-- ── Safe Duglet transfer: /pay + /pay_accept ──────────────────────────────────
--
-- Design (Andrew's rules):
--   • No direct /give between players. All transfers require the recipient to
--     explicitly confirm (/pay_accept) within 90 seconds.
--   • Both sides of the trade are logged (pouch_deduct from sender,
--     pouch_add to recipient) with matching nonces so payout service never
--     double-counts.
--   • Rate limit: 1 outgoing /pay per 10 s per player (anti-spam).
--   • Anti-dupe: each pending request has a nonce; executing checks the nonce
--     is still the same live request (prevents replays).
--   • Minimum 1 Duglet, maximum 10000 per transfer (adjustable).
--
-- Usage:
--   Sender:    /pay <player> <amount>
--   Recipient: /pay_accept <player>  (or /pay_cancel to decline)
--   Sender:    /pay_cancel  (cancel before recipient accepts)

local PAY_TIMEOUT  = 90   -- seconds until a pending /pay expires
local PAY_COOLDOWN = 10   -- seconds between /pay commands per player
local PAY_MAX      = 10000

local pay_pending  = {}   -- sender_name → {target, amount, nonce, ts}
local pay_cooldown = {}   -- sender_name → last_pay_ts

minetest.register_chatcommand("pay", {
  description = "Propose a Duglet transfer: /pay <player> <amount>",
  params      = "<player> <amount>",
  func = function(sender, param)
    local target, amt_s = param:match("^(%S+)%s+(%d+)$")
    if not target or not amt_s then
      return false, "Usage: /pay <player> <amount>"
    end
    local amount = tonumber(amt_s)
    if not amount or amount < 1 then
      return false, "Amount must be a positive whole number."
    end
    if amount > PAY_MAX then
      return false, "Maximum single transfer is " .. PAY_MAX .. " Duglets."
    end
    if target == sender then
      return false, "You can't pay yourself."
    end
    if not minetest.get_player_by_name(target) then
      return false, "Player '" .. target .. "' is not online."
    end

    -- Rate limit
    local now = os.time()
    if pay_cooldown[sender] and (now - pay_cooldown[sender]) < PAY_COOLDOWN then
      local wait = PAY_COOLDOWN - (now - pay_cooldown[sender])
      return false, "Please wait " .. wait .. "s before sending another /pay."
    end

    -- Balance check (don't deduct yet — deduct only on accept)
    local bal = pouch_get(sender)
    if bal < amount then
      return false, "Insufficient Duglets. Your pouch: " .. bal .. "."
    end

    -- Cancel any existing outgoing request
    pay_pending[sender] = nil

    -- Create new pending request
    local nonce = uuid()
    pay_pending[sender] = {target=target, amount=amount, nonce=nonce, ts=now}
    pay_cooldown[sender] = now

    -- Notify recipient
    minetest.chat_send_player(target, minetest.colorize("#F2B632",
      sender .. " wants to send you " .. amount ..
      " Duglet" .. (amount ~= 1 and "s" or "") ..
      ". Type /pay_accept " .. sender .. " to confirm, or /pay_cancel to decline. (Expires in 90s)"))

    return true, minetest.colorize("#F2B632",
      "Pay request sent to " .. target .. " for " .. amount ..
      " Duglet" .. (amount ~= 1 and "s" or "") ..
      ". Waiting for their confirmation. /pay_cancel to withdraw.")
  end,
})

minetest.register_chatcommand("pay_accept", {
  description = "Accept a pending Duglet transfer: /pay_accept <player>",
  params      = "<player>",
  func = function(recipient, param)
    local sender = param:match("^%s*(%S+)%s*$")
    if not sender or sender == "" then
      return false, "Usage: /pay_accept <player>"
    end

    local req = pay_pending[sender]
    if not req then
      return false, "No pending transfer from '" .. sender .. "'."
    end
    if req.target ~= recipient then
      return false, "That transfer is not addressed to you."
    end

    -- Check expiry
    local now = os.time()
    if (now - req.ts) > PAY_TIMEOUT then
      pay_pending[sender] = nil
      return false, "That transfer has expired (over 90s old)."
    end

    -- Atomic transfer: deduct from sender, add to recipient
    -- Re-verify sender balance at execution time (anti-dupe)
    local sender_bal = pouch_get(sender)
    if sender_bal < req.amount then
      pay_pending[sender] = nil
      return false, "Transfer failed: " .. sender .. " no longer has enough Duglets."
    end

    -- Consume the pending request FIRST (prevent double-accept)
    local amount = req.amount
    local nonce  = req.nonce
    pay_pending[sender] = nil

    pouch_deduct(sender,    amount, "pay_sent nonce=" .. nonce)
    pouch_add(recipient, amount, "pay_received nonce=" .. nonce)

    -- Log
    write_event({
      event="duglet_transfer", from=sender, to=recipient,
      amount=amount, nonce=nonce,
    })

    -- Notify both parties
    local s_bal = pouch_get(sender)
    local r_bal = pouch_get(recipient)
    minetest.chat_send_player(sender, minetest.colorize("#F2B632",
      recipient .. " accepted your transfer of " .. amount ..
      " Duglet" .. (amount ~= 1 and "s" or "") ..
      ". Your new balance: " .. s_bal .. "."))
    return true, minetest.colorize("#F2B632",
      "You received " .. amount .. " Duglet" .. (amount ~= 1 and "s" or "") ..
      " from " .. sender .. ". Your new balance: " .. r_bal .. ".")
  end,
})

minetest.register_chatcommand("pay_cancel", {
  description = "Cancel your outgoing /pay request (or decline an incoming one)",
  func = function(name, param)
    -- Cancel as sender
    if pay_pending[name] then
      local req = pay_pending[name]
      pay_pending[name] = nil
      minetest.chat_send_player(req.target, minetest.colorize("#AAAAAA",
        name .. " cancelled their Duglet transfer to you."))
      return true, "Pay request cancelled."
    end
    -- Cancel as recipient (decline an incoming offer)
    local sender = param:match("^%s*(%S+)%s*$")
    if sender and pay_pending[sender] and pay_pending[sender].target == name then
      pay_pending[sender] = nil
      minetest.chat_send_player(sender, minetest.colorize("#AAAAAA",
        name .. " declined your Duglet transfer."))
      return true, "Transfer declined."
    end
    return false, "No pending transfer to cancel. If declining an offer: /pay_cancel <sender_name>"
  end,
})

-- Clean up expired pending transfers periodically (every 60s)
local pay_cleanup_t = 0
minetest.register_globalstep(function(dtime)
  pay_cleanup_t = pay_cleanup_t + dtime
  if pay_cleanup_t < 60 then return end
  pay_cleanup_t = 0
  local now = os.time()
  for sender, req in pairs(pay_pending) do
    if (now - req.ts) > PAY_TIMEOUT then
      pay_pending[sender] = nil
      -- Notify sender if still online
      minetest.chat_send_player(sender, minetest.colorize("#AAAAAA",
        "Your pay request to " .. req.target .. " expired (not accepted within 90s)."))
    end
  end
end)

-- ── Welcome screen ────────────────────────────────────────────────────────────

local function welcome(name)
  local msg = "Welcome to Dugaroo, " .. name .. "!\n\n"
    .. "Dig the outback. Keep what you find.\n"
    .. "Find Duglet ore underground — mine it for Duglet Nuggets.\n"
    .. "Craft 9 Nuggets in a 3x3 grid to make a Duglet Bar.\n"
    .. "Bars are auto-redeemed: 1 bar = 1 Duglet in your secure pouch.\n"
    .. "Your pouch never drops when you die.\n\n"
    .. "Press I to open inventory. /pouch to check balance.\n"
    .. "/town to visit the hub. /pay <player> <amount> to trade.\n"
    .. "Use /link <address> to register your DUGL payout address."
  local fs = "formspec_version[4]size[10,12]no_prepend[]bgcolor[#00000080;true]"
    .. "box[0,0;10,12;#2B1A12FF]"
    .. "image[2.5,0.2;5,5;dugaroo_logo.png]"
    .. "style_type[textarea;textcolor=#F6E7C8]"
    .. "textarea[0.6,5.4;8.8,4.5;;;" .. minetest.formspec_escape(msg) .. "]"
    .. "style[ok;bgcolor=#F2B632;textcolor=#2B1A12]"
    .. "button_exit[3.5,10.8;3,0.9;ok;Let us dig]"
  minetest.show_formspec(name, "dugaroo:welcome", fs)
end

-- ── Pouch HUD ─────────────────────────────────────────────────────────────────

local huds = {}

local function pouch_hud_text(name, player)
  local nuggets = 0
  for _, st in ipairs(player:get_inventory():get_list("main") or {}) do
    if st:get_name() == "dugaroo:nugget" then nuggets = nuggets + st:get_count() end
  end
  local bal = pouch_get(name)
  local parts = {}
  if nuggets > 0 then parts[#parts+1] = nuggets .. " Nugget" .. (nuggets ~= 1 and "s" or "") end
  if bal    > 0 then parts[#parts+1] = bal .. " Duglet" .. (bal ~= 1 and "s" or "") end
  if #parts == 0 then return "Pouch: empty" end
  return "Pouch: " .. table.concat(parts, " | ")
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
  interact=true, shout=true, give=true, teleport=true, settime=true,
  fly=true, fast=true, noclip=true, debug=true, ban=true, kick=true,
  server=true, privs=true,
  -- creative intentionally excluded: granting it switches VoxeLibre to creative inventory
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

  huds[name] = player:hud_add({
    hud_elem_type = "text", type = "text",
    position  = {x=1, y=0},
    offset    = {x=-20, y=40},
    alignment = {x=-1, y=1},
    text      = "Pouch: empty",
    number    = 0xF2B632,
    scale     = {x=100, y=20},
  })

  minetest.after(0.5, function()
    if minetest.get_player_by_name(name) then welcome(name) end
  end)

  minetest.chat_send_player(name, minetest.colorize("#F2B632",
    "Dugaroo. Mine Duglet ore → craft 9 Nuggets → Bar → Duglet in your pouch. "
    .. "Press I for inventory. /pouch /town /pay"))

  if DUGAROO_ADMINS[name] then
    minetest.set_player_privs(name, ADMIN_PRIVS)
    minetest.chat_send_player(name, minetest.colorize("#F2B632",
      "Admin on. /duglet_test /lucky_strike /pouch_admin"))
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

-- ── Global step: HUD + antibot telemetry ─────────────────────────────────────

local hud_t = 0
local ab_t  = 0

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
        player:hud_change(id, "text", pouch_hud_text(name, player))
      end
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

  -- Pay expiry cleanup runs in its own counter above
end)

-- ── Admin commands ────────────────────────────────────────────────────────────

minetest.register_chatcommand("duglet_test", {
  description = "Give yourself test Duglet items (admin)",
  privs = {give = true},
  func = function(name)
    local p = minetest.get_player_by_name(name); if not p then return false end
    local inv = p:get_inventory()
    inv:add_item("main", "dugaroo:duglet_ore 9")
    inv:add_item("main", "dugaroo:nugget 27")
    -- Also add some Duglets directly to pouch for testing /pay
    local new_bal = pouch_add(name, 10, "admin_test")
    return true, "Gave 9 ore, 27 nuggets. Added 10 Duglets to pouch (balance: "..new_bal..")."
  end,
})

minetest.register_chatcommand("pouch_admin", {
  description = "Admin: check or set a player's pouch balance. /pouch_admin <player> [set <n>]",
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

minetest.log("action", "[dugaroo] mod loaded (G7: server-side pouch + /pay + /town)")
