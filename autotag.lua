--[[
    autotag - Ashita v4 addon (CatsEye / VanaCore)

    When you pass within range (default 5 yalms):
      * Rytaal         -> gets a new Imperial Army I.D. tag
      * Sorrowful Sage -> gets Nyzul Isle Assault orders (when you have an I.D. tag and no orders)

    After an assault (won or lost) Rytaal has to be talked to twice: the first talk is
    the report, the second gives the new tag. The addon does both, back to back.
    It only reports to Rytaal while holding orders if you have actually been inside an
    assault zone since signing up, so it never cancels an assault you haven't run yet.

    Menu choices are LEARNED once and shared by all your characters (learned.lua in this
    folder): talk to each NPC by hand once and pick the options like normal. When the
    result shows up (key item gained / orders turned in), the choices are saved and
    replayed from then on. You never have to talk to them again.

    Commands: /autotag (or /atag)
        (no argument)    open or close the window (pick which NPCs are automatic)
        status           show settings and what has been learned in chat
        on | off         turn automation on/off
        dist <yalms>     set trigger range (default 5)
        clear <rytaal|report|sage|shajaf|shash|all>   forget learned menu choices
        keep             save the last manual recording even though no result was seen
        reset            clear failure lockouts and cooldowns
        unstick          close the last NPC menu if you are stuck
        debug            toggle debug output
]]

addon.name    = 'autotag';
addon.author  = 'Claude';
addon.version = '1.5.7';
addon.desc    = 'Auto-gets an Imperial Army I.D. tag from Rytaal and Nyzul Isle Assault orders from Sorrowful Sage when in range.';
addon.link    = '';

require('common');
local chat     = require('chat');
local settings = require('settings');

local ok_struct, struct_lib = pcall(require, 'struct');
local struct = (ok_struct and type(struct_lib) == 'table') and struct_lib or _G.struct;

----------------------------------------------------------------------------------------------------
-- Settings (per character)
----------------------------------------------------------------------------------------------------
local defaults = T{
    enabled     = true,
    auto        = T{ rytaal = true, sage = true, shajaf = true, shash = true },   -- which NPCs are automatic
    ui_scale    = 1.0,
    distance    = 5.0,
    debug       = false,
    sage_own    = T{},     -- v1.2.2 only, carried over into own.sage
    own         = T{ rytaal = T{}, report = T{}, sage = T{} },   -- this character's own menu choices (win over the shared ones)
    ran_assault = false,   -- been inside an assault zone while holding orders (report to Rytaal is due)
    seq         = T{ rytaal = T{}, sage = T{} },   -- only used to carry over data from v1.0
};

local cfg = settings.load(defaults);

settings.register('settings', 'autotag_settings_update', function (s)
    if (s ~= nil) then
        cfg = s;
    end
end);

----------------------------------------------------------------------------------------------------
-- Data
----------------------------------------------------------------------------------------------------
local TARGETS = {
    rytaal = { name = 'rytaal',         label = 'Rytaal',         item = 'Imperial Army I.D. tag' },
    sage   = { name = 'sorrowful sage', label = 'Sorrowful Sage', item = 'Nyzul Isle Assault orders' },
    shajaf = { name = 'shajaf',         label = 'Shajaf',         item = 'an ISNM Imperial order' },
    shash  = { name = 'shasharoon',     label = 'Shasharoon',     item = 'a second ISNM key item' },
};
local ORDER = { 'rytaal', 'sage', 'shajaf', 'shash' };

-- Learned menu sequences. 'report' is the after-assault Rytaal talk.
local SEQ_KEYS   = { 'rytaal', 'report', 'sage', 'shajaf', 'shash' };
local SEQ_LABELS = {
    rytaal = 'Rytaal (I.D. tag)',
    report = 'Rytaal (after-assault report)',
    sage   = 'Sorrowful Sage (Nyzul orders)',
    shajaf = 'Shajaf (ISNM order)',
    shash  = 'Shasharoon (second ISNM key item)',
};

-- Ilrusi Atoll, Periqia, Lebros Cavern, Mamool Ja Training Grounds, Leujaoam Sanctum, Nyzul Isle
local ASSAULT_ZONES = { [55] = true, [56] = true, [63] = true, [66] = true, [69] = true, [77] = true };

-- Key item ids, resolved by name from the client resources on load.
-- The numbers are fallbacks in case the lookup fails.
local ki = { tag = 783, nyzul = 789, orders = { 784, 785, 786, 787, 788, 789 }, isnm = {} };

local state = {
    pending   = nil,   -- { key, seq, npc_id, npc_index, expires }  talk sent, waiting for the event
    queue     = {},    -- { at, data }  0x5B packets waiting to be sent
    tell      = nil,   -- { at, text }  answer to Shasharoon's custom menu waiting to be sent
    hand      = nil,   -- { title, picks, kis, expires }  Shasharoon menus being answered by hand
    verify    = nil,   -- { key, seq, had_orders, deadline }  waiting for the result
    block_5c  = 0,     -- block incoming 0x5C (event update) until this time
    rec       = nil,   -- manual interaction being recorded
    last_rec  = nil,   -- last finished recording that did not produce a result
    retried   = false, -- Rytaal already got one free immediate retry
    out_of_tags = false, -- Rytaal had no tag to give: leave him alone until /autotag reset or reload
    last_event = nil, -- { npc_id, npc_index, zone, menu } of the last menu the addon answered
    after_report = false, -- just reported an assault: the next tag is free (doesn't use one from stock)
    tags_left = nil,   -- I.D. tags Rytaal has in stock for you (from his menu), nil = not seen yet
    cooldown  = { rytaal = 0, sage = 0, shajaf = 0, shash = 0 },
    fails     = { rytaal = 0, sage = 0, shajaf = 0, shash = 0 },
    warned    = { rytaal = false, report = false, sage = false, shajaf = false, shash = false },
    index     = { rytaal = nil, sage = nil, shajaf = nil, shash = nil },
    scan      = nil,   -- { at, x, y, still }  the last look through the entity list
    plans     = {},    -- what each NPC is needed for (refreshed once a second)
    next_plan = 0,
    next_tick = 0,
};

local HOME_ZONE = 50;       -- Aht Urhgan Whitegate: all four NPCs are here, so nothing is searched elsewhere
local SCAN_GAP  = 2.0;      -- at most one look through the entity list per this many seconds...
local SCAN_MOVE = 5.0;      -- ...and only after moving this many yalms (NPCs load as you get near them)
local SCAN_WAIT = 10.0;     -- standing still: look again after this long (NPCs still loading in)...
local SCAN_STILL = 3;       -- ...this many times, then not until you move

local MAX_FAILS = 2;

-- Timing (seconds)
local STEP_DELAY   = 0.1;   -- before the first menu reply
local STEP_GAP     = 0.3;   -- between menu replies
local RYTAAL_WAIT  = 2.0;   -- Rytaal: how long to wait for a result / response, and the retry delay after a failure
local OTHER_WAIT   = 5.0;   -- Sorrowful Sage: how long to wait for a result
local OTHER_RETRY  = 20.0;  -- Sorrowful Sage: retry delay after a failure

----------------------------------------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------------------------------------
local function msg(s)  print(chat.header(addon.name):append(chat.message(s))); end
local function good(s) print(chat.header(addon.name):append(chat.success(s))); end
local function bad(s)  print(chat.header(addon.name):append(chat.error(s))); end
local function dbg(s)
    if (not cfg.debug) then return; end
    msg('[debug] ' .. s);
    -- Also keep a log file next to the addon, so the details can be looked at later.
    local f = io.open(addon.path:gsub('[\\/]+$', '') .. '\\debug.log', 'a');
    if (f ~= nil) then
        f:write(os.date('%Y-%m-%d %H:%M:%S ') .. s .. '\n');
        f:close();
    end
end

local function mm() return AshitaCore:GetMemoryManager(); end

local function u8(d, off)  return (struct.unpack('<B', d, off + 1)); end
local function u16(d, off) return (struct.unpack('<H', d, off + 1)); end
local function u32(d, off) return (struct.unpack('<I', d, off + 1)); end

local function inject_out(id, data)
    AshitaCore:GetPacketManager():AddOutgoingPacket(id, { data:byte(1, -1) });
end

-- Shasharoon's menu is a CatsEye custom menu, not an FFXI event: the server sends a tell (0x017) from
-- "_CUSTOM_MENU" holding "Title""Option 1""Option 2"..., and the pick goes back as a tell (0x0B6) to it.
local MENU_NAME   = '_CUSTOM_MENU';
local SHASH_PICKS = { ["Shasharoon's Secrets"] = 'Secret mission?' };   -- menu title -> option to pick
local SHASH_MAX   = 17000;   -- say Yes to a purchase of at most this much Imperial Standing

-- His second menu: "Purchase Confid. Imperial Order (17,000 IS)?" with No / Yes.
local function shash_purchase(title)
    local price = title:match('^Purchase .*Imperial Order %(([%d,]+) IS%)');
    price = price and tonumber((price:gsub(',', '')));
    return (price ~= nil and price <= SHASH_MAX) and 'Yes' or nil;
end

local function cstr(d, off, len)
    return (d:sub(off + 1, len and (off + len) or -1):match('^[^%z]*'));
end

local function parse_custom_menu(text)
    if (text:sub(1, 1) ~= '"') then return nil; end
    local parts = {};
    for p in text:gmatch('"([^"]*)"') do parts[#parts + 1] = p; end
    if (#parts < 2) then return nil; end
    return table.remove(parts, 1), parts;
end

local function send_custom_pick(text)
    local body = '\3\0' .. MENU_NAME .. ('\0'):rep(15 - #MENU_NAME) .. text .. '\0';
    body = body .. ('\0'):rep((4 - #body % 4) % 4);
    inject_out(0xB6, struct.pack('<HH', 0xB6 + ((#body + 4) / 4) * 512, 0) .. body);
end

local function resolve_key_items()
    local rm = AshitaCore:GetResourceManager();
    local tag, nyzul, orders, isnm = nil, nil, {}, {};
    for id = 1, 4095 do
        local ok, name = pcall(function () return rm:GetString('keyitems.names', id); end);
        if (ok and type(name) == 'string' and name ~= '') then
            local l = name:lower();
            if (l == 'imperial army i.d. tag') then
                tag = id;
            elseif (l == 'confidential imperial order' or l == 'secret imperial order') then
                table.insert(isnm, id);
            elseif (l:find('assault orders', 1, true)) then
                table.insert(orders, id);
                if (l:find('nyzul', 1, true)) then
                    nyzul = id;
                end
            end
        end
    end
    if (tag) then ki.tag = tag; end
    if (nyzul) then ki.nyzul = nyzul; end
    if (#orders > 0) then ki.orders = orders; end
    ki.isnm = isnm;
end

local function has_ki(id)
    if (id == nil) then return false; end
    return mm():GetPlayer():HasKeyItem(id);
end

local function has_tag() return has_ki(ki.tag); end

local function has_any_orders()
    for _, id in ipairs(ki.orders) do
        if (has_ki(id)) then return true; end
    end
    return false;
end

-- How many key items you hold (to notice a new one from Shasharoon, whatever it is called).
local function ki_count()
    local p, n = mm():GetPlayer(), 0;
    for id = 1, 3583 do
        local ok, has = pcall(p.HasKeyItem, p, id);
        if (ok and has) then n = n + 1; end
    end
    return n;
end

local function has_isnm()
    for _, id in ipairs(ki.isnm) do
        if (has_ki(id)) then return true; end
    end
    return false;
end

-- Shajaf's one-order-a-day limit resets at Japanese midnight (UTC+9).
local function jp_day()
    return math.floor((os.time() + 9 * 3600) / 86400);   -- os.time() is already UTC seconds
end

-- Rytaal's tag menu (event 0x34) carries the I.D. tag key item id followed by the tags in stock
-- (param 1 / param 2 on LandSandBoat). Look for the key item id in any param and take the next one.
-- Returns the stock count, or nil if this isn't that menu.
local function read_tag_stock(e)
    if (e.id ~= 0x034) then return nil; end
    for i = 0, 6 do
        if (u32(e.data, 0x08 + i * 4) == ki.tag) then
            local n = u32(e.data, 0x0C + i * 4);
            if (n ~= nil and n <= 99) then return n; end
        end
    end
    return nil;
end

local function tags_text(n)
    return ('%d I.D. tag%s left'):format(n, n == 1 and '' or 's');
end

----------------------------------------------------------------------------------------------------
-- Learned menu choices: shared by every character, saved in learned.lua next to this file.
----------------------------------------------------------------------------------------------------
local LEARNED_PATH = addon.path:gsub('[\\/]+$', '') .. '\\learned.lua';
local learned_seq  = { rytaal = {}, report = {}, sage = {}, shajaf = {}, shash = {} };

local function save_learned()
    local f = io.open(LEARNED_PATH, 'w');
    if (f == nil) then
        bad('Could not write ' .. LEARNED_PATH);
        return;
    end
    f:write('-- autotag learned NPC menu choices (shared by all characters)\nreturn {\n');
    for _, key in ipairs(SEQ_KEYS) do
        f:write(('    %s = {\n'):format(key));
        for _, s in ipairs(learned_seq[key]) do
            f:write(('        { option = %.0f, auto = %d, unk2 = %d },\n'):format(s.option or 0, s.auto or 0, s.unk2 or 0));
        end
        f:write('    },\n');
    end
    f:write('}\n');
    f:close();
end

local function load_learned()
    local chunk = loadfile(LEARNED_PATH);
    if (chunk ~= nil) then
        local ok, t = pcall(chunk);
        if (ok and type(t) == 'table') then
            for _, key in ipairs(SEQ_KEYS) do
                if (type(t[key]) == 'table') then
                    learned_seq[key] = t[key];
                end
            end
        end
    end

    -- Carry over anything learned by v1.0 (which saved per character).
    local moved = false;
    for _, key in ipairs({ 'rytaal', 'sage' }) do
        local old = cfg.seq and cfg.seq[key];
        if (#learned_seq[key] == 0 and old ~= nil and #old > 0) then
            learned_seq[key] = {};
            for i = 1, #old do
                learned_seq[key][i] = { option = old[i].option, auto = old[i].auto, unk2 = old[i].unk2 };
            end
            moved = true;
        end
    end
    if (moved) then save_learned(); end
end

-- This character's own choices win over the shared ones (menu options can differ per character).
local function own_steps(seq)
    if (cfg.own == nil) then cfg.own = T{}; end
    if (cfg.own[seq] == nil) then cfg.own[seq] = T{}; end
    if (seq == 'sage' and #cfg.own.sage == 0 and cfg.sage_own ~= nil and #cfg.sage_own > 0) then
        cfg.own.sage = cfg.sage_own;
    end
    return cfg.own[seq];
end

local function seq_steps(seq)
    local o = own_steps(seq);
    if (#o > 0) then return o; end
    return learned_seq[seq];
end

local function set_learned(seq, steps)
    local o = T{};
    for i = 1, #steps do o[i] = T{ option = steps[i].option, auto = steps[i].auto, unk2 = steps[i].unk2 }; end
    if (cfg.own == nil) then cfg.own = T{}; end
    cfg.own[seq] = o;
    settings.save();
    -- The first character to learn a menu also sets the shared default for characters that haven't learned their own.
    if (#learned_seq[seq] == 0) then
        learned_seq[seq] = steps;
        save_learned();
    end
    good(('Learned %s menu for this character (%d choice%s). Characters that have not learned their own use the shared one.'):format(
        SEQ_LABELS[seq], #steps, #steps == 1 and '' or 's'));
end

-- Shasharoon has no event menu to learn: his custom menu is answered from SHASH_PICKS.
local NO_MENU = { shash = true };

local function learned(seq)
    if (NO_MENU[seq]) then return true; end
    local s = seq_steps(seq);
    return (s ~= nil and #s > 0);
end

----------------------------------------------------------------------------------------------------
-- What to do with each NPC right now. Returns the sequence key to replay, or nil.
----------------------------------------------------------------------------------------------------
local function auto_on(key)
    if (cfg.auto == nil) then cfg.auto = T{}; end
    return cfg.auto[key] ~= false;
end

local function plan_for(key)
    if (key == 'rytaal') then
        if (has_tag()) then
            state.out_of_tags = false;
            return nil;
        end
        if (state.out_of_tags) then return nil; end
        if (has_any_orders()) then
            -- Holding orders: only report in after actually running the assault.
            if (cfg.ran_assault) then return 'report'; end
            return nil;
        end
        return 'rytaal';
    end
    if (key == 'shajaf') then
        if (has_isnm()) then return nil; end
        if (cfg.isnm_day == jp_day()) then return nil; end   -- one order per day (resets at Japanese midnight)
        return 'shajaf';
    end
    if (key == 'shash') then
        -- Second ISNM key item, once a day.
        -- Shasharoon needs Shajaf's order in hand first.
        if (#ki.isnm > 0 and not has_isnm()) then return nil; end
        -- Already holding both orders (Secret and Confidential): nothing more to get.
        if (#ki.isnm >= 2 and has_ki(ki.isnm[1]) and has_ki(ki.isnm[2])) then return nil; end
        if (#ki.isnm == 0 and cfg.isnm_day ~= jp_day()) then return nil; end
        if (cfg.shash_day == jp_day()) then return nil; end
        return 'shash';
    end
    -- Sorrowful Sage
    if (has_tag() and not has_any_orders()) then return 'sage'; end
    return nil;
end

local function key_for_index(idx)
    local name = mm():GetEntity():GetName(idx);
    if (name == nil) then return nil; end
    name = name:lower();
    for key, t in pairs(TARGETS) do
        if (t.name == name) then return key; end
    end
    return nil;
end

-- The NPC's index if it is loaded right now. Only looks at the remembered index, never searches.
local function find_npc(key)
    local ent, idx = mm():GetEntity(), state.index[key];
    if (idx == nil or ent:GetRawEntity(idx) == nil) then return nil; end
    local n = ent:GetName(idx);
    return (n ~= nil and n:lower() == TARGETS[key].name) and idx or nil;
end

-- One look through the entity list for all the NPCs together. It only reads this game's memory
-- (nothing goes to the server), and only happens after moving or a few times just after zoning in.
local function scan_npcs(me, now)
    local ent  = mm():GetEntity();
    local x, y = ent:GetLocalPositionX(me), ent:GetLocalPositionY(me);
    local s    = state.scan;
    local still = 0;
    if (s ~= nil) then
        if (now - s.at < SCAN_GAP) then return; end
        if ((x - s.x) ^ 2 + (y - s.y) ^ 2 < SCAN_MOVE ^ 2) then
            if (s.still >= SCAN_STILL or now - s.at < SCAN_WAIT) then return; end
            still = s.still + 1;
        end
    end
    state.scan = { at = now, x = x, y = y, still = still };

    for i = 1, 0x8FF do   -- some NPCs (e.g. Shasharoon) sit above 0x3FF
        if (ent:GetRawEntity(i) ~= nil) then
            local key = key_for_index(i);
            if (key ~= nil) then state.index[key] = i; end
        end
    end
end

local function reset_zone()
    state.pending  = nil;
    state.queue    = {};
    state.tell     = nil;
    state.hand     = nil;
    state.verify   = nil;
    state.block_5c = 0;
    state.rec      = nil;
    state.retried  = false;
    state.after_report = false;
    state.out_of_tags = false;   -- tags refill over time: try Rytaal again after zoning
    for _, key in ipairs(ORDER) do
        state.index[key] = nil;
        state.fails[key] = 0;
    end
    state.scan, state.plans, state.next_plan = nil, {}, 0;
    state.away_said = nil;
    for k in pairs(state.warned) do state.warned[k] = false; end
end

local function set_ran_assault(v)
    if (cfg.ran_assault ~= v) then
        cfg.ran_assault = v;
        settings.save();
    end
end

----------------------------------------------------------------------------------------------------
-- Automation
----------------------------------------------------------------------------------------------------
local function talk_to(key, seq, idx, now)
    local sid = mm():GetEntity():GetServerId(idx);
    if (sid == nil or sid == 0) then return; end

    -- 0x1A action packet, category 0 = talk / interact with NPC
    local pkt = struct.pack('<BBHIHHHHfff', 0x1A, 0x0E, 0, sid, idx, 0, 0, 0, 0, 0, 0);
    inject_out(0x1A, pkt);

    state.cooldown[key] = now + 15;
    if (NO_MENU[seq]) then
        -- His custom menu is answered in packet_in; wait for the key item.
        msg(('Talking to %s for %s...'):format(TARGETS[key].label, TARGETS[key].item));
        state.watch_in = now + 4;   -- debug: log what the server sends back
        state.verify = { kis = ki_count(), key = key, seq = seq, had_orders = has_any_orders(), deadline = now + 12 };   -- his lines take ~6s before the key item
        return;
    end
    state.pending       = { key = key, seq = seq, npc_id = sid, npc_index = idx, expires = now + ((key == 'rytaal') and RYTAAL_WAIT or 4) };
    if (seq == 'report') then
        msg('Reporting to Rytaal after your assault...');
    else
        msg(('Talking to %s for %s...'):format(TARGETS[key].label, TARGETS[key].item));
    end
end

local function start_replay(key, seq, npc_id, npc_index, zone, menu)
    local now   = os.clock();
    local steps = seq_steps(seq);
    local count = #steps;
    state.queue = {};

    for i = 1, count do
        local s    = steps[i];
        local auto = s.auto or 0;
        -- Make sure the event always gets closed: the final packet must have auto = 0.
        if (i == count) then auto = 0; end
        local pkt = struct.pack('<BBHIIHBBHH', 0x5B, 0x0A, 0, npc_id, s.option or 0, npc_index, auto, s.unk2 or 0, zone, menu);
        table.insert(state.queue, { at = now + STEP_DELAY + (i - 1) * STEP_GAP, data = pkt });
        dbg(('queued 0x5B option=%d auto=%d menu=%d'):format(s.option or 0, auto, menu));
    end

    local last     = now + STEP_DELAY + (count - 1) * STEP_GAP;
    local wait     = (key == 'rytaal') and RYTAAL_WAIT or OTHER_WAIT;
    state.watch_until = last + wait + 8;   -- watch for being left stuck in this menu
    state.stuck_since = nil;
    state.block_5c = last + 2;
    state.last_event = { npc_id = npc_id, npc_index = npc_index, zone = zone, menu = menu };
    cfg.last_event = T{ npc_id = npc_id, npc_index = npc_index, zone = zone, menu = menu };
    settings.save();
    state.verify   = { kis = (key == 'shash' or key == 'shajaf') and ki_count() or 0, key = key, seq = seq, had_orders = has_any_orders(), post_assault = cfg.ran_assault, deadline = last + wait };
end

local function process_queue(now)
    local i = 1;
    while (i <= #state.queue) do
        local q = state.queue[i];
        if (now >= q.at) then
            inject_out(0x5B, q.data);
            table.remove(state.queue, i);
        else
            i = i + 1;
        end
    end
end

-- Force the NPC event closed (cancel) so the character isn't left stuck in a menu.
local CANCEL = 0x40000000;
-- Tell the game client the NPC event is over (incoming 0x052 release), so the character can move again.
local function release_client()
    AshitaCore:GetPacketManager():AddIncomingPacket(0x52, { 0x52, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 });
    state.pending  = nil;
    state.verify   = nil;
    state.queue    = {};
    state.block_5c = 0;
end

local function close_event(ev)
    ev = ev or state.last_event or cfg.last_event;
    if (ev ~= nil and ev.npc_id == nil) then ev = nil; end
    if (ev == nil) then return false; end
    local pkt = struct.pack('<BBHIIHBBHH', 0x5B, 0x0A, 0, ev.npc_id, CANCEL, ev.npc_index, 0, 0, ev.zone, ev.menu);
    inject_out(0x5B, pkt);
    state.queue    = {};
    state.block_5c = 0;
    dbg(('sent event close npc=%d menu=%d'):format(ev.npc_id, ev.menu));
    return true;
end

local function fail(key, why)
    local retry = (key == 'rytaal') and RYTAAL_WAIT or OTHER_RETRY;
    state.fails[key] = state.fails[key] + 1;
    state.cooldown[key] = os.clock() + retry;
    if (state.fails[key] >= MAX_FAILS) then
        bad(('%s: %s. Giving up on %s until you zone or type /autotag reset.'):format(TARGETS[key].label, why, TARGETS[key].label));
    else
        bad(('%s: %s. Will retry in %ds.'):format(TARGETS[key].label, why, retry));
    end
end

-- Talk again right away (used for Rytaal's second talk).
local function talk_again_soon(key, now)
    state.cooldown[key] = now;
    state.next_plan     = 0;
end

local function check_result(now)
    local v = state.verify;
    if (v == nil or #state.queue > 0) then return; end
    local key = v.key;

    if (key == 'shash') then
        if (ki_count() > (v.kis or 0)) then
            good('Got the second ISNM key item from Shasharoon.');
            cfg.shash_day = jp_day();
            settings.save();
            state.fails.shash    = 0;
            state.cooldown.shash = now + 5;
            state.verify         = nil;
        elseif (now > v.deadline and not v.picked) then
            -- Never got as far as his menu, so today's try isn't used up.
            state.verify = nil;
            fail('shash', 'no menu from the NPC');
        elseif (now > v.deadline) then
            state.verify = nil;
            cfg.shash_day = jp_day();
            settings.save();
            bad('Shasharoon: no new key item. Trying again tomorrow (after Japanese midnight), or /autotag reset.');
        end
        return;
    end

    if (key == 'shajaf') then
        if (has_isnm() or ki_count() > (v.kis or 0)) then
            good('Got an ISNM Imperial order from Shajaf.');
            cfg.isnm_day = jp_day();
            settings.save();
            state.fails.shajaf    = 0;
            state.cooldown.shajaf = now + 5;
            state.verify          = nil;
        elseif (now > v.deadline) then
            state.verify = nil;
            close_event();
            -- Most likely already bought today or not enough Imperial Standing: leave him alone until tomorrow.
            cfg.isnm_day = jp_day();
            settings.save();
            bad('Shajaf: no ISNM order (already got one today, or not enough Imperial Standing). Trying again after Japanese midnight, or /autotag reset.');
        end
        return;
    end

    if (key == 'sage') then
        if (has_ki(ki.nyzul)) then
            good('Got Nyzul Isle Assault orders from Sorrowful Sage.');
            state.fails.sage    = 0;
            state.cooldown.sage = now + 5;
            state.verify        = nil;
        elseif (now > v.deadline) then
            state.verify = nil;
            close_event();
            fail('sage', 'did not receive Nyzul Isle Assault orders');
        end
        return;
    end

    -- Rytaal
    if (has_tag()) then
        if (state.tags_left ~= nil) then
            good(('Got a new Imperial Army I.D. tag from Rytaal. You have %s.'):format(tags_text(state.tags_left)));
        else
            good('Got a new Imperial Army I.D. tag from Rytaal.');
        end
        state.after_report    = false;
        state.fails.rytaal    = 0;
        state.cooldown.rytaal = now + 5;
        state.retried         = false;
        state.verify          = nil;
        set_ran_assault(false);
        return;
    end

    if (v.had_orders and not has_any_orders()) then
        -- Report done, orders turned in: talk again right away for the new tag.
        state.after_report = true;
        good('Assault report done. Talking to Rytaal again for a new I.D. tag...');
        state.verify  = nil;
        state.retried = false;
        set_ran_assault(false);
        talk_again_soon('rytaal', now);
        return;
    end

    if (now > v.deadline) then
        state.verify = nil;
        if (v.post_assault and not state.retried) then
            -- First talk after an assault was the report: talk again right away for the tag.
            state.retried = true;
            state.after_report = true;
            set_ran_assault(false);
            msg('No I.D. tag from that talk (assault report). Talking to Rytaal again...');
            talk_again_soon('rytaal', now);
        else
            -- Rytaal had no tag to give: stop talking to him.
            state.retried     = false;
            state.out_of_tags = true;
            set_ran_assault(false);
            state.tags_left   = 0;
            close_event();
            bad('You are out of Imperial Army I.D. tags (0 left). Leaving Rytaal alone until you change zones (or type /autotag reset).');
        end
    end
end

----------------------------------------------------------------------------------------------------
-- Shasharoon's custom menu
----------------------------------------------------------------------------------------------------
local function shash_pick(title, options)
    local pick = SHASH_PICKS[title] or shash_purchase(title) or (cfg.shash_picks ~= nil and cfg.shash_picks[title]) or nil;
    for _, o in ipairs(options) do
        if (o == pick) then return pick; end
    end
    return nil;
end

-- A custom menu arrived. Returns true if the addon answers it (so it should be hidden).
local function on_custom_menu(title, options, now)
    local v    = state.verify;
    local ours = (v ~= nil and v.key == 'shash');
    -- Other NPCs use custom menus too: only touch menus that belong to Shasharoon.
    if (not ours and state.hand == nil and SHASH_PICKS[title] == nil) then return false; end
    dbg(('custom menu "%s": %s'):format(title, table.concat(options, ' / ')));

    if (ours) then
        local pick = shash_pick(title, options);
        local name = mm():GetParty():GetMemberName(0);
        if (pick ~= nil and name ~= nil and name ~= '') then
            state.tell = { at = now + 0.4, text = ('GMTELL(%s): Question(%s): Result (%s)'):format(name, title, pick) };
            v.picked   = true;
            v.deadline = now + 12;
            dbg(('picking "%s"'):format(pick));
            return true;
        end
        state.verify = nil;
        state.cooldown.shash = now + 60;
        msg(('Shasharoon menu "%s" is new to me. Pick the option by hand and the addon will remember it.'):format(title));
    end

    local h = state.hand or { picks = {}, kis = ours and v.kis or ki_count() };
    h.title, h.expires = title, now + 60;
    state.hand = h;
    return false;
end

-- Keep what was picked by hand, once it gave a key item.
local function check_hand(now)
    local h = state.hand;
    if (h == nil or now < (h.next_check or 0)) then return; end
    h.next_check = now + 1;
    if (next(h.picks) ~= nil and ki_count() > h.kis) then
        state.hand = nil;
        if (cfg.shash_picks == nil) then cfg.shash_picks = T{}; end
        for t, o in pairs(h.picks) do cfg.shash_picks[t] = o; end
        cfg.shash_day = jp_day();
        settings.save();
        good('Got the second ISNM key item from Shasharoon. Menu choices remembered.');
    elseif (now > h.expires) then
        state.hand = nil;
    end
end

local function check_recording(now)
    local r = state.rec;
    if (r == nil) then return; end

    if (not r.finished) then
        if (now > r.started + 180) then state.rec = nil; end
        return;
    end

    if (r.key == 'shash') then
        if (ki_count() > (r.kis or 0)) then
            state.rec = nil;
            cfg.shash_day = jp_day();
            settings.save();
            set_learned('shash', r.steps);
            return;
        end
    elseif (r.key == 'shajaf') then
        if (((not r.had_isnm) and has_isnm()) or ki_count() > (r.kis or 0)) then
            state.rec = nil;
            cfg.isnm_day = jp_day();
            settings.save();
            set_learned('shajaf', r.steps);
            return;
        end
    elseif (r.key == 'sage') then
        if ((not r.had_nyzul) and has_ki(ki.nyzul)) then
            state.rec = nil;
            set_learned('sage', r.steps);
            return;
        end
    else
        if ((not r.had_tag) and has_tag()) then
            state.rec = nil;
            set_ran_assault(false);
            set_learned('rytaal', r.steps);
            return;
        end
        if (r.had_orders and not has_any_orders()) then
            state.rec = nil;
            set_ran_assault(false);
            set_learned('report', r.steps);
            return;
        end
    end

    if (now > r.deadline) then
        state.rec = nil;
        if (#r.steps > 0) then
            local seq = r.key;
            if (seq == 'rytaal' and r.had_orders) then seq = 'report'; end
            r.seq = seq;
            state.last_rec = r;
            dbg(('recorded %s menu but saw no result; /autotag keep to save it'):format(SEQ_LABELS[seq]));
        end
    end
end

local function tick(now)
    process_queue(now);
    if (state.tell ~= nil and now >= state.tell.at) then
        send_custom_pick(state.tell.text);
        state.tell = nil;
    end
    check_hand(now);

    -- Remember that an assault was actually run (win or lose), so the report to Rytaal is due.
    local party = mm():GetParty();
    local zone  = party:GetMemberZone(0);
    if (ASSAULT_ZONES[zone] and not cfg.ran_assault and has_any_orders()) then
        set_ran_assault(true);
        dbg('assault zone entered; Rytaal report will be due');
    end

    -- Waiting for the server to start the event after our talk packet.
    if (state.pending ~= nil and now > state.pending.expires) then
        local key = state.pending.key;
        state.pending = nil;
        if (key == 'rytaal' and not state.retried) then
            -- After an assault Rytaal's first talk is just the report text, with no menu. Talk again right away.
            state.retried = true;
            set_ran_assault(false);
            state.after_report = true;
            dbg('no menu from Rytaal (assault report?); talking again');
            talk_again_soon('rytaal', now);
        else
            fail(key, 'no response from the NPC');
        end
    end

    check_result(now);
    check_recording(now);

    -- Look for an NPC to talk to.
    if (not cfg.enabled) then return; end
    if (state.pending ~= nil or #state.queue > 0 or state.verify ~= nil or state.rec ~= nil or state.hand ~= nil) then return; end

    local me = party:GetMemberTargetIndex(0);
    if (me == nil or me == 0) then return; end

    local ent = mm():GetEntity();

    -- Left stuck in a menu the addon answered (any NPC): close it and free the character.
    if (state.watch_until ~= nil) then
        if (now > state.watch_until) then
            state.watch_until, state.stuck_since = nil, nil;
        elseif (state.verify == nil and #state.queue == 0 and ent:GetStatus(me) == 4) then
            state.stuck_since = state.stuck_since or now;
            if (now - state.stuck_since > 3) then
                close_event();
                release_client();
                state.watch_until, state.stuck_since = nil, nil;
                msg('You were stuck in an NPC menu, so it was closed for you.');
            end
        else
            state.stuck_since = nil;
        end
    end

    -- The NPCs are all in Whitegate: anywhere else there is nothing to look for.
    if (zone ~= HOME_ZONE) then
        state.next_tick = now + 1;
        if (not state.away_said) then
            state.away_said = true;
            dbg(('not in Whitegate (zone %d): NPC search is off'):format(zone));
        end
        return;
    end

    if (ent:GetStatus(me) ~= 0) then return; end   -- only when idle / running (not engaged, in an event, etc.)

    -- Which NPCs are needed? Checked once a second.
    if (now >= state.next_plan) then
        state.next_plan = now + 1;
        for _, key in ipairs(ORDER) do
            state.plans[key] = (auto_on(key) and state.fails[key] < MAX_FAILS) and plan_for(key) or nil;
        end
    end

    -- Search only if a needed NPC isn't loaded yet.
    for _, key in ipairs(ORDER) do
        if (state.plans[key] ~= nil and now >= state.cooldown[key] and find_npc(key) == nil) then
            scan_npcs(me, now);
            break;
        end
    end

    local why = (cfg.debug and now >= (state.next_why or 0)) and {} or nil;
    if (why) then state.next_why = now + 5; end
    for _, key in ipairs(ORDER) do
        local seq = state.plans[key];
        local idx = seq and find_npc(key) or nil;
        if (why) then
            why[#why + 1] = ('%s:%s%s%s'):format(key,
                (not auto_on(key)) and 'off' or (state.fails[key] >= MAX_FAILS and 'locked' or (now < state.cooldown[key] and 'cooldown' or (seq or 'nothing to do'))),
                (seq and idx == nil) and ' (not nearby)' or '',
                idx and (' %.1fy'):format(math.sqrt(ent:GetDistance(idx))) or '');
        end
        if (idx ~= nil and now >= state.cooldown[key] and math.sqrt(ent:GetDistance(idx)) <= cfg.distance) then
            seq = plan_for(key);   -- in range: make sure it is still needed right now
            if (seq == nil) then
                state.plans[key] = nil;
            elseif (learned(seq)) then
                talk_to(key, seq, idx, now);
                return;
            elseif (seq == 'report' and learned('rytaal')) then
                -- Report menu not learned yet: the tag menu + immediate retry handles it.
                talk_to(key, 'rytaal', idx, now);
                return;
            elseif (not state.warned[seq]) then
                state.warned[seq] = true;
                msg(('%s menu not learned yet. Talk to %s by hand once and pick the options; the addon will remember them.'):format(
                    SEQ_LABELS[seq], TARGETS[key].label));
            end
        end
    end
    if (why) then dbg('npcs: ' .. table.concat(why, ' | ')); end
end


----------------------------------------------------------------------------------------------------
-- Window (VanaCore style, vcmenu)
----------------------------------------------------------------------------------------------------
local imgui = require('imgui');
local vc    = require('vcmenu');
local VC    = vc.colors;
local win   = vc.new_state('auto');
local PAGES = {};

local NPC_ROWS = {
    { key = 'rytaal', seq = 'rytaal', npc = 'Rytaal',         what = 'Imperial Army I.D. tag' },
    { key = 'sage',   seq = 'sage',   npc = 'Sorrowful Sage', what = 'Nyzul Isle Assault orders' },
    { key = 'shajaf', seq = 'shajaf', npc = 'Shajaf',         what = 'ISNM Imperial order' },
    { key = 'shash',  seq = 'shash',  npc = 'Shasharoon',     what = 'second ISNM order (secret mission)' },
};

local function npc_state(key)
    if (state.fails[key] >= MAX_FAILS) then return 'locked out (Reset)', VC.bad; end
    if (key == 'rytaal') then
        if (state.out_of_tags) then return 'out of tags until you zone', VC.bad; end
        if (has_tag()) then return 'you have a tag', VC.good; end
    elseif (key == 'sage') then
        if (has_ki(ki.nyzul)) then return 'you have Nyzul orders', VC.good; end
        if (not has_tag()) then return 'needs an I.D. tag first', VC.mute; end
    elseif (key == 'shajaf') then
        if (has_isnm()) then return 'you have an order', VC.good; end
        if (cfg.isnm_day == jp_day()) then return 'done for today', VC.mute; end
    elseif (key == 'shash') then
        if (#ki.isnm >= 2 and has_ki(ki.isnm[1]) and has_ki(ki.isnm[2])) then return 'you have both orders', VC.good; end
        if (cfg.shash_day == jp_day()) then return 'done for today', VC.mute; end
        if (#ki.isnm > 0 and not has_isnm()) then return "needs Shajaf's order first", VC.mute; end
    end
    return 'ready', VC.acc;
end

PAGES.auto = function ()
    vc.title('Auto grab', 'walk within range of an NPC and it is done for you');

    vc.section('GENERAL');
    local v = vc.switch_row('at_enabled', 'Automation on', cfg.enabled);
    if (v ~= nil) then cfg.enabled = v; settings.save(); end
    vc.label_row('Trigger range (yalms)', 220);
    local d = vc.slider('at_dist', cfg.distance, 1, 6, 0.5, '%.1f', 220);
    if (d ~= nil) then cfg.distance = d; settings.save(); end

    vc.section('NPCS', 'checked = grabbed automatically');
    for _, r in ipairs(NPC_ROWS) do
        local on = vc.switch('at_' .. r.key, ('%s  -  %s'):format(r.npc, r.what), auto_on(r.key));
        if (on ~= nil) then cfg.auto[r.key] = on; settings.save(); end
        local st, col = npc_state(r.key);
        imgui.SameLine(vc.z(400));
        imgui.TextColored(col, st);
        if (not learned(r.seq)) then
            imgui.SameLine(vc.z(590));
            imgui.TextColored(VC.gold, 'not learned');
        end
    end
    vc.note('An NPC that is "not learned" needs one talk by hand first: pick the options like normal and the addon remembers them.');

    vc.section('STATUS');
    vc.stat('I.D. tags left', state.tags_left ~= nil and tostring(state.tags_left) or '? (pass Rytaal)', VC.gold);
    vc.stat('I.D. tag', has_tag() and 'yes' or 'no', has_tag() and VC.good or VC.mute);
    vc.stat('Assault orders', has_any_orders() and 'yes' or 'no', has_any_orders() and VC.good or VC.mute);
    vc.stat('Report due', cfg.ran_assault and 'yes (talk to Rytaal)' or 'no', cfg.ran_assault and VC.gold or VC.mute);
    local held = 0;
    for _, id in ipairs(ki.isnm) do if (has_ki(id)) then held = held + 1; end end
    vc.stat('ISNM orders', ('%d of 2  (Shajaf, then Shasharoon)'):format(held), held >= 2 and VC.good or (held == 1 and VC.gold or VC.mute));
end

PAGES.about = function ()
    vc.title('About', 'version ' .. tostring(addon.version));
    vc.section('AUTOTAG');
    vc.note('Gets an Imperial Army I.D. tag from Rytaal, Nyzul Isle Assault orders from Sorrowful Sage, and the ISNM key items from Shajaf and Shasharoon when you pass within range.');
    vc.note('Menu choices are learned from one talk by hand. Assault menus are shared by all your characters; each character can also learn its own.');
    vc.section('COMMANDS');
    for _, c in ipairs({ { '/autotag', 'open or close this window' }, { '/autotag status', 'print status in chat' },
                         { '/autotag on | off', 'turn automation on or off' }, { '/autotag reset', 'clear lockouts and daily stops' },
                         { '/autotag unstick', 'close a stuck NPC menu' }, { '/autotag debug', 'debug output and debug.log' } }) do
        imgui.TextColored(VC.acc, c[1]);
        imgui.SameLine(vc.z(170));
        imgui.TextColored(VC.dim, c[2]);
    end
end

local PAGE_NAME = { auto = 'Auto grab', about = 'About' };

local WINDOW = {
    id       = 'autotag',
    title    = 'AutoTag',
    size     = { 760, 520 },
    min      = { 620, 420 },
    pages    = PAGES,
    scaler   = true,
    on_scale = function (s) cfg.ui_scale = s; settings.save(); end,
    subtitle = function (page) return PAGE_NAME[page]; end,
    header_right = function ()
        return state.tags_left ~= nil and ('%d tags left'):format(state.tags_left) or '', VC.gold;
    end,
    sidebar  = function (nav)
        if nav.head('about', 'About', win.page == 'about') then win.page = 'about'; end
        nav.gap();
        if nav.head('list', 'Auto grab', win.page == 'auto') then win.page = 'auto'; end
        nav.caption('TOOLS');
        if nav.head('reset', 'Reset', false) then
            AshitaCore:GetChatManager():QueueCommand(-1, '/autotag reset');
        end
        nav.tip('Clear lockouts, the out-of-tags stop and the ISNM daily stops');
        if nav.head('stop', 'Unstick', false) then
            AshitaCore:GetChatManager():QueueCommand(-1, '/autotag unstick');
        end
        nav.tip('Close a stuck NPC menu');
    end,
};

----------------------------------------------------------------------------------------------------
-- Events
----------------------------------------------------------------------------------------------------
ashita.events.register('load', 'autotag_load', function ()
    resolve_key_items();
    load_learned();
    -- The old name of this addon does the same thing; two copies talking at once gets you stuck.
    AshitaCore:GetChatManager():QueueCommand(-1, '/addon unload autoassault');
    dbg(('key items: tag=%d nyzul=%d orders=%d isnm=%s'):format(ki.tag, ki.nyzul, #ki.orders, table.concat(ki.isnm, ',')));
    if (#ki.isnm == 0) then
        msg('Note: could not find the Confidential / Secret Imperial Order key items by name. Shajaf and Shasharoon will go by new key items and the daily limit instead.');
    end
end);

ashita.events.register('d3d_present', 'autotag_present', function ()
    win.scale = (cfg and tonumber(cfg.ui_scale)) or 1;
    vc.window(win, WINDOW);
    local now = os.clock();
    if (now < state.next_tick) then return; end
    state.next_tick = now + 0.2;
    tick(now);
end);

local QUIET_IN = { [0x00D] = true, [0x00E] = true, [0x017] = true, [0x028] = true, [0x037] = true, [0x067] = true, [0x0DF] = true, [0x0DD] = true, [0x063] = true };
ashita.events.register('packet_in', 'autotag_packet_in', function (e)
    if (cfg.debug and state.watch_in ~= nil and os.clock() < state.watch_in and not QUIET_IN[e.id]) then
        dbg(('in 0x%03X size=%d'):format(e.id, e.size or #e.data));
    end
    if (e.id == 0x00A) then
        reset_zone();
        return;
    end

    if (e.id == 0x05C) then
        if (os.clock() < state.block_5c) then
            e.blocked = true;
        end
        return;
    end

    if (e.id == 0x017) then
        if (cstr(e.data, 0x08, 15) ~= MENU_NAME) then return; end
        local title, options = parse_custom_menu(cstr(e.data, 0x17));
        if (title ~= nil and on_custom_menu(title, options, os.clock())) then
            e.blocked = true;
        end
        return;
    end

    if (e.id ~= 0x032 and e.id ~= 0x034) then return; end

    local npc_id, npc_index, zone, menu;
    if (e.id == 0x032) then
        npc_id    = u32(e.data, 0x04);
        npc_index = u16(e.data, 0x08);
        zone      = u16(e.data, 0x0A);
        menu      = u16(e.data, 0x0C);
    else
        npc_id    = u32(e.data, 0x04);
        npc_index = u16(e.data, 0x28);
        zone      = u16(e.data, 0x2A);
        menu      = u16(e.data, 0x2C);
    end
    dbg(('event 0x%02X npc=%d idx=%d zone=%d menu=%d'):format(e.id, npc_id, npc_index, zone, menu));
    if (e.id == 0x034 and cfg.debug) then
        dbg(('  npc name: %s'):format(tostring(mm():GetEntity():GetName(npc_index))));
        local ps = {};
        for i = 0, 7 do ps[#ps + 1] = tostring(u32(e.data, 0x08 + i * 4)); end
        dbg(('  params: %s  (tag key item = %d)'):format(table.concat(ps, ' '), ki.tag));
    end

    -- Rytaal's tag menu tells how many tags you have in stock.
    local stock = read_tag_stock(e);
    if (stock ~= nil) then
        dbg(('Rytaal tag stock: %d'):format(stock));
        if (has_tag() or has_any_orders() or stock == 0) then
            state.tags_left = stock;
            msg(('Rytaal: you have %s.'):format(tags_text(stock)));
        elseif (state.after_report) then
            -- The tag right after an assault report is free.
            state.tags_left = stock;
            msg(('Rytaal: free tag after your assault, you will still have %s.'):format(tags_text(stock)));
        else
            -- This talk takes one, so say what's left afterwards.
            state.tags_left = stock - 1;
            msg(('Rytaal: %d in stock, you will have %s after this one.'):format(stock, tags_text(stock - 1)));
        end
    end

    -- Our own talk packet: hide the menu and answer it ourselves.
    local p = state.pending;
    if (p ~= nil and p.npc_id == npc_id) then
        e.blocked     = true;
        state.pending = nil;
        if (p.key == 'rytaal' and stock == 0 and not has_tag() and not has_any_orders()) then
            -- No tags in stock: close his menu right away and stop talking to him.
            close_event({ npc_id = npc_id, npc_index = npc_index, zone = zone, menu = menu });
            state.retried     = false;
            state.out_of_tags = true;
            set_ran_assault(false);
            bad('You are out of Imperial Army I.D. tags (0 left). Leaving Rytaal alone until you change zones (or type /autotag reset).');
            return;
        end
        start_replay(p.key, p.seq, npc_id, npc_index, zone, menu);
        return;
    end

    -- You talked to the NPC yourself: record your menu choices.
    local key = key_for_index(npc_index);
    if (key ~= nil) then
        state.rec = {
            key        = key,
            npc_id     = npc_id,
            steps      = {},
            had_tag    = has_tag(),
            had_orders = has_any_orders(),
            had_nyzul  = has_ki(ki.nyzul),
            had_isnm   = has_isnm(),
            kis        = (key == 'shash' or key == 'shajaf') and ki_count() or 0,
            started    = os.clock(),
        };
        dbg('recording manual interaction with ' .. TARGETS[key].label);
    end
end);

ashita.events.register('packet_out', 'autotag_packet_out', function (e)
    if (e.id == 0x0B6 and not e.injected and state.hand ~= nil) then
        if (cstr(e.data, 0x06, 15) ~= MENU_NAME) then return; end
        local q, o = cstr(e.data, 0x15):match('^GMTELL%([^)]*%): Question%((.*)%): Result %((.*)%)$');
        if (q ~= nil and q == state.hand.title) then
            state.hand.picks[q] = o;
            state.hand.expires  = os.clock() + 15;
            dbg(('picked by hand: "%s" => "%s"'):format(q, o));
        end
        return;
    end
    if (e.id ~= 0x05B or e.injected) then return; end

    local r = state.rec;
    if (r == nil or r.finished) then return; end
    if (u32(e.data, 0x04) ~= r.npc_id) then return; end

    local step = {
        option = u32(e.data, 0x08),
        auto   = u8(e.data, 0x0E),
        unk2   = u8(e.data, 0x0F),
    };
    table.insert(r.steps, step);
    dbg(('recorded 0x5B option=%d auto=%d'):format(step.option, step.auto));

    if (step.auto == 0) then
        r.finished = os.clock();
        r.deadline = r.finished + 5;
    end
end);

ashita.events.register('command', 'autotag_command', function (e)
    local args = e.command:args();
    if (#args == 0) then return; end
    local cmd = args[1]:lower();
    if (cmd ~= '/autotag' and cmd ~= '/atag') then return; end
    e.blocked = true;

    local sub = (args[2] or 'ui'):lower();

    if (sub == 'ui' or sub == 'menu' or sub == 'show') then
        win.open[1] = not win.open[1];
        return;
    end

    if (sub == 'on' or sub == 'off') then
        cfg.enabled = (sub == 'on');
        settings.save();
        msg('Automation ' .. (cfg.enabled and 'ON' or 'OFF') .. '.');

    elseif (sub == 'dist' or sub == 'distance') then
        local n = tonumber(args[3] or '');
        if (n == nil or n <= 0 or n > 6) then
            bad('Usage: /autotag dist <0.5 - 6>');
            return;
        end
        cfg.distance = n;
        settings.save();
        msg(('Trigger range set to %.1f yalms.'):format(n));

    elseif (sub == 'clear') then
        local which = (args[3] or ''):lower();
        local list;
        if (which == 'all') then
            list = SEQ_KEYS;
        elseif (learned_seq[which] ~= nil) then
            list = { which };
        else
            bad('Usage: /autotag clear <rytaal|report|sage|shajaf|shash|all>');
            return;
        end
        for _, k in ipairs(list) do
            learned_seq[k] = {};
            if (cfg.own ~= nil) then cfg.own[k] = T{}; end
            if (k == 'sage') then cfg.sage_own = T{}; end
            if (cfg.seq ~= nil and cfg.seq[k] ~= nil) then cfg.seq[k] = T{}; end
        end
        settings.save();
        save_learned();
        msg('Cleared learned menu choices for ' .. which .. '.');

    elseif (sub == 'keep') then
        local r = state.last_rec;
        if (r == nil) then
            bad('Nothing recorded to keep.');
            return;
        end
        state.last_rec = nil;
        set_learned(r.seq, r.steps);

    elseif (sub == 'reset') then
        for _, key in ipairs(ORDER) do
            state.fails[key]    = 0;
            state.cooldown[key] = 0;
        end
        for k in pairs(state.warned) do state.warned[k] = false; end
        state.pending, state.verify, state.queue, state.retried = nil, nil, {}, false;
        state.tell, state.hand = nil, nil;
        state.scan, state.next_plan = nil, 0;
        state.out_of_tags = false;
        if (not has_isnm()) then cfg.isnm_day = nil; end
        cfg.shash_day = nil;
        settings.save();
        msg('Failure lockouts, cooldowns, the out-of-tags stop and the ISNM daily stops cleared.');

    elseif (sub == 'unstick') then
        close_event();
        release_client();
        msg('Closed the last NPC menu and released your character. If you are still stuck, /logout.');

    elseif (sub == 'debug') then
        cfg.debug = not cfg.debug;
        settings.save();
        msg('Debug ' .. (cfg.debug and 'ON' or 'OFF') .. '.');

    else
        msg(('Automation: %s | Range: %.1f yalms'):format(cfg.enabled and 'ON' or 'OFF', cfg.distance));
        for _, seq in ipairs(SEQ_KEYS) do
            local s = seq_steps(seq);
            local status = learned(seq) and ('learned (%d choice%s)'):format(#s, #s == 1 and '' or 's') or 'not learned yet';
            msg(('  %s: %s'):format(SEQ_LABELS[seq], status));
        end
        for _, key in ipairs(ORDER) do
            if (state.fails[key] >= MAX_FAILS) then
                msg(('  %s: locked out (/autotag reset)'):format(TARGETS[key].label));
            end
        end
        if (state.out_of_tags) then
            msg('  Rytaal: stopped - out of I.D. tags (/autotag reset to try again)');
        end
        msg(('  I.D. tags left at Rytaal: %s'):format(state.tags_left ~= nil and tostring(state.tags_left) or 'unknown until you pass him'));
        msg(('  ISNM order: %s | Shajaf done today: %s | Shasharoon done today: %s'):format(
            has_isnm() and 'yes' or 'no', (cfg.isnm_day == jp_day()) and 'yes' or 'no', (cfg.shash_day == jp_day()) and 'yes' or 'no'));
        msg(('  I.D. tag: %s | Assault orders: %s | Report to Rytaal due: %s'):format(
            has_tag() and 'yes' or 'no', has_any_orders() and 'yes' or 'no', cfg.ran_assault and 'yes' or 'no'));
        msg('Commands: on | off | dist <n> | clear <rytaal|report|sage|shajaf|shash|all> | keep | reset | unstick | debug');
    end
end);
