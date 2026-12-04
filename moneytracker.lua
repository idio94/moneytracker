script_name("Money Tracker")
script_author("Tay Forbes")
script_version("1.4")
script_description("Logs where every cent of your money goes. /money or Alt+4")

-- Money Tracker for Horizon Roleplay (SA-MP, MoonLoader, LuaJIT): the separate version.
--
-- What it does
--   * Reads your cash four times a second and logs every change.
--   * Labels each change with the server message that caused it, or "Unknown".
--   * Keeps your bank balance from /stats, the payday statement and bank messages.
--   * Adds up what each turf / point fight cost you (guns, heals, vests, hospital).
--   * Adds up how much you /pay and /wiretransfer each person, and what they send you.
--   * Mats & drugs tab: logs every change in your materials, pot and crack and why (used, given, gifts,
--     safe, getmats...), checked against /stats so the amounts always match.
--   * Reads your saved chat logs (moonloader\logs\chat\YYYY-MM-DD.txt, if a chat logger writes them)
--     and adds money lines it didn't see live. /money import reads them again.
--
-- What it never does
--   * Send chat or commands to the server. Nothing in this file talks to the server.
--   * Draw over players. The optional HUD box is fixed to a screen corner.
--
-- Files (moonloader\config\moneytracker\)
--   YYYY-MM.jsonl        one line per money change, one file per month
--   fights.json          your fights
--   settings.json        hotkey, HUD box, window position (this version only)
--   export-YYYY-MM.csv   written when you press Export CSV
--
-- Forbes has the same tracker built in (the Money Tracker page) and uses the same files. When Forbes is
-- running it says so in owner.txt and this copy switches itself off, so nothing is counted twice.
--
-- Updates: once, when you load in, it reads version.txt from the address below. If there's a
-- newer version it says so in your chat (only you see it), downloads it, checks it and installs it (reloading once
-- the money window is closed). The old file is kept in config\moneytracker\backup\. In the Settings tab you
-- can make it only tell you (then /moneyupdate installs) or turn the check off.
--
-- Needs: MoonLoader 026+, SAMPFUNCS, mimgui (lib\upmimgui or lib\mimgui) and SAMP.Lua (lib\samp\events).
--
-- MIT License
--
-- Copyright (c) 2026 Tay Forbes
--
-- Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
-- documentation files (the "Software"), to deal in the Software without restriction, including without limitation
-- the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and
-- to permit persons to whom the Software is furnished to do so, subject to the following conditions:
--
-- The above copyright notice and this permission notice shall be included in all copies or substantial portions
-- of the Software.
--
-- THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO
-- THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
-- AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
-- CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
-- IN THE SOFTWARE.

local ffi = require("ffi")
local bit = require("bit")

-- where updates come from (empty: never look)
local UPDATE_URL = "https://raw.githubusercontent.com/idio94/moneytracker/main/"

-- the tracker itself (the same code Forbes uses)
local Core = (function()
    -- Money Tracker core: everything that tracks your money, plus the Fights / Log / People / Categories /
    -- Mats & drugs tabs.
    -- The same code runs in the separate moneytracker.lua and on the Forbes "Money Tracker" page. Each of those
    -- is a small host that gives the core a data folder, a way to print, its settings and a Settings tab.
    --
    -- It never sends chat or commands to the server and never draws over players.

    local M = {}

    -- what the host provides through Core.attach (these defaults keep the core safe to load on its own)
    local HOST = {
        name = "standalone",
        dir = ".",
        settings = { side = "Law Enforcement", tab = "fights" },
        say = function() end,
        save_settings_soon = function() end,
        draw_settings = nil,
        key_text = function() return "Alt+4" end,
        open = function() end,
        toggle_hud = nil,
        palette = nil,
        icons = false,
    }

    function M.attach(host)
        for k, v in pairs(host) do
            HOST[k] = v
        end
    end

    local ffi = require("ffi")
    local bit = require("bit")

    local function try_require(name)
        local ok, mod = pcall(require, name)
        if ok and type(mod) == "table" then
            return mod
        end
        return nil
    end

    local imgui = try_require("upmimgui") or try_require("mimgui")
    local encoding = try_require("encoding")
    local fa = try_require("fAwesome7")

    local SEP = package.config:sub(1, 1)
    local DOT = " \194\183 "

    local C = {
        POLL_MS = 250,
        RESOLVE_AFTER = 1.6,      -- seconds to wait for the server message after a cash change
        LOOK_BACK = 6.0,          -- a message this old can still explain a change
        LOOK_AHEAD = 1.5,         -- a message this much newer can still explain it
        MSG_KEEP = 15.0,
        STEADY_SECONDS = 3.0,     -- after spawning, cash must hold still this long before we trust it
        LOGIN_GUARD = 15.0,       -- a change this soon after a $0 start is the server setting your money
        GIFT_TO_BANK_AFTER = 4.0,
        FIGHT_IDLE_MIN = 20,
        WAR_MEMORY = 20 * 60,
        TURF_RADIUS = 130,        -- metres from a spot where you /captured that still count as "at the turf"
        TURF_DWELL = 15,          -- seconds you must stay at a war before it's counted as yours
        TURF_SPOTS = 8,           -- spots remembered per turf
        TURF_SPOT_GAP = 40,       -- a new spot is saved only this far from the others
    }

    -------------------------------------------------------------------------------
    -- errors: every handler runs inside pcall; errors go to moonloader.log, a few at a time
    -------------------------------------------------------------------------------

    local err_seen = {}

    local function report(tag, err)
        local n = (err_seen[tag] or 0) + 1
        err_seen[tag] = n
        if n <= 3 then
            print("[MoneyTracker] " .. tostring(tag) .. ": " .. tostring(err))
        elseif n == 4 then
            print("[MoneyTracker] " .. tostring(tag) .. ": more errors like this are hidden")
        end
    end

    local function safe(tag, fn, ...)
        local ok, err = pcall(fn, ...)
        if not ok then
            report(tag, err)
        end
        return ok
    end

    -- a line in your own chat only (the host decides how; it never reaches the server)
    local function say(msg)
        pcall(HOST.say, msg)
    end

    -------------------------------------------------------------------------------
    -- small helpers
    -------------------------------------------------------------------------------

    local function trim(s)
        return (s:gsub("^%s+", ""):gsub("%s+$", ""))
    end

    local function strip_colors(s)
        return (s:gsub("{%x%x%x%x%x%x}", ""))
    end

    local function num(s)
        return tonumber((tostring(s or ""):gsub(",", "")))
    end

    local function commas(n)
        local s = string.format("%d", math.floor(math.abs(n) + 0.5))
        local k
        repeat
            s, k = s:gsub("^(%d+)(%d%d%d)", "%1,%2")
        until k == 0
        return s
    end

    local function money(n)
        return (n < 0 and "-$" or "$") .. commas(n)
    end

    local function signed(n)
        if n > 0 then
            return "+$" .. commas(n)
        elseif n < 0 then
            return "-$" .. commas(n)
        end
        return "$0"
    end

    local function short(n)
        local a = math.abs(n)
        local s
        if a >= 1e6 then
            s = string.format("%.1fm", a / 1e6)
        elseif a >= 1e4 then
            s = string.format("%.1fk", a / 1e3)
        else
            s = commas(a)
        end
        return (n < 0 and "-$" or "$") .. s
    end

    local function dur(secs)
        local m = math.floor((secs or 0) / 60 + 0.5)
        if m < 60 then
            return m .. " min"
        end
        return string.format("%dh %02dm", math.floor(m / 60), m % 60)
    end

    local function day_start(t)
        local d = os.date("*t", t)
        d.hour, d.min, d.sec, d.isdst = 0, 0, 0, nil
        return os.time(d)
    end

    local function week_start(t)
        local d = os.date("*t", t)
        d.day = d.day - (d.wday + 5) % 7 -- weeks start on Monday
        d.hour, d.min, d.sec, d.isdst = 0, 0, 0, nil
        return os.time(d)
    end

    local function month_start(t)
        local d = os.date("*t", t)
        d.day, d.hour, d.min, d.sec, d.isdst = 1, 0, 0, 0, nil
        return os.time(d)
    end

    local function month_key(t)
        return os.date("%Y-%m", t)
    end

    local function prev_month_key(key)
        local y, m = key:match("^(%d+)-(%d+)$")
        y, m = tonumber(y), tonumber(m) - 1
        if m < 1 then
            y, m = y - 1, 12
        end
        return string.format("%04d-%02d", y, m)
    end

    local function month_label(key)
        local y, m = tostring(key or ""):match("^(%d+)-(%d+)$")
        if not y then
            return "?"
        end
        return os.date("%B %Y", os.time({ year = tonumber(y), month = tonumber(m), day = 1, hour = 12 }))
    end

    local id_seq = 0
    local function new_id()
        id_seq = id_seq + 1
        return string.format("%x%03x%04x", os.time(), id_seq % 4096, math.random(0, 0xFFFF))
    end

    -- server text is CP1252; the window and the files use UTF-8
    local to_utf8 = function(s)
        return (s:gsub("[\128-\255]", "?"))
    end
    if encoding then
        pcall(function()
            encoding.default = "CP1252"
            local conv = encoding.UTF8
            to_utf8 = function(s)
                if not s:find("[\128-\255]") then
                    return s
                end
                local ok, r = pcall(conv, s)
                if ok and type(r) == "string" then
                    return r
                end
                return (s:gsub("[\128-\255]", "?"))
            end
        end)
    end

    -------------------------------------------------------------------------------
    -- JSON (own small encoder/decoder so the files look the same everywhere)
    -------------------------------------------------------------------------------

    local json = {}

    do
        local ESCAPES = { ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

        local function enc_string(s)
            return '"' .. s:gsub('[%c"\\]', function(c)
                return ESCAPES[c] or string.format("\\u%04x", c:byte())
            end) .. '"'
        end

        local function enc_number(n)
            if n ~= n or n == math.huge or n == -math.huge then
                return "null"
            end
            if n % 1 == 0 and n > -1e15 and n < 1e15 then
                return string.format("%d", n)
            end
            return string.format("%.14g", n)
        end

        local enc_value

        local function enc_table(t, order)
            local n = #t
            if n > 0 or next(t) == nil then
                local parts = {}
                for i = 1, n do
                    parts[i] = enc_value(t[i])
                end
                return "[" .. table.concat(parts, ",") .. "]"
            end
            local keys, seen = {}, {}
            if order then
                for _, k in ipairs(order) do
                    if t[k] ~= nil then
                        keys[#keys + 1] = k
                        seen[k] = true
                    end
                end
            end
            local rest = {}
            for k, v in pairs(t) do
                if type(k) == "string" and not seen[k] and k:sub(1, 1) ~= "_" and type(v) ~= "function" and type(v) ~= "cdata" then
                    rest[#rest + 1] = k
                end
            end
            table.sort(rest)
            for _, k in ipairs(rest) do
                keys[#keys + 1] = k
            end
            local parts = {}
            for _, k in ipairs(keys) do
                parts[#parts + 1] = enc_string(k) .. ":" .. enc_value(t[k])
            end
            return "{" .. table.concat(parts, ",") .. "}"
        end

        enc_value = function(v, order)
            local tv = type(v)
            if tv == "string" then
                return enc_string(v)
            elseif tv == "number" then
                return enc_number(v)
            elseif tv == "boolean" then
                return v and "true" or "false"
            elseif tv == "table" then
                return enc_table(v, order)
            end
            return "null"
        end

        json.encode = enc_value

        local function utf8_char(cp)
            if cp < 0x80 then
                return string.char(cp)
            elseif cp < 0x800 then
                return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
            elseif cp < 0x10000 then
                return string.char(0xE0 + math.floor(cp / 0x1000), 0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
            end
            return string.char(0xF0 + math.floor(cp / 0x40000), 0x80 + math.floor(cp / 0x1000) % 0x40,
                0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
        end

        local UNESC = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }

        function json.decode(s)
            local pos, len = 1, #s
            local value

            local function fail(what)
                error("json: " .. what .. " at " .. pos, 0)
            end

            local function skip()
                pos = s:find("[^ \t\r\n]", pos) or (len + 1)
            end

            local function str()
                local i = pos + 1
                local buf
                while true do
                    local j = s:find('["\\]', i)
                    if not j then
                        fail("unfinished string")
                    end
                    if s:byte(j) == 34 then
                        local piece = s:sub(i, j - 1)
                        pos = j + 1
                        if buf then
                            buf[#buf + 1] = piece
                            return table.concat(buf)
                        end
                        return piece
                    end
                    buf = buf or {}
                    buf[#buf + 1] = s:sub(i, j - 1)
                    local c = s:sub(j + 1, j + 1)
                    if c == "u" then
                        local cp = tonumber(s:sub(j + 2, j + 5), 16)
                        if not cp then
                            fail("bad \\u escape")
                        end
                        i = j + 6
                        if cp >= 0xD800 and cp <= 0xDBFF and s:sub(i, i + 1) == "\\u" then
                            local lo = tonumber(s:sub(i + 2, i + 5), 16)
                            if lo and lo >= 0xDC00 and lo <= 0xDFFF then
                                cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
                                i = i + 6
                            end
                        end
                        buf[#buf + 1] = utf8_char(cp)
                    else
                        local r = UNESC[c]
                        if not r then
                            fail("bad escape")
                        end
                        buf[#buf + 1] = r
                        i = j + 2
                    end
                end
            end

            value = function()
                skip()
                local c = s:sub(pos, pos)
                if c == "{" then
                    pos = pos + 1
                    local t = {}
                    skip()
                    if s:sub(pos, pos) == "}" then
                        pos = pos + 1
                        return t
                    end
                    while true do
                        skip()
                        if s:sub(pos, pos) ~= '"' then
                            fail("expected a key")
                        end
                        local k = str()
                        skip()
                        if s:sub(pos, pos) ~= ":" then
                            fail("expected ':'")
                        end
                        pos = pos + 1
                        t[k] = value()
                        skip()
                        local d = s:sub(pos, pos)
                        pos = pos + 1
                        if d == "}" then
                            return t
                        end
                        if d ~= "," then
                            fail("expected ',' or '}'")
                        end
                    end
                elseif c == "[" then
                    pos = pos + 1
                    local t = {}
                    skip()
                    if s:sub(pos, pos) == "]" then
                        pos = pos + 1
                        return t
                    end
                    while true do
                        t[#t + 1] = value()
                        skip()
                        local d = s:sub(pos, pos)
                        pos = pos + 1
                        if d == "]" then
                            return t
                        end
                        if d ~= "," then
                            fail("expected ',' or ']'")
                        end
                    end
                elseif c == '"' then
                    return str()
                elseif c == "t" then
                    if s:sub(pos, pos + 3) ~= "true" then
                        fail("bad word")
                    end
                    pos = pos + 4
                    return true
                elseif c == "f" then
                    if s:sub(pos, pos + 4) ~= "false" then
                        fail("bad word")
                    end
                    pos = pos + 5
                    return false
                elseif c == "n" then
                    if s:sub(pos, pos + 3) ~= "null" then
                        fail("bad word")
                    end
                    pos = pos + 4
                    return nil
                end
                local ns = s:match("^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
                local n = ns and tonumber(ns)
                if not n then
                    fail("unexpected character")
                end
                pos = pos + #ns
                return n
            end

            local result = value()
            skip()
            if pos <= len then
                fail("extra text")
            end
            return result
        end
    end

    -------------------------------------------------------------------------------
    -- files
    -------------------------------------------------------------------------------

    local function data_path(name)
        return HOST.dir .. SEP .. name
    end

    local function file_exists(p)
        local f = io.open(p, "rb")
        if f then
            f:close()
            return true
        end
        return false
    end

    local function read_file(p)
        local f = io.open(p, "rb")
        if not f then
            return nil
        end
        local s = f:read("*a")
        f:close()
        return s
    end

    -- write to a .tmp file first, then swap it in, so a crash never leaves half a file
    local function write_file_atomic(p, data)
        local tmp = p .. ".tmp"
        local f, err = io.open(tmp, "wb")
        if not f then
            return false, err
        end
        local ok, werr = f:write(data)
        f:close()
        if not ok then
            os.remove(tmp)
            return false, werr
        end
        os.remove(p)
        local rok, rerr = os.rename(tmp, p)
        if not rok then
            return false, rerr
        end
        return true
    end

    -------------------------------------------------------------------------------
    -- settings: the host keeps them (its own file, or Forbes's config); the core only uses side and tab
    -------------------------------------------------------------------------------

    local function save_settings_soon()
        pcall(HOST.save_settings_soon)
    end

    -------------------------------------------------------------------------------
    -- categories
    -------------------------------------------------------------------------------

    local CAT_LIST = {
        "Payday", "Faction pay", "Interest", "Gift", "Pay received", "Transfer in", "Vest sold", "Dice won", "Job pay", "Sales",
        "Guns", "Health & armor", "Vest bought", "Hospital", "Shop & food", "Clothes & toys", "Vehicle", "House", "Materials",
        "Drugs", "Car costs", "Phone", "Taxi", "Ads", "Fines & tickets", "Tax", "Rent", "Charity", "Pay given", "Transfer out", "Dice lost",
        "Own bank move", "Unknown",
    }

    local OWN_MOVE = "Own bank move"
    -- "Tay Forbes, thank you for your donation of $100,000." (only the giver sees it, so it's always yours)
    local CHARITY_MSG = "^.-, thank you for your donation of %$([%d,]+)"

    -- what counts as a fight cost, and which bar it goes in
    local FIGHT_BUCKET = {
        ["Guns"] = "Guns",
        ["Health & armor"] = "Health & armor",
        ["Vest bought"] = "Vests",
        ["Hospital"] = "Hospital",
        ["Shop & food"] = "Other",
        ["Car costs"] = "Other",
        ["Taxi"] = "Other",
        ["Clothes & toys"] = "Other",
        ["Drugs"] = "Other",
        ["Unknown"] = "Other",
    }
    local BUCKETS = { "Guns", "Health & armor", "Vests", "Hospital", "Other" }

    -- what the People tab adds up
    local PEOPLE_KIND = { ["Pay given"] = "paid", ["Transfer out"] = "wired", ["Pay received"] = "got_paid", ["Transfer in"] = "got_wired" }
    local PEOPLE_LABEL = { paid = "Paid", wired = "Wired", got_paid = "Paid you", got_wired = "Wired you" }

    -------------------------------------------------------------------------------
    -- state
    -------------------------------------------------------------------------------

    local S = {
        ready = false,
        me = nil,              -- "Tay Forbes"
        bank = nil,            -- last known bank balance
        bank_time = nil,
        bank_src = nil,
        bank_live = false,     -- seen since you connected
        stats_owner = nil,     -- name on the /stats header line
        stats_owner_t = 0,
        stmt = nil,            -- payday statement being read
        dice_with = nil,
    }

    local POLL = { base = nil, cand = nil, cand_since = 0, seen = nil, seen_t = 0, guard_until = 0 }
    local MSGS = {}       -- recent server lines with a $ amount
    local PENDING = {}    -- cash changes waiting for their message

    local DB = { months = {}, version = 0, seq = 0 }
    local FIGHTS = { list = {}, cur = nil, wars = {}, ended = {}, dirty_at = nil }
    local SCAN = { done = {}, running = false, gen = 0 }
    local IMPORT = { next_at = 0, co = nil, status = nil, total = 0 } -- reading your chat logs back in (see "chat log import")
    local SUM = { version = -1, day = "" }

    local UI = {
        open = ffi.new("bool[1]", false),
        hud_check = ffi.new("bool[1]", false),
        auto_turf = ffi.new("bool[1]", true),
        search = ffi.new("char[128]"),
        note = ffi.new("char[256]"),
        fname = ffi.new("char[96]"),
        fnote = ffi.new("char[256]"),
        psearch = ffi.new("char[64]"),
        side = ffi.new("char[64]"),
        tab = "fights",
        months = {},
        rows = {}, rows_sig = nil, rows_in = 0, rows_out = 0,
        frows = {}, frows_sig = nil,
        prows = {}, prows_sig = nil,
        crows = nil, crows_sig = nil,
        cat_period = "month",
        people_period = "month",
        base_font = 14,
        icons = false,
        hud_ok = false,
        errors = 0,
    }

    local function is_me(name)
        if not S.me or not name then
            return false
        end
        return name == S.me or (name:gsub("_", " ")) == S.me
    end

    local function refresh_me()
        local ok, res, id = pcall(sampGetPlayerIdByCharHandle, PLAYER_PED)
        if ok and res then
            local ok2, nick = pcall(sampGetPlayerNickname, id)
            if ok2 and type(nick) == "string" and nick ~= "" then
                S.me = (nick:gsub("_", " "))
            end
        end
    end

    -------------------------------------------------------------------------------
    -- the log (one .jsonl file per month)
    -------------------------------------------------------------------------------

    local ENTRY_KEYS = { "id", "t", "amount", "account", "cash", "bank", "cat", "auto", "who", "fight", "msg", "note", "src" }

    local function month_file(key)
        return data_path(key .. ".jsonl")
    end

    local function clean_entry(e)
        if type(e) ~= "table" then
            return nil
        end
        local t, a = tonumber(e.t), tonumber(e.amount)
        if not t or not a then
            return nil
        end
        local out = { t = t, amount = a }
        out.id = (type(e.id) == "string" or type(e.id) == "number") and tostring(e.id) or new_id()
        out.account = e.account == "bank" and "bank" or "cash"
        out.cash = tonumber(e.cash)
        out.bank = tonumber(e.bank)
        out.cat = type(e.cat) == "string" and e.cat ~= "" and e.cat or "Unknown"
        out.auto = type(e.auto) == "string" and e.auto ~= "" and e.auto or out.cat
        out.who = type(e.who) == "string" and e.who ~= "" and e.who or nil
        out.fight = type(e.fight) == "string" and e.fight ~= "" and e.fight or nil
        out.msg = type(e.msg) == "string" and e.msg or ""
        out.note = type(e.note) == "string" and e.note ~= "" and e.note or nil
        out.src = e.src == "log" and "log" or nil -- "log": read back from your chat log, not seen live
        return out
    end

    local function load_month(key, yield)
        local m = DB.months[key]
        if m then
            return m
        end
        m = { key = key, list = {} }
        DB.months[key] = m
        local p = month_file(key)
        if not file_exists(p) and file_exists(p .. ".tmp") then
            os.rename(p .. ".tmp", p)
        end
        local f = io.open(p, "rb")
        if f then
            local n = 0
            for line in f:lines() do
                n = n + 1
                if line:find("%S") then
                    local ok, raw = pcall(json.decode, line)
                    local e = ok and clean_entry(raw)
                    if e and e.cat == "Unknown" and e.auto == "Unknown" and e.msg:find(CHARITY_MSG) then
                        -- logged before there was a Charity category: file it there now
                        e.cat, e.auto = "Charity", "Charity"
                        if e.note and e.note:find("no Charity category", 1, true) then
                            e.note = nil
                        end
                        m.dirty_at = os.clock()
                    end
                    if e then
                        DB.seq = DB.seq + 1
                        e._i = DB.seq
                        m.list[#m.list + 1] = e
                    else
                        m.bad = (m.bad or 0) + 1
                    end
                end
                if yield and n % 300 == 0 then
                    yield()
                end
            end
            f:close()
        end
        table.sort(m.list, function(a, b)
            if a.t ~= b.t then
                return a.t < b.t
            end
            return a._i < b._i
        end)
        DB.version = DB.version + 1
        return m
    end

    local function save_month(m)
        local lines = {}
        for i, e in ipairs(m.list) do
            lines[i] = json.encode(e, ENTRY_KEYS)
        end
        lines[#lines + 1] = ""
        local p = month_file(m.key)
        if m.bad and not m.bak_done then
            -- some lines couldn't be read; keep the original before rewriting it
            local old = read_file(p)
            if old then
                local f = io.open(p .. ".bak", "wb")
                if f then
                    f:write(old)
                    f:close()
                end
            end
            m.bak_done = true
        end
        local ok, err = write_file_atomic(p, table.concat(lines, "\n"))
        if ok then
            m.dirty_at = nil
            SCAN.done[m.key] = nil
        else
            report("save " .. m.key, err)
        end
    end

    local function db_add(e)
        local key = month_key(e.t)
        local m = DB.months[key] or load_month(key)
        DB.seq = DB.seq + 1
        e._i = DB.seq
        m.list[#m.list + 1] = e
        local f = io.open(month_file(key), "ab")
        if f then
            f:write(json.encode(e, ENTRY_KEYS), "\n")
            f:close()
        else
            m.dirty_at = os.clock() -- couldn't append (file busy); rewrite it later
        end
        DB.version = DB.version + 1
    end

    local function mark_dirty(e)
        local m = DB.months[month_key(e.t)]
        if m then
            m.dirty_at = os.clock()
        end
        DB.version = DB.version + 1
    end

    local function list_months()
        local out, seen = {}, {}
        pcall(function()
            local h, name = findFirstFile(HOST.dir .. SEP .. "*.jsonl")
            if h then
                while name do
                    local k = name:match("^(%d%d%d%d%-%d%d)%.jsonl$")
                    if k and not seen[k] then
                        out[#out + 1] = k
                        seen[k] = true
                    end
                    name = findNextFile(h)
                end
                findClose(h)
            end
        end)
        for k in pairs(DB.months) do
            if not seen[k] then
                out[#out + 1] = k
                seen[k] = true
            end
        end
        table.sort(out, function(a, b)
            return a > b
        end)
        return out
    end

    -------------------------------------------------------------------------------
    -- fights
    -------------------------------------------------------------------------------

    local fights_save_soon, fights_save_now, fights_load, fight_begin, fight_finish, fight_delete, guess_place, fight_on_line, fights_resume, fight_by_id

    do

        local FIGHT_KEYS = { "id", "place", "kind", "how", "start", "last", "finish", "result", "side", "enemy", "unknown_place",
            "manual", "spent", "deaths", "b", "note" }

        -- "Auto track every turf": every war on the server is watched, but one only becomes your fight when
        -- you're standing at it. Where a turf is comes from your own captures and /capture answers (saved in
        -- turfs.json); the area name on your radar is a second clue for turfs you never /captured.
        local TURF = { auto = true, spots = {}, dirty_at = nil, near = nil, next_check = 0 }
        FIGHTS.turf = TURF

        function TURF.load()
            TURF.auto, TURF.spots, TURF.near = true, {}, nil
            local s = read_file(data_path("turfs.json"))
            if not s then
                return
            end
            local ok, t = pcall(json.decode, s)
            if not ok or type(t) ~= "table" then
                report("turfs.json", t)
                return
            end
            TURF.auto = t.auto ~= false
            if type(t.spots) == "table" then
                for place, list in pairs(t.spots) do
                    if type(place) == "string" and type(list) == "table" then
                        local good = {}
                        for _, p in ipairs(list) do
                            if type(p) == "table" and tonumber(p[1]) and tonumber(p[2]) then
                                good[#good + 1] = { tonumber(p[1]), tonumber(p[2]), tonumber(p[3]) or 0 }
                            end
                        end
                        if #good > 0 then
                            TURF.spots[place] = good
                        end
                    end
                end
            end
        end

        function TURF.save_now()
            local ok, err = write_file_atomic(data_path("turfs.json"),
                json.encode({ version = 1, auto = TURF.auto, spots = TURF.spots }, { "version", "auto", "spots" }) .. "\n")
            if ok then
                TURF.dirty_at = nil
            else
                report("save turfs", err)
            end
        end

        function TURF.set_auto(on)
            TURF.auto = on and true or false
            TURF.near = nil
            TURF.dirty_at = os.clock()
        end

        -- your position, or nil inside a building (no turf is indoors) or when the game can't say
        local function my_pos()
            local ok, x, y, z = pcall(getCharCoordinates, PLAYER_PED)
            if not ok or type(x) ~= "number" or type(y) ~= "number" then
                return nil
            end
            local ok2, int = pcall(getActiveInterior)
            if ok2 and tonumber(int) and tonumber(int) ~= 0 then
                return nil
            end
            return x, y, tonumber(z) or 0
        end

        local function turf_norm(s)
            return tostring(s or ""):lower():gsub("^the ", ""):gsub("[^%w]", "")
        end

        -- you're definitely at this turf right now (your own capture, or the server answered your /capture)
        function TURF.learn(place)
            if not place then
                return
            end
            local x, y, z = my_pos()
            if not x then
                return
            end
            local list = TURF.spots[place] or {}
            for _, p in ipairs(list) do
                local dx, dy = p[1] - x, p[2] - y
                if dx * dx + dy * dy < C.TURF_SPOT_GAP * C.TURF_SPOT_GAP then
                    return
                end
            end
            list[#list + 1] = { math.floor(x * 10 + 0.5) / 10, math.floor(y * 10 + 0.5) / 10, math.floor(z * 10 + 0.5) / 10 }
            while #list > C.TURF_SPOTS do
                table.remove(list, 1)
            end
            TURF.spots[place] = list
            TURF.dirty_at = os.clock()
        end

        -- are you standing at this turf? near a spot you /captured from, or in the radar area of the same name
        function TURF.is_at(place)
            local x, y, z = my_pos()
            if not x then
                return false
            end
            local r2 = C.TURF_RADIUS * C.TURF_RADIUS
            for _, p in ipairs(TURF.spots[place] or {}) do
                local dx, dy = p[1] - x, p[2] - y
                if dx * dx + dy * dy <= r2 then
                    return true
                end
            end
            local ok, key = pcall(getNameOfInfoZone, x, y, z)
            if not ok or type(key) ~= "string" or key == "" then
                return false
            end
            local ok2, area = pcall(getGxtText, key)
            local a, t = turf_norm(ok2 and area or ""), turf_norm(place)
            return #a >= 5 and #t >= 5 and (t:find(a, 1, true) ~= nil or a:find(t, 1, true) ~= nil)
        end

        function fights_save_soon()
            FIGHTS.dirty_at = os.clock()
        end

        function fights_save_now()
            local parts = {}
            for i, f in ipairs(FIGHTS.list) do
                parts[i] = json.encode(f, FIGHT_KEYS)
            end
            local s = '{"version":1,"list":[\n' .. table.concat(parts, ",\n") .. "\n]}\n"
            local ok, err = write_file_atomic(data_path("fights.json"), s)
            if ok then
                FIGHTS.dirty_at = nil
            else
                report("save fights", err)
            end
        end

        function fights_load()
            safe("turfs.json", TURF.load)
            local s = read_file(data_path("fights.json"))
            if not s then
                return
            end
            local ok, t = pcall(json.decode, s)
            if not ok or type(t) ~= "table" or type(t.list) ~= "table" then
                report("fights.json", t)
                return
            end
            for _, f in ipairs(t.list) do
                if type(f) == "table" and type(f.id) == "string" and tonumber(f.start) then
                    f.start = tonumber(f.start)
                    f.last = tonumber(f.last) or f.start
                    f.finish = tonumber(f.finish)
                    f.place = type(f.place) == "string" and f.place ~= "" and f.place or "Fight"
                    f.spent = tonumber(f.spent) or 0
                    f.deaths = tonumber(f.deaths) or 0
                    if type(f.b) ~= "table" then
                        f.b = {}
                    end
                    FIGHTS.list[#FIGHTS.list + 1] = f
                end
            end
        end

        local function fight_totals(f)
            local spent, deaths, b = 0, 0, {}
            for _, m in pairs(DB.months) do
                for _, e in ipairs(m.list) do
                    if e.fight == f.id and e.account == "cash" and e.amount < 0 then
                        local bk = FIGHT_BUCKET[e.cat]
                        if bk then
                            spent = spent - e.amount
                            b[bk] = (b[bk] or 0) - e.amount
                        end
                        if e.cat == "Hospital" then
                            deaths = deaths + 1
                        end
                    end
                end
            end
            f.spent, f.deaths, f.b = spent, deaths, b
        end

        local function fight_remove(f)
            for i = #FIGHTS.list, 1, -1 do
                if FIGHTS.list[i] == f then
                    table.remove(FIGHTS.list, i)
                end
            end
            if FIGHTS.cur == f then
                FIGHTS.cur = nil
            end
            if UI.sel_fight == f then
                UI.sel_fight = nil
            end
        end

        function fight_begin(place, kind, how, extra)
            local now = os.time()
            local f = { id = new_id(), place = place or "Fight", kind = kind or "turf", how = how, start = now, last = now,
                side = HOST.settings.side, spent = 0, deaths = 0, b = {} }
            if extra then
                for k, v in pairs(extra) do
                    f[k] = v
                end
            end
            FIGHTS.cur = f
            FIGHTS.list[#FIGHTS.list + 1] = f
            while #FIGHTS.list > 1000 do
                table.remove(FIGHTS.list, 1)
            end
            fights_save_soon()
            DB.version = DB.version + 1
            return f
        end

        function fight_finish(result, at)
            local f = FIGHTS.cur
            if not f then
                return
            end
            FIGHTS.cur = nil
            f.finish = at or os.time()
            f.result = result
            fight_totals(f)
            if f.spent <= 0 and not f.manual then
                fight_remove(f) -- nothing spent: not worth a row
            end
            fights_save_soon()
            DB.version = DB.version + 1
        end

        function fight_delete(f)
            for _, m in pairs(DB.months) do
                for _, e in ipairs(m.list) do
                    if e.fight == f.id then
                        e.fight = nil
                        m.dirty_at = os.clock()
                    end
                end
            end
            fight_remove(f)
            fights_save_soon()
            DB.version = DB.version + 1
        end

        local function learn_side(fam)
            if fam and fam ~= "" and HOST.settings.side ~= fam then
                HOST.settings.side = fam
                save_settings_soon()
            end
        end

        local function newest_war(filter)
            local best, best_t
            local cutoff = os.time() - C.WAR_MEMORY
            for place, w in pairs(FIGHTS.wars) do
                if w.t >= cutoff and (not filter or filter(w)) and (not best_t or w.t > best_t) then
                    best, best_t = place, w.t
                end
            end
            return best
        end

        local function note_war(place, fam, capper)
            local w = FIGHTS.wars[place]
            if not w or w.fam ~= fam then
                FIGHTS.wars[place] = { t = os.time(), fam = fam, capper = capper, kind = "turf" }
            else
                w.capper = capper
            end
        end

        local function on_war_start(who, place, fam, kind)
            FIGHTS.wars[place] = { t = os.time(), fam = fam, capper = who, kind = kind }
            local cur = FIGHTS.cur
            if is_me(who) then
                learn_side(fam)
                TURF.learn(place)
                if cur and cur.place ~= place and not cur.unknown_place then
                    fight_finish("You moved on to " .. place)
                    cur = nil
                end
                if cur then
                    cur.place, cur.unknown_place, cur.kind, cur.how = place, nil, kind, "me"
                    cur.last = os.time()
                    fights_save_soon()
                else
                    fight_begin(place, kind, "me")
                end
            end
            -- anyone else's war (your side's too) only becomes your fight once you're at it: see TURF.tick
        end

        local function on_war_end(place, fam, kind)
            FIGHTS.wars[place] = nil
            FIGHTS.ended[place] = { t = os.time(), fam = fam, kind = kind }
            local cur = FIGHTS.cur
            if cur and cur.place == place then
                fight_finish(fam == HOST.settings.side and "Captured" or ("Lost to " .. fam))
            end
        end

        local function on_turf_row(place, capper, fam)
            note_war(place, fam, capper)
            local cur = FIGHTS.cur
            if is_me(capper) then
                learn_side(fam)
                if not cur then
                    fight_begin(place, "turf", "me")
                    return
                end
                if cur.place == place then
                    cur.last = os.time()
                end
            end
            if cur and cur.unknown_place then
                if (cur.enemy and fam == cur.enemy) or (not cur.enemy and fam == HOST.settings.side) then
                    cur.place, cur.unknown_place = place, nil
                    fights_save_soon()
                end
            end
        end

        -- the server's answers to /capture: you are standing in a turf that is being fought over
        local HERE_LINES = {
            "^Your gang is already attempting to capture this turf",
            "^You can not capture this turf when",
            "^This turf is not ready for takeover yet",
            "^You can't capture while",
            "^You cannot capture while",
        }

        local function newest_ended()
            local best, best_t
            local cutoff = os.time() - 15 * 60
            for place, w in pairs(FIGHTS.ended) do
                if w.t >= cutoff and w.kind ~= "point" and (not best_t or w.t > best_t) then
                    best, best_t = place, w.t
                end
            end
            return best
        end

        -- which turf the server means when it answers /capture without naming it (points never answer /capture)
        function guess_place(enemy, cooldown)
            if enemy then
                local place = newest_war(function(w)
                    return w.kind ~= "point" and w.fam == enemy
                end)
                if place then
                    return place
                end
            end
            if cooldown then
                return newest_ended() -- "not ready for takeover": nobody is fighting here, it was just taken
            end
            return newest_war(function(w)
                return w.kind ~= "point" and w.fam == HOST.settings.side
            end) or newest_war(function(w)
                return w.kind ~= "point"
            end)
        end

        local function cooldown_line(text)
            return text:find("not ready for takeover", 1, true) ~= nil
        end

        -- the only turf war going on right now, or nil when there are none or several
        local function lone_war()
            local one
            local cutoff = os.time() - C.WAR_MEMORY
            for place, w in pairs(FIGHTS.wars) do
                if w.t >= cutoff and w.kind ~= "point" then
                    if one then
                        return nil
                    end
                    one = place
                end
            end
            return one
        end

        local function on_here(text)
            local enemy = text:match("when %d+ or more (.-) are still present")
            local cur = FIGHTS.cur
            local now = os.time()
            local place = guess_place(enemy, text:find("not ready for takeover", 1, true) ~= nil)
            -- the spot is only saved when there's no doubt which turf this is (one war going on)
            if place and not (cooldown_line(text)) and lone_war() == place then
                TURF.learn(place)
            end
            if cur then
                if (cur.how == "side" or cur.how == "there") and place and place ~= cur.place then
                    -- you were counted at another war; this is a different fight
                    fight_finish(cur.how == "there" and ("You moved on to " .. place) or "You didn't join")
                    cur = nil
                else
                    cur.how = (cur.how == "side" or cur.how == "there") and "here" or cur.how
                    cur.last = now
                    if enemy and not cur.enemy then
                        cur.enemy = enemy
                    end
                    if cur.unknown_place and place then
                        cur.place, cur.unknown_place = place, nil
                    end
                    fights_save_soon()
                    return
                end
            end
            fight_begin(place or "Turf (name not seen yet)", "turf", "here", { unknown_place = place == nil or nil, enemy = enemy })
        end

        function fight_on_line(text)
            local who, place, fam = text:match("^(.-) is attempting to take control of (.-) for (.-) %(%d+ minutes? remaining%)%.?$")
            if who then
                on_war_start(who, place, fam, "turf")
                return true
            end
            who, place, fam = text:match("^(.-) is attempting to take over of the (.-) for (.-), they'll own it in %d+ minutes?%.?$")
            if who then
                on_war_start(who, place, fam, "point")
                return true
            end
            who, place, fam = text:match("^(.-) has taken control of (.-) for (.-)%.$")
            if who then
                local point = place:find("^the ") ~= nil -- points are "the Drug Factory", turfs have no "the"
                on_war_end((place:gsub("^the ", "")), fam, point and "point" or "turf")
                return true
            end
            local row_place, capper, row_fam = text:match("^%* (.-) | Capper: (.-) | %a+: (.-) | Time left")
            if row_place then
                on_turf_row(row_place, capper, row_fam)
                return true
            end
            for _, p in ipairs(HERE_LINES) do
                if text:find(p) then
                    on_here(text)
                    return true
                end
            end
            return false
        end

        function TURF.tick()
            local c = os.clock()
            if TURF.dirty_at and c - TURF.dirty_at > 2 then
                TURF.save_now()
            end
            if not TURF.auto or FIGHTS.cur then
                TURF.near = nil
                return
            end
            if c < TURF.next_check then
                return
            end
            TURF.next_check = c + 1
            local cutoff = os.time() - C.WAR_MEMORY
            local found, found_w
            for place, w in pairs(FIGHTS.wars) do
                if w.t >= cutoff and (not found_w or w.t > found_w.t) and TURF.is_at(place) then
                    found, found_w = place, w
                end
            end
            if not found then
                TURF.near = nil
            elseif not TURF.near or TURF.near.place ~= found then
                TURF.near = { place = found, since = c }
            elseif c - TURF.near.since >= C.TURF_DWELL then
                TURF.near = nil
                local enemy = found_w.fam ~= HOST.settings.side and found_w.fam or nil
                fight_begin(found, found_w.kind or "turf", "there", { enemy = enemy })
            end
        end

        function fights_resume()
            local now = os.time()
            for i = #FIGHTS.list, 1, -1 do
                local f = FIGHTS.list[i]
                if not f.finish then
                    if not FIGHTS.cur and now - (f.last or f.start) <= C.FIGHT_IDLE_MIN * 60 then
                        FIGHTS.cur = f
                    else
                        f.finish = f.last or f.start
                        f.result = f.result or "Ended (game closed)"
                        if (f.spent or 0) <= 0 and not f.manual then
                            table.remove(FIGHTS.list, i)
                        end
                        fights_save_soon()
                    end
                end
            end
        end

        function fight_by_id(id)
            if not id then
                return nil
            end
            for i = #FIGHTS.list, 1, -1 do
                if FIGHTS.list[i].id == id then
                    return FIGHTS.list[i]
                end
            end
            return nil
        end
    end

    -------------------------------------------------------------------------------
    -- entries
    -------------------------------------------------------------------------------

    local function set_bank(v, src)
        S.bank, S.bank_time, S.bank_src, S.bank_live = v, os.time(), src, true
    end

    local function add_entry(e)
        e.t = e.t or os.time()
        e.id = e.id or new_id()
        e.auto = e.auto or e.cat
        e.msg = e.msg or ""
        local f = FIGHTS.cur
        if f and e.account == "cash" then
            e.fight = f.id
            if e.amount < 0 and FIGHT_BUCKET[e.cat] then
                f.last = os.time()
            end
        end
        db_add(e)
        return e
    end

    local function add_bank_entry(amount, cat, msg, who)
        local after
        if S.bank then
            S.bank = S.bank + amount
            after = S.bank
        end
        return add_entry({ account = "bank", amount = amount, cat = cat, msg = msg, who = who, bank = after })
    end

    local function set_category(e, cat)
        if e.cat == cat then
            return
        end
        e.cat = cat
        mark_dirty(e)
    end

    local function set_note(e, text)
        text = trim(text or "")
        e.note = text ~= "" and text or nil
        mark_dirty(e)
    end

    -- a withdraw or deposit we couldn't read shows up as an unknown cash change of the opposite amount
    local function find_recent_unknown_cash(amount, secs)
        local m = DB.months[month_key(os.time())]
        if not m then
            return nil
        end
        local cutoff = os.time() - secs
        for i = #m.list, 1, -1 do
            local e = m.list[i]
            if e.t < cutoff then
                break
            end
            if e.account == "cash" and e.cat == "Unknown" and e.auto == "Unknown" and e.amount == amount then
                return e
            end
        end
        return nil
    end

    local function bank_seen(value, src)
        if S.bank_live and S.bank and value ~= S.bank and not S.stmt then
            local diff = value - S.bank
            local e = find_recent_unknown_cash(-diff, 600)
            if e then
                e.cat = OWN_MOVE
                mark_dirty(e)
            else
                add_bank_entry(diff, "Unknown", "Bank balance changed by " .. signed(diff) .. " with no message (seen in " .. src .. ")")
            end
        end
        set_bank(value, src)
    end

    -------------------------------------------------------------------------------
    -- materials and drugs: what you have of each, every change and why
    -------------------------------------------------------------------------------
    -- Read only from server lines and /stats ("(Materials: N) - (Pot: N) - (Crack: N)"). Each line that says what
    -- changed adds an entry. When /stats shows a different amount than the lines added up to, the difference is logged
    -- too ("Unknown", or "While off" for the first /stats after you load in), so the amounts always end up right.
    -- Files: items-YYYY-MM.jsonl (one line per change) and items.json (what you had at the last change).

    local ITEMS = {
        NAMES = { mats = "Materials", pot = "Pot", crack = "Crack" },
        ORDER = { "mats", "pot", "crack" },
        CATS = { "Used", "Given", "Received", "Bought", "Sold", "Got mats", "Made guns", "Crafted", "Gift", "Storage", "Taken",
            "Unknown", "While off" },
        KEYS = { "id", "t", "item", "n", "after", "cat", "auto", "who", "msg", "note" },
        months = {},          -- "2026-12" -> { key, list }
        bal = {},             -- what you have now (nil until a /stats or items.json says)
        bal_t = nil,
        bal_src = nil,
        live = false,         -- a /stats was seen since you loaded in
        hints = {},           -- your own lines about mats / pot / crack that no rule matched (shown with an Unknown change)
        reason = {},          -- item -> { cat, msg, t }: a line said why, but not how much (e.g. you made a gun)
        version = 0,
        seq = 0,
        dirty_at = nil,       -- items.json needs saving
        sum = nil, sum_sig = nil,
    }

    do

        local I = ITEMS

        local function file_of(key)
            return data_path("items-" .. key .. ".jsonl")
        end

        -- "grams of crack", "Crack", "materials", "mats" -> "crack" / "pot" / "mats" (material packages aren't materials)
        function I.item_of(s)
            s = " " .. tostring(s or ""):lower() .. " "
            if s:find("package", 1, true) then
                return nil
            end
            if s:find("crack", 1, true) then
                return "crack"
            elseif s:find("%f[%a]pot%f[%A]") then
                return "pot"
            elseif s:find("material", 1, true) or s:find("%f[%a]mats%f[%A]") then
                return "mats"
            end
            return nil
        end

        local function clean(e)
            if type(e) ~= "table" then
                return nil
            end
            local t, n = tonumber(e.t), tonumber(e.n)
            if not t or not n or not I.NAMES[e.item] then
                return nil
            end
            local out = { t = t, n = n, item = e.item }
            out.id = (type(e.id) == "string" or type(e.id) == "number") and tostring(e.id) or new_id()
            out.after = tonumber(e.after)
            out.cat = type(e.cat) == "string" and e.cat ~= "" and e.cat or "Unknown"
            out.auto = type(e.auto) == "string" and e.auto ~= "" and e.auto or out.cat
            out.who = type(e.who) == "string" and e.who ~= "" and e.who or nil
            out.msg = type(e.msg) == "string" and e.msg or ""
            out.note = type(e.note) == "string" and e.note ~= "" and e.note or nil
            return out
        end

        function I.load_month(key)
            local m = I.months[key]
            if m then
                return m
            end
            m = { key = key, list = {} }
            I.months[key] = m
            local p = file_of(key)
            if not file_exists(p) and file_exists(p .. ".tmp") then
                os.rename(p .. ".tmp", p)
            end
            local f = io.open(p, "rb")
            if f then
                for line in f:lines() do
                    if line:find("%S") then
                        local ok, raw = pcall(json.decode, line)
                        local e = ok and clean(raw)
                        if e then
                            I.seq = I.seq + 1
                            e._i = I.seq
                            m.list[#m.list + 1] = e
                        else
                            m.bad = true
                        end
                    end
                end
                f:close()
            end
            table.sort(m.list, function(a, b)
                if a.t ~= b.t then
                    return a.t < b.t
                end
                return a._i < b._i
            end)
            I.version = I.version + 1
            return m
        end

        function I.save_month(m)
            local lines = {}
            for i, e in ipairs(m.list) do
                lines[i] = json.encode(e, I.KEYS)
            end
            lines[#lines + 1] = ""
            local p = file_of(m.key)
            if m.bad and not m.bak_done then
                local old = read_file(p)
                local f = old and io.open(p .. ".bak", "wb")
                if f then
                    f:write(old)
                    f:close()
                end
                m.bak_done = true
            end
            local ok, err = write_file_atomic(p, table.concat(lines, "\n"))
            if ok then
                m.dirty_at = nil
            else
                report("save items " .. m.key, err)
            end
        end

        function I.save_state()
            local ok, err = write_file_atomic(data_path("items.json"),
                json.encode({ mats = I.bal.mats, pot = I.bal.pot, crack = I.bal.crack, t = I.bal_t, src = I.bal_src }))
            if ok then
                I.dirty_at = nil
            else
                report("save items.json", err)
            end
        end

        function I.load()
            I.months, I.bal, I.hints, I.reason = {}, {}, {}, {}
            I.bal_t, I.bal_src, I.live, I.dirty_at, I.sum_sig = nil, nil, false, nil, nil
            local s = read_file(data_path("items.json"))
            local ok, st = pcall(json.decode, s or "")
            if ok and type(st) == "table" then
                for _, k in ipairs(I.ORDER) do
                    I.bal[k] = tonumber(st[k])
                end
                I.bal_t, I.bal_src = tonumber(st.t), type(st.src) == "string" and st.src or nil
            end
            local ck = month_key(os.time())
            I.load_month(prev_month_key(ck))
            I.load_month(ck)
        end

        function I.months_list()
            local out, seen = {}, {}
            pcall(function()
                local h, name = findFirstFile(HOST.dir .. SEP .. "items-*.jsonl")
                if h then
                    while name do
                        local k = name:match("^items%-(%d%d%d%d%-%d%d)%.jsonl$")
                        if k and not seen[k] then
                            out[#out + 1] = k
                            seen[k] = true
                        end
                        name = findNextFile(h)
                    end
                    findClose(h)
                end
            end)
            for k in pairs(I.months) do
                if not seen[k] then
                    out[#out + 1] = k
                end
            end
            table.sort(out, function(a, b)
                return a > b
            end)
            return out
        end

        -- one change: n is signed (+ came in, - went out)
        function I.add(item, n, cat, msg, who)
            if not I.NAMES[item] or not n or n == 0 then
                return nil
            end
            if I.bal[item] then
                I.bal[item] = math.max(0, I.bal[item] + n)
                I.bal_t, I.bal_src = os.time(), "chat"
                I.dirty_at = I.dirty_at or os.clock()
            end
            local e = { id = new_id(), t = os.time(), item = item, n = n, after = I.bal[item], cat = cat, auto = cat, who = who, msg = msg or "" }
            local key = month_key(e.t)
            local m = I.months[key] or I.load_month(key)
            I.seq = I.seq + 1
            e._i = I.seq
            m.list[#m.list + 1] = e
            local f = io.open(file_of(key), "ab")
            if f then
                f:write(json.encode(e, I.KEYS), "\n")
                f:close()
            else
                m.dirty_at = os.clock()
            end
            I.version = I.version + 1
            return e
        end

        function I.set_category(e, cat)
            if e.cat == cat then
                return
            end
            e.cat = cat
            local m = I.months[month_key(e.t)]
            if m then
                m.dirty_at = os.clock()
            end
            I.version = I.version + 1
        end

        -- /stats: the real amounts. Anything the lines didn't explain is logged as its own change.
        function I.stats(have)
            local first = not I.live
            local changed = false
            I.live = true
            for _, item in ipairs(I.ORDER) do
                local v = have[item]
                local old = I.bal[item]
                if v and old and v ~= old then
                    local diff = v - old
                    local r = I.reason[item]
                    local cat, msg
                    if first then
                        cat = "While off"
                        msg = "Changed while the tracker wasn't running (" .. commas(old) .. " before, /stats now shows " .. commas(v) .. ")"
                    elseif r and os.clock() - r.t < 600 and (r.sign == 0 or r.sign * diff > 0) then
                        cat, msg = r.cat, r.msg
                    else
                        cat = "Unknown"
                        msg = "No message explained it (/stats showed " .. commas(v) .. ", expected " .. commas(old) .. ")"
                        local seen = {}
                        for _, h in ipairs(I.hints) do
                            if os.clock() - h.t < 600 and (h.item == item or h.item == nil) then
                                seen[#seen + 1] = h.text
                            end
                        end
                        if #seen > 0 then
                            msg = msg .. ". Lines just before: " .. table.concat(seen, " | ")
                        end
                    end
                    I.bal[item] = old -- I.add moves it on to v
                    I.add(item, diff, cat, msg)
                end
                if v and v ~= old then
                    I.bal[item] = v
                    changed = true
                end
                I.reason[item] = nil
            end
            I.hints = {}
            if changed or I.bal_src ~= "/stats" then
                I.dirty_at = I.dirty_at or os.clock()
            end
            I.bal_t, I.bal_src = os.time(), "/stats"
        end

        local function n_of(s)
            return tonumber((tostring(s or ""):gsub(",", "")))
        end

        -- lines that mention mats / pot / crack but are about someone else (or only show what they have)
        local NOISE = { " says", " shouts", " whispers", "^%*%* ", "^%(%(", "^Advertisement", "^News:", "^SMS:", "^HQ:", "has used some",
            "take over", "taken control", "available for capture", "Capper:", "^%d[%d,]* grams of", "^%d[%d,]* materials%.$",
            "Gunlocker", "too stoned", "must wait", "don't have any", "USAGE:", "^%*%*%*", "^%[", "Level %d+ Player", "Helper " }

        -- known lines: each returns item, signed amount, category, who (Seen in your chat logs unless marked "guess")
        local RULES = {
            -- seen: " You used 2 grams of crack!"
            { "^You used ([%d,]+) grams? of (%a+)!", function(a, w) return I.item_of(w), -n_of(a), "Used" end },
            -- seen: "You have given Minho Yang 5 Crack."
            { "^You have given (.-) ([%d,]+) (%a+)%.?$", function(who, a, w) return I.item_of(w), -n_of(a), "Given", who end },
            -- seen: "You have withdrawn 500 grams of crack from your house safe."
            { "^You have withdrawn ([%d,]+) (.-) from (.-)%.?$", function(a, w, from) return I.item_of(w), n_of(a), "Storage", from end },
            -- seen: "As this is your first paycheck of the day you have received a random gift. You have received 5 grams of pot!"
            { "random gift%. You have received ([%d,]+) (.-)!", function(a, w) return I.item_of(w), n_of(a), "Gift" end },
            -- seen in Forbes's Auto Get Mats: "The factory gave you N materials for your delivery, ..."
            { "^The factory gave you ([%d,]+) materials", function(a) return "mats", n_of(a), "Got mats" end },
            -- guesses
            { "^(.-) has given you ([%d,]+) (%a+)%.?$", function(who, a, w) return I.item_of(w), n_of(a), "Received", who end },
            { "^You have received ([%d,]+) (.-) from (.-)%.?$", function(a, w, who) return I.item_of(w), n_of(a), "Received", who end },
            { "^You have deposited ([%d,]+) (.-) in[t]?o? (.-)%.?$", function(a, w, to) return I.item_of(w), -n_of(a), "Storage", to end },
            { "^You have put ([%d,]+) (.-) in[t]?o? (.-)%.?$", function(a, w, to) return I.item_of(w), -n_of(a), "Storage", to end },
            { "^You have stored ([%d,]+) (.-) in[t]?o? (.-)%.?$", function(a, w, to) return I.item_of(w), -n_of(a), "Storage", to end },
            { "^You have taken ([%d,]+) (.-) from (.-)%.?$", function(a, w, from) return I.item_of(w), n_of(a), "Storage", from end },
            { "^%* You bought ([%d,]+) (.-) for %$[%d,]+ from (.-)%.?$", function(a, w, who) return I.item_of(w), n_of(a), "Bought", who end },
            { "^You have bought ([%d,]+) (.-) for %$", function(a, w) return I.item_of(w), n_of(a), "Bought" end },
            { "^%* You sold ([%d,]+) (.-) to (.-) for %$", function(a, w, who) return I.item_of(w), -n_of(a), "Sold", who end },
            { "^You have sold ([%d,]+) (.-) to (.-) for %$", function(a, w, who) return I.item_of(w), -n_of(a), "Sold", who end },
            { "^You have sold ([%d,]+) (.-) for %$", function(a, w) return I.item_of(w), -n_of(a), "Sold" end },
        }

        -- lines that say why something changed but not by how much: the next /stats gives the amount
        -- seen: "* Moe Abdul Hak created a Gun from Materials, and hands it to himself." (yours when the name is yours)
        local REASONS = {
            { "^%* (.-) created a (.-) from Materials", function(who) return is_me(who) and "mats", "Made guns", -1 end },
            { "^You have crafted ", function() return "mats", "Crafted", -1 end },                          -- guess
            { "^%* (.-) crafts? ", function(who) return is_me(who) and "mats", "Crafted", -1 end },           -- guess
            { "^(.-) has taken (.-) from you", function(_, what) return I.item_of(what), "Taken", -1 end },   -- guess
            { "^(.-confiscat.*)$", function(line) return I.item_of(line), "Taken", -1 end },                  -- guess
        }

        -- returns true when the line was about mats / pot / crack
        function I.on_line(text)
            -- /stats (only your own: the header line before it has your name)
            local m_s, p_s, c_s = text:match("%(Materials: ([%d,]+)%) %- %(Pot: ([%d,]+)%) %- %(Crack: ([%d,]+)%)")
            if m_s then
                if is_me(S.stats_owner) and os.clock() - (S.stats_owner_t or 0) < 3 then
                    I.stats({ mats = n_of(m_s), pot = n_of(p_s), crack = n_of(c_s) })
                end
                return true
            end
            if not I.item_of(text) and not text:find("created a ", 1, true) and not text:find("craft", 1, true) then
                return false
            end
            local gift = text:match("^DIAMOND DONATOR GIFT: (.+)$")
            if gift then
                -- seen: "DIAMOND DONATOR GIFT: 5 pot & 4 crack", "DIAMOND DONATOR GIFT: 200 materials"
                for a, w in gift:gmatch("([%d,]+) (%a+)") do
                    I.add(I.item_of(w), n_of(a), "Gift", text)
                end
                return true
            end
            for _, r in ipairs(RULES) do
                local caps = { text:match(r[1]) }
                if caps[1] then
                    local item, n, cat, who = r[2](unpack(caps))
                    if item and n and n ~= 0 then
                        I.add(item, n, cat, text, who and trim(who:gsub("%(player: %d+%)", "")) or nil)
                        return true
                    end
                end
            end
            for _, r in ipairs(REASONS) do
                local caps = { text:match(r[1]) }
                if caps[1] then
                    local item, cat, sign = r[2](unpack(caps))
                    if item then
                        I.reason[item] = { cat = cat, msg = text, sign = sign, t = os.clock() }
                        return true
                    end
                end
            end
            for _, p in ipairs(NOISE) do
                if text:find(p) then
                    return false
                end
            end
            if text:find("%d") and I.item_of(text) then
                local h = I.hints
                h[#h + 1] = { text = text, item = I.item_of(text), t = os.clock() }
                if #h > 5 then
                    table.remove(h, 1)
                end
            end
            return false
        end

        function I.tick()
            local c = os.clock()
            for _, m in pairs(I.months) do
                if m.dirty_at and c - m.dirty_at > 2 then
                    I.save_month(m)
                end
            end
            if I.dirty_at and c - I.dirty_at > 2 then
                I.save_state()
            end
        end

        function I.save_all()
            for _, m in pairs(I.months) do
                if m.dirty_at then
                    I.save_month(m)
                end
            end
            if I.dirty_at then
                I.save_state()
            end
        end

        -- totals for today / this week / this month: per item, and per reason ("Storage" moves aren't counted in or out)
        function I.totals()
            local now = os.time()
            local sig = I.version .. "|" .. os.date("%Y-%m-%d", now)
            if sig == I.sum_sig and I.sum then
                return I.sum
            end
            local ck = month_key(now)
            if not I.months[ck] then
                I.load_month(ck)
            end
            if not I.months[prev_month_key(ck)] then
                I.load_month(prev_month_key(ck))
            end
            local starts = { today = day_start(now), week = week_start(now), month = month_start(now) }
            local sum = {}
            for p in pairs(starts) do
                sum[p] = { items = {}, cats = {} }
                for _, k in ipairs(I.ORDER) do
                    sum[p].items[k] = { inn = 0, out = 0 }
                end
            end
            for _, m in pairs(I.months) do
                for _, e in ipairs(m.list) do
                    for p, t0 in pairs(starts) do
                        if e.t >= t0 then
                            local s = sum[p]
                            local c = s.cats[e.cat]
                            if not c then
                                c = { mats = 0, pot = 0, crack = 0 }
                                s.cats[e.cat] = c
                            end
                            c[e.item] = c[e.item] + e.n
                            if e.cat ~= "Storage" then
                                local it = s.items[e.item]
                                if e.n > 0 then
                                    it.inn = it.inn + e.n
                                else
                                    it.out = it.out - e.n
                                end
                            end
                        end
                    end
                end
            end
            I.sum, I.sum_sig = sum, sig
            return sum
        end
    end

    -------------------------------------------------------------------------------
    -- reading server messages
    -------------------------------------------------------------------------------

    local item_cat, keyword_cat, on_chat, on_dialog

    do

        local GUN_WORDS = { "deagle", "desert eagle", "sniper", "spas", "shotgun", "mp5", "%f[%w]m4", "ak%-?47", "%f[%w]ak%f[%W]",
            "uzi", "%f[%w]tec", "colt", "9mm", "pistol", "rifle", "weapon", "silenced", "sawn", "minigun", "rocket", "%f[%w]rpg",
            "grenade", "molotov", "knife", "katana", "chainsaw", "%f[%w]bat%f[%W]", "golf club", "nightstick", "shovel",
            "pool cue", "%f[%w]cane%f[%W]", "flamethrower", "%f[%w]gun", "ammo" }

        local ITEM_CATS = {
            { "Health & armor", { "health", "armou?r", "kevlar", "%f[%w]vest" } },
            { "Guns", GUN_WORDS },
            { "Drugs", { "%f[%w]pot%f[%W]", "crack", "gram", "drug", "cocaine", "weed" } },
            { "Materials", { "material", "%f[%w]mats%f[%W]" } },
            { "House", { "house", "property", "apartment" } },
            { "Vehicle", { "vehicle", "%f[%w]car%f[%W]", "bike", "boat", "helicopter" } },
            { "Clothes & toys", { "skin", "clothes", "%f[%w]hat%f[%W]", "glasses", "%f[%w]toy", "helmet", "beret", "hair", "mask" } },
        }

        function item_cat(item, default)
            local s = " " .. tostring(item or ""):lower() .. " "
            for _, group in ipairs(ITEM_CATS) do
                for _, p in ipairs(group[2]) do
                    if s:find(p) then
                        return group[1]
                    end
                end
            end
            return default
        end

        -- for lines we don't know: guess from the words (pairs are {money in, money out})
        local KEYWORDS = {
            { "hospital", "Hospital" }, { "medical", "Hospital" },
            { "%f[%a]taxi", "Taxi" },
            { "%f[%a]fined?%f[%A]", "Fines & tickets" }, { "ticket", "Fines & tickets" },
            { "advert", "Ads" }, { "charit", "Charity" }, { "donat", "Charity" },
            { "%f[%a]rent%f[%A]", "Rent" }, { "%f[%a]tax%f[%A]", "Tax" },
            { "repair", "Car costs" }, { "fuel", "Car costs" }, { "nitrous", "Car costs" },
            { "%f[%a]bet%f[%A]", { "Dice won", "Dice lost" } }, { "dice", { "Dice won", "Dice lost" } },
            { "protection", { "Vest sold", "Vest bought" } }, { "bodyguard", { "Vest sold", "Vest bought" } },
            { "material", "Materials" }, { "%f[%a]mats%f[%A]", "Materials" },
            { "%f[%a]pot%f[%A]", "Drugs" }, { "crack", "Drugs" }, { "drug", "Drugs" }, { "gram", "Drugs" },
            { "house", "House" }, { "property", "House" },
            { "vehicle", "Vehicle" }, { "dealership", "Vehicle" },
            { "wire", { "Transfer in", "Transfer out" } }, { "transfer", { "Transfer in", "Transfer out" } },
            { "deliver", "Job pay" }, { "shipment", "Job pay" }, { "earned", "Job pay" }, { "salary", "Job pay" },
            { "%f[%a]sold%f[%A]", "Sales" },
            { "%f[%a]pa[iy]", { "Pay received", "Pay given" } }, { "%f[%a]sent%f[%A]", { "Pay received", "Pay given" } },
            { "bought", "Shop & food" }, { "purchase", "Shop & food" },
        }

        function keyword_cat(text, sign)
            local lc = text:lower()
            for _, kw in ipairs(KEYWORDS) do
                if lc:find(kw[1]) then
                    local c = kw[2]
                    if type(c) == "table" then
                        return sign > 0 and c[1] or c[2]
                    end
                    return c
                end
            end
            return "Unknown"
        end

        -- lines that mention money but aren't about yours (chat, ads, other players, help answers)
        local NOT_MINE = { " says:", " says %(", " shouts:", " whispers:", "^%*%* ", "^%(%(", "^SMS:", "^Advertisement:", "^News:",
            "Level %d+ Player", " Helper ", "rolls two dices", "rolls a dice", "wants to ", "offered ", "Are you sure",
            "Turf Info", "Capper:", "^HQ:", "Gunlocker", "^Vehicle registration", "generous amount", "Total wealth",
            "Respect points", "Amount: %$", "Don't go below", "^%[", "Hosting ", "^%d+%. " }

        local function not_mine(text)
            for _, p in ipairs(NOT_MINE) do
                if text:find(p) then
                    return true
                end
            end
            if text:find("^AdmCmd:") and not (S.me and text:find(S.me, 1, true)) then
                return true
            end
            return false
        end

        local function rule(cat, sign)
            return function(a, who)
                return { amount = num(a), sign = sign, cat = cat, who = who }
            end
        end

        -- known lines. Each returns { amount, sign (+1 in / -1 out), cat, who }.
        -- Seen in your logs unless marked "guess".
        local RULES = {
            { "^%u+ DONATOR: You have purchased (.-) for %$([%d,]+)", function(item, a)
                return { amount = num(a), sign = -1, cat = item_cat(item, "Guns") }
            end },
            { "^%* You have purchased (.-) for %$([%d,]+) %(Slot", function(_, a)
                return { amount = num(a), sign = -1, cat = "Clothes & toys" }
            end },
            { "^You have purchased (.-) for %$([%d,]+)", function(item, a)
                return { amount = num(a), sign = -1, cat = item_cat(item, "Shop & food") }
            end },
            { "^You have bought (.-) for %$([%d,]+)", function(item, a)
                local n = num(a)
                return { amount = n, sign = -1, cat = item_cat(item, n >= 25000 and "Vehicle" or "Shop & food") }
            end },
            { "^%* You bought the (.-) for %$([%d,]+), from (.-)%.", function(_, a, who)
                return { amount = num(a), sign = -1, cat = "Vehicle", who = who }
            end },
            { "^%* You bought (.-) for %$([%d,]+)", function(item, a)
                return { amount = num(a), sign = -1, cat = item_cat(item, "Shop & food") }
            end },
            { "^Your hospital bill comes to %$([%d,]+)", rule("Hospital", -1) },
            { "^Doc: Your medical bill comes in at %$([%d,]+)", rule("Hospital", -1) },
            { "^%* You accepted the protection for %$([%d,]+) from (.-)%.$", rule("Vest bought", -1) },
            { "^%* (.-) accepted your protection, and the %$([%d,]+) was added to your money", function(who, a)
                return { amount = num(a), sign = 1, cat = "Vest sold", who = who }
            end },
            { "^(.-) has won the bet for %$([%d,]+)", function(winner, a)
                if is_me(winner) then
                    return { amount = num(a), sign = 1, cat = "Dice won", who = S.dice_with }
                end
                return { amount = num(a), sign = -1, cat = "Dice lost", who = winner }
            end },
            { "^You have sent (.-)%(player: %d+%), %$([%d,]+)", function(who, a)
                return { amount = num(a), sign = -1, cat = "Pay given", who = trim(who) }
            end },
            -- seen: "You have received $50,000 from Garry Coleman(player: 93)."
            { "^You have rec[ie]+ved %$([%d,]+) from (.-)%(player: %d+%)", function(a, who)
                return { amount = num(a), sign = 1, cat = "Pay received", who = trim(who) }
            end },
            { "^You have rec[ie]+ved %$([%d,]+) from (.-)%.?$", function(a, who) -- guess
                return { amount = num(a), sign = 1, cat = "Pay received", who = trim(who) }
            end },
            { "^(.-) has sent you %$([%d,]+)", function(who, a) -- guess
                return { amount = num(a), sign = 1, cat = "Pay received", who = trim(who) }
            end },
            { "^(.-) has given you %$([%d,]+)", function(who, a) -- guess
                return { amount = num(a), sign = 1, cat = "Pay received", who = trim(who) }
            end },
            { "^You have withdrawn %$([%d,]+) from your account", rule(OWN_MOVE, 1) },
            { "^You have deposited %$([%d,]+)", rule(OWN_MOVE, -1) },  -- guess
            { "^Deposit: %$([%d,]+)", rule(OWN_MOVE, -1) },             -- guess
            { "random gift%. You have received %$([%d,]+)", function(a)
                return { amount = num(a), sign = 1, cat = "Gift", bank_fallback = true }
            end },
            { "^%* You repaired your car for %$([%d,]+) by Car Mechanic (.-)%.", rule("Car costs", -1) },
            { "^%* You fixed (.-)'s car, the %$([%d,]+) has been added", function(who, a)
                return { amount = num(a), sign = 1, cat = "Job pay", who = who }
            end },
            { "^%* You paid %$([%d,]+) to the Taxi Driver", rule("Taxi", -1) },
            { CHARITY_MSG, rule("Charity", -1) },
            { "^Congratulations, you have placed your advertisement for %$([%d,]+)", rule("Ads", -1) }, -- guess
            { "^You have been fined %$([%d,]+)", rule("Fines & tickets", -1) },                          -- guess
            { "^AdmCmd: (.-) was .-fined %$([%d,]+)", function(who, a)
                if is_me(who) then
                    return { amount = num(a), sign = -1, cat = "Fines & tickets" }
                end
                return nil
            end },
            { "^You have sold (.-) for %$([%d,]+)", function(item, a) -- guess
                return { amount = num(a), sign = 1, cat = item_cat(item, "Sales") == "Drugs" and "Drugs" or "Sales" }
            end },
        }

        -- lines with no $ that still cost money; the amount is what each cost in your logs (Nov 2026)
        local PRICED = {
            { "^%* (.-) added nitrous injection to the vehicle", "Car costs", 25, true },
            { "^Text message delivered", "Phone", 2, false },
        }

        local function priced_line(text)
            for _, r in ipairs(PRICED) do
                local caps = { text:find(r[1]) }
                if caps[1] then
                    if not r[4] or is_me(caps[3]) then
                        MSGS[#MSGS + 1] = { known = true, loose = true, amount = r[3], sign = -1, cat = r[2], t = os.clock(), text = text }
                    end
                    return true
                end
            end
            return false
        end

        local function bank_only_line(text)
            local a, who = text:match("^You have transferred %$([%d,]+) to (.-)'s account")
            if a then
                add_bank_entry(-num(a), "Transfer out", text, who)
                return true
            end
            who, a = text:match("^(.-) has transferred %$([%d,]+) to your account") -- guess
            if who then
                add_bank_entry(num(a), "Transfer in", text, trim(who))
                return true
            end
            a, who = text:match("^You have rec[ie]+ved %$([%d,]+) into your account from (.-)%.?$") -- guess
            if not a then
                a, who = text:match("^You have rec[ie]+ved a wire ?transfer of %$([%d,]+) from (.-)%.?$") -- guess
            end
            if a then
                add_bank_entry(num(a), "Transfer in", text, trim(who))
                return true
            end
            return false
        end

        local function stmt_finish(st)
            local bank = st.old or S.bank
            local function part(amount, cat, msg)
                if not amount or amount == 0 then
                    return
                end
                if bank then
                    bank = bank + amount
                end
                add_entry({ account = "bank", amount = amount, cat = cat, msg = msg or "", bank = bank })
            end
            part(st.pay, "Payday", st.pay_line)
            part(st.tax and -st.tax, "Tax", st.pay_line)
            part(st.faction, "Faction pay", st.faction_line)
            part(st.interest, "Interest", st.interest_line)
            part(st.rent and -st.rent, "Rent", st.new_line)
            if st.new and st.old and bank and bank ~= st.new then
                local diff = st.new - bank
                bank = st.new
                add_entry({ account = "bank", amount = diff, cat = "Unknown", msg = "Payday statement didn't add up (" .. signed(diff) .. ")", bank = bank })
            end
            if st.new then
                set_bank(st.new, "payday")
            end
        end

        -- the payday statement comes as several lines in a row
        local function stmt_line(text)
            if text:find("BANK STATEMENT", 1, true) then
                S.stmt = { t = os.clock() }
                return true
            end
            local st = S.stmt
            if not st then
                return false
            end
            if os.clock() - st.t > 5 then
                S.stmt = nil
                return false
            end
            if text:find("^_+$") then
                return true
            end
            local pay, tax = text:match("^Paycheck: %$([%d,]+)%s*|%s*Tax: %$([%d,]+)")
            if pay then
                st.pay, st.tax, st.pay_line = num(pay), num(tax), text
                return true
            end
            local old = text:match("^Old balance: %$([%d,]+)")
            if old then
                st.old = num(old)
                return true
            end
            local fpay = text:match("^Faction pay: %$([%d,]+)")
            if fpay then
                st.faction, st.faction_line = num(fpay), text
                return true
            end
            local int = text:match("^Interest gained: %$([%d,]+)")
            if int then
                st.interest, st.interest_line = num(int), text
                return true
            end
            local new = text:match("^New balance: %$([%d,]+)")
            if new then
                st.new = num(new)
                st.rent = num(text:match("Rent paid: %$([%d,]+)") or "0")
                st.new_line = text
                S.stmt = nil
                stmt_finish(st)
                return true
            end
            return false
        end

        function on_chat(_, raw)
            if not S.ready or type(raw) ~= "string" then
                return
            end
            local text = trim(to_utf8(strip_colors(raw)))
            if text == "" then
                return
            end

            -- logging in again: forget the cash we knew, it gets set again after you spawn
            if text:find("^Welcome to Horizon Roleplay,") or text:find("^Establishing connection to the Horizon Roleplay database") then
                POLL.base, POLL.cand, POLL.seen = nil, nil, nil
                S.bank_live = false
                return
            end

            safe("fights", fight_on_line, text)
            safe("items", ITEMS.on_line, text)

            if stmt_line(text) then
                return
            end

            if not text:find("$", 1, true) then
                local owner = text:match("^(.-) %- %(Level: %d+%)")
                if owner then
                    S.stats_owner, S.stats_owner_t = owner, os.clock()
                    return
                end
                priced_line(text)
                return
            end

            -- /stats: (Total wealth: $N) - (Cash: $N) - (Bank balance: $N)
            local bank_s = text:match("%(Bank balance: %$([%d,]+)%)")
            if bank_s and text:find("Total wealth", 1, true) then
                if is_me(S.stats_owner) and os.clock() - S.stats_owner_t < 3 then
                    bank_seen(num(bank_s), "/stats")
                end
                return
            end

            local partner = text:match("^You offered (.-) a dice bet for %$")
                or text:match("^(.-) accepted your dice bet offer for %$")
                or text:match("^You accepted the dice bet offer for %$[%d,]+ from (.-)%.$")
            if partner then
                S.dice_with = partner
                return
            end

            if not_mine(text) then
                return
            end

            if bank_only_line(text) then
                return
            end

            local cb = text:match("Current balance: %$([%d,]+)") or text:match("^New [Bb]alance: %$([%d,]+)")
            if cb then
                set_bank(num(cb), "bank message")
            end

            for _, r in ipairs(RULES) do
                local caps = { text:match(r[1]) }
                if caps[1] then
                    local rec = r[2](unpack(caps))
                    if rec and rec.amount and rec.amount > 0 then
                        rec.known = true
                        rec.t = os.clock()
                        rec.text = text
                        MSGS[#MSGS + 1] = rec
                        return
                    end
                end
            end

            -- a line we don't know: keep its amounts so a matching cash change can still use it
            if text:lower():find("%f[%a]you") then
                local amounts = {}
                for a in text:gmatch("%$([%d,]+)") do
                    local n = num(a)
                    if n and n > 0 then
                        amounts[#amounts + 1] = n
                    end
                end
                if #amounts > 0 then
                    MSGS[#MSGS + 1] = { known = false, amounts = amounts, t = os.clock(), text = text }
                end
            end
        end

        -- the same rules for a line read back from a chat log (see "chat log import"). It changes nothing:
        -- it returns the entries the line stands for, or nil. st carries what earlier lines of that log said.
        local function log_entries(text, st)
            local me = text:match("^Welcome to Horizon Roleplay, (.-)%.?$")
            if me then
                st.me = trim(me)
                st.stmt = nil
                return nil
            end
            if text:find("BANK STATEMENT", 1, true) then
                st.stmt = { t = st.t }
                return nil
            end
            local sm = st.stmt
            if sm and st.t - sm.t > 5 then
                st.stmt, sm = nil, nil
            end
            if sm then
                if text:find("^_+$") then
                    return nil
                end
                local pay, tax = text:match("^Paycheck: %$([%d,]+)%s*|%s*Tax: %$([%d,]+)")
                if pay then
                    sm.pay, sm.tax, sm.pay_line = num(pay), num(tax), text
                    return nil
                end
                local old = text:match("^Old balance: %$([%d,]+)")
                if old then
                    sm.old = num(old)
                    return nil
                end
                local fpay = text:match("^Faction pay: %$([%d,]+)")
                if fpay then
                    sm.faction, sm.faction_line = num(fpay), text
                    return nil
                end
                local int = text:match("^Interest gained: %$([%d,]+)")
                if int then
                    sm.interest, sm.interest_line = num(int), text
                    return nil
                end
                if text:match("^New balance: %$([%d,]+)") then
                    st.stmt = nil
                    local out, bank = {}, sm.old
                    local function part(amount, cat, line)
                        if amount and amount ~= 0 then
                            bank = bank and bank + amount
                            out[#out + 1] = { account = "bank", amount = amount, cat = cat, msg = line or "", bank = bank }
                        end
                    end
                    part(sm.pay, "Payday", sm.pay_line)
                    part(sm.tax and -sm.tax, "Tax", sm.pay_line)
                    part(sm.faction, "Faction pay", sm.faction_line)
                    part(sm.interest, "Interest", sm.interest_line)
                    part(-num(text:match("Rent paid: %$([%d,]+)") or "0"), "Rent", text)
                    return out
                end
            end

            if not text:find("$", 1, true) then
                for _, r in ipairs(PRICED) do
                    local caps = { text:find(r[1]) }
                    if caps[1] then
                        if not r[4] or is_me(caps[3]) then
                            return { { account = "cash", amount = -r[3], cat = r[2], msg = text,
                                note = "Amount inferred: this costs $" .. r[3] .. " each time (no $ in the message)" } }
                        end
                        return nil
                    end
                end
                return nil
            end
            if text:find("Total wealth", 1, true) then
                return nil
            end
            local partner = text:match("^You offered (.-) a dice bet for %$")
                or text:match("^(.-) accepted your dice bet offer for %$")
                or text:match("^You accepted the dice bet offer for %$[%d,]+ from (.-)%.$")
            if partner then
                st.dice_with = partner
                return nil
            end
            if not_mine(text) then
                return nil
            end

            local a, who = text:match("^You have transferred %$([%d,]+) to (.-)'s account")
            if a then
                return { { account = "bank", amount = -num(a), cat = "Transfer out", msg = text, who = who } }
            end
            who, a = text:match("^(.-) has transferred %$([%d,]+) to your account")
            if not who then
                a, who = text:match("^You have rec[ie]+ved %$([%d,]+) into your account from (.-)%.?$")
            end
            if not a then
                a, who = text:match("^You have rec[ie]+ved a wire ?transfer of %$([%d,]+) from (.-)%.?$")
            end
            if a then
                return { { account = "bank", amount = num(a), cat = "Transfer in", msg = text, who = trim(who) } }
            end

            for _, r in ipairs(RULES) do
                local caps = { text:match(r[1]) }
                if caps[1] then
                    local rec = r[2](unpack(caps))
                    if rec and rec.amount and rec.amount > 0 then
                        return { { account = "cash", amount = rec.sign * rec.amount, cat = rec.cat, who = rec.who, msg = text } }
                    end
                    return nil
                end
            end
            return nil -- a line we don't know: without the cash change we can't tell if it was yours
        end

        -- is_me and the dice rule read S; point them at what the log said, then put S back
        function IMPORT.parse(text, st)
            local me, dice = S.me, S.dice_with
            S.me, S.dice_with = st.me or me, st.dice_with
            local ok, res = pcall(log_entries, text, st)
            st.dice_with = S.dice_with
            S.me, S.dice_with = me, dice
            if not ok then
                error(res, 0)
            end
            return res
        end

        local DIALOG_BANK = { "[Bb]ank [Bb]alance:?%s*%$([%d,]+)", "[Bb]alance:?%s*%$([%d,]+)" }

        function on_dialog(_, _, title, _, _, body)
            if not S.ready then
                return
            end
            local t = strip_colors(tostring(title or "")):lower()
            if not (t:find("bank", 1, true) or t:find("balance", 1, true) or t:find("atm", 1, true)) then
                return
            end
            local text = strip_colors(tostring(body or ""))
            for _, p in ipairs(DIALOG_BANK) do
                local v = text:match(p)
                if v then
                    set_bank(num(v), "the bank")
                    return
                end
            end
        end
    end

    -------------------------------------------------------------------------------
    -- chat log import: money in your chat logs that the tracker didn't see live
    -- (days before you had it, or while it was off). Forbes writes moonloader\logs\chat\YYYY-MM-DD.txt;
    -- each line is "[HH:MM:SS] text". Read at start and every few minutes after; only new lines are read.
    -- A line is skipped when the tracker was running then (coverage.json) or the log already has it.
    -------------------------------------------------------------------------------

    do
        local LINES_PER_STEP = 800
        local EVERY = 5 * 60          -- seconds between checks for new lines
        local SAME_WITHIN = 20        -- an entry this close with the same message is the same one
        local SPAN_GAP = 15 * 60      -- live entries closer than this were one session (for old data)
        local COVER = { spans = nil, cur = nil, saved_at = 0 }

        local function chat_dir()
            local ok, wd = pcall(getWorkingDirectory)
            return (ok and wd or ".") .. SEP .. "logs" .. SEP .. "chat"
        end

        local function load_json(name)
            local s = read_file(data_path(name))
            if not s then
                return nil
            end
            local ok, v = pcall(json.decode, s)
            return ok and type(v) == "table" and v or nil
        end

        local function save_json(name, v)
            local ok, err = write_file_atomic(data_path(name), json.encode(v))
            if not ok then
                report("save " .. name, err)
            end
        end

        -- the times the tracker was running live; first time, worked out from your live entries
        local function cover_load()
            if COVER.spans then
                return
            end
            local v = load_json("coverage.json")
            local spans = {}
            if v and type(v.spans) == "table" then
                for _, sp in ipairs(v.spans) do
                    if type(sp) == "table" and tonumber(sp[1]) and tonumber(sp[2]) then
                        spans[#spans + 1] = { tonumber(sp[1]), tonumber(sp[2]) }
                    end
                end
            else
                local ts = {}
                for _, m in pairs(DB.months) do
                    for _, e in ipairs(m.list) do
                        if not e.src and not tostring(e.id):find("^imp") then
                            ts[#ts + 1] = e.t
                        end
                    end
                end
                table.sort(ts)
                for _, t in ipairs(ts) do
                    local last = spans[#spans]
                    if last and t - last[2] <= SPAN_GAP + 60 then
                        last[2] = t + 60
                    else
                        spans[#spans + 1] = { t - 60, t + 60 }
                    end
                end
            end
            COVER.spans = spans
        end

        local function cover_save()
            local keep, cutoff = {}, os.time() - 70 * 86400
            for _, sp in ipairs(COVER.spans or {}) do
                if sp[2] >= cutoff then
                    keep[#keep + 1] = sp
                end
            end
            COVER.spans = keep
            save_json("coverage.json", { version = 1, spans = keep })
            COVER.saved_at = os.clock()
        end

        -- called every tick while this copy is tracking
        function IMPORT.cover_tick()
            cover_load()
            local now = os.time()
            local cur = COVER.cur
            if cur and now - cur[2] <= 120 then
                cur[2] = now
            else
                cur = { now, now }
                COVER.cur = cur
                COVER.spans[#COVER.spans + 1] = cur
            end
            if os.clock() - COVER.saved_at > 60 then
                cover_save()
            end
        end

        function IMPORT.cover_save()
            if COVER.spans then
                cover_save()
            end
        end

        local function covered(t)
            for _, sp in ipairs(COVER.spans) do
                if t >= sp[1] and t <= sp[2] then
                    return true
                end
            end
            return false
        end

        local function file_size(p)
            local f = io.open(p, "rb")
            if not f then
                return nil
            end
            local n = f:seek("end")
            f:close()
            return n
        end

        local function log_days()
            local out = {}
            local ok_keys = { [month_key(os.time())] = true, [prev_month_key(month_key(os.time()))] = true }
            pcall(function()
                local h, name = findFirstFile(chat_dir() .. SEP .. "*.txt")
                if h then
                    while name do
                        local y, mo, d = name:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)%.txt$")
                        if y and ok_keys[y .. "-" .. mo] then
                            out[#out + 1] = { name = name, day = y .. "-" .. mo .. "-" .. d,
                                y = tonumber(y), mo = tonumber(mo), d = tonumber(d) }
                        end
                        name = findNextFile(h)
                    end
                    findClose(h)
                end
            end)
            table.sort(out, function(a, b)
                return a.day < b.day
            end)
            return out
        end

        -- every entry we have, by message, so a line already logged (live or imported before) isn't added twice
        local function index_entries()
            local by_msg = {}
            for _, m in pairs(DB.months) do
                for _, e in ipairs(m.list) do
                    if e.msg ~= "" then
                        local l = by_msg[e.msg]
                        if not l then
                            l = {}
                            by_msg[e.msg] = l
                        end
                        l[#l + 1] = e
                    end
                end
            end
            return by_msg
        end

        local function already_have(by_msg, e)
            local best, bd
            for _, x in ipairs(by_msg[e.msg] or {}) do
                local d = math.abs(x.t - e.t)
                if not x._imp_used and d <= SAME_WITHIN and x.account == e.account and (x.amount > 0) == (e.amount > 0)
                    and (not best or d < bd) then
                    best, bd = x, d
                end
            end
            if best then
                best._imp_used = true
                return true
            end
            return false
        end

        local function run(yield)
            cover_load()
            local state = load_json("imported.json") or {}
            if type(state.files) ~= "table" then
                state.files = {}
            end
            local by_msg = index_entries()
            local new, read_lines = {}, 0
            local me_guess = S.me
            for _, day in ipairs(log_days()) do
                local p = chat_dir() .. SEP .. day.name
                local size = file_size(p)
                local done = type(state.files[day.day]) == "table" and state.files[day.day] or {}
                local from = tonumber(done.lines) or 0
                if size and size ~= tonumber(done.size) then
                    if size < (tonumber(done.size) or 0) then
                        from = 0 -- the file was replaced: read it all again (lines we have are skipped)
                    end
                    -- only whole lines: today's log may be half way through writing one
                    local body = (read_file(p) or ""):match("^.*\n") or ""
                    do
                        local st = { me = me_guess, t = 0 }
                        local n = 0
                        for raw in body:gmatch("([^\n]*)\n") do
                            n = n + 1
                            local h, mi, s, text = raw:match("^%[(%d%d):(%d%d):(%d%d)%] ?(.*)$")
                            if h then
                                st.t = os.time({ year = day.y, month = day.mo, day = day.d, hour = tonumber(h), min = tonumber(mi),
                                    sec = tonumber(s) })
                                text = trim(to_utf8(strip_colors(text:gsub("\r$", ""))))
                                -- lines before "from" were read last time, but still feed the name and payday state
                                if text ~= "" then
                                    local list = IMPORT.parse(text, st)
                                    if list and n > from and not covered(st.t) then
                                        for _, e in ipairs(list) do
                                            e.t = st.t
                                            if not already_have(by_msg, e) then
                                                new[#new + 1] = e
                                            end
                                        end
                                    end
                                end
                            end
                            read_lines = read_lines + 1
                            if read_lines % LINES_PER_STEP == 0 then
                                yield()
                            end
                        end
                        me_guess = st.me or me_guess
                        state.files[day.day] = { size = #body, lines = n }
                    end
                end
            end
            for _, l in pairs(by_msg) do
                for _, x in ipairs(l) do
                    x._imp_used = nil
                end
            end

            -- into the months, in time order
            local touched = {}
            for _, e in ipairs(new) do
                e.id = "imp" .. new_id()
                e.auto = e.cat
                e.src = "log"
                local key = month_key(e.t)
                local m = DB.months[key]
                if m then
                    DB.seq = DB.seq + 1
                    e._i = DB.seq
                    m.list[#m.list + 1] = e
                    touched[key] = m
                end
            end
            for _, m in pairs(touched) do
                table.sort(m.list, function(a, b)
                    if a.t ~= b.t then
                        return a.t < b.t
                    end
                    return a._i < b._i
                end)
                save_month(m)
            end
            if #new > 0 then
                DB.version = DB.version + 1
            end
            state.version = 1
            save_json("imported.json", state)
            IMPORT.total = (IMPORT.total or 0) + #new
            IMPORT.status = (IMPORT.total > 0 and (IMPORT.total .. " added from your chat logs") or "chat logs checked")
                .. ", " .. os.date("%H:%M")
            if #new > 0 then
                print("[MoneyTracker] Added " .. #new .. " entries from your chat logs.")
            end
            return #new
        end
        IMPORT.run = run

        -- a little at a time, from tick, so the game never stalls
        function IMPORT.step(force)
            if force then
                IMPORT.next_at = 0
            end
            if not IMPORT.co then
                if os.clock() < IMPORT.next_at then
                    return
                end
                IMPORT.next_at = os.clock() + EVERY
                IMPORT.co = coroutine.create(function()
                    return run(coroutine.yield)
                end)
            end
            local ok, err = coroutine.resume(IMPORT.co)
            if not ok then
                IMPORT.co = nil
                report("chat log import", err)
            elseif coroutine.status(IMPORT.co) == "dead" then
                IMPORT.co = nil
            end
        end

        function IMPORT.reset()
            IMPORT.co = nil
            IMPORT.next_at = 0
            COVER.spans, COVER.cur = nil, nil
        end
    end

    -------------------------------------------------------------------------------
    -- cash: poll, then label each change with its message
    -------------------------------------------------------------------------------

    local function poll_cash()
        local ok_gs, gs = pcall(sampGetGamestate)
        if not ok_gs or gs ~= 3 then
            POLL.base, POLL.cand, POLL.seen = nil, nil, nil
            S.bank_live = false
            return
        end
        if not sampIsLocalPlayerSpawned() then
            return -- dead or choosing a spawn: keep what we knew, the hospital bill still counts
        end
        local cash = getPlayerMoney(PLAYER_HANDLE)
        if type(cash) ~= "number" then
            return
        end
        local c = os.clock()
        if POLL.base == nil then
            if POLL.cand ~= cash then
                POLL.cand, POLL.cand_since = cash, c
                return
            end
            if c - POLL.cand_since >= C.STEADY_SECONDS then
                POLL.base = cash
                POLL.seen = cash
                POLL.guard_until = cash == 0 and (c + C.LOGIN_GUARD) or 0
            end
            return
        end
        if cash == POLL.base then
            POLL.seen = cash
            return
        end
        if POLL.seen ~= cash then
            -- first time we see this value: read it once more before trusting it
            POLL.seen, POLL.seen_t = cash, c
            return
        end
        local delta = cash - POLL.base
        POLL.base = cash
        if c < POLL.guard_until then
            POLL.guard_until = 0
            return -- the server setting your money after you logged in
        end
        PENDING[#PENDING + 1] = { t = POLL.seen_t, wall = os.time(), delta = delta, cash_after = cash }
    end

    local function closest(list, t)
        local best, bd
        for _, m in ipairs(list) do
            local d = math.abs(m.t - t)
            if not best or d < bd then
                best, bd = m, d
            end
        end
        return best
    end

    local function find_combo(known, need, t)
        -- several messages that add up to the change (a death plus three rebuys can land in one second)
        local n = math.min(#known, 14)
        local best, best_d
        local pick = {}
        local function walk(i, sum, d, depth)
            if sum == need then
                if depth >= 2 and (not best or d < best_d) then
                    best, best_d = { unpack(pick, 1, depth) }, d
                end
                return
            end
            if i > n or depth >= 6 or sum > need or (best and d >= best_d) then
                return
            end
            local m = known[i]
            pick[depth + 1] = m
            walk(i + 1, sum + m.amount, d + math.abs(m.t - t), depth + 1)
            walk(i + 1, sum, d, depth)
        end
        walk(1, 0, 0, 0)
        return best
    end

    local function log_change(p, parts)
        table.sort(parts, function(a, b)
            return (a.t or 0) < (b.t or 0)
        end)
        local sign = p.delta > 0 and 1 or -1
        local cash = p.cash_after - p.delta
        for _, part in ipairs(parts) do
            cash = cash + sign * part.amount
            add_entry({
                t = p.wall, account = "cash", amount = sign * part.amount, cash = cash,
                bank = S.bank_live and S.bank or nil, cat = part.cat, who = part.who, msg = part.text or "",
            })
        end
    end

    local function label_change(p)
        local need = math.abs(p.delta)
        local sign = p.delta > 0 and 1 or -1
        local lo, hi = p.t - C.LOOK_BACK, p.t + C.LOOK_AHEAD
        local exact, known, generic = {}, {}, {}
        for _, m in ipairs(MSGS) do
            if not m.used and m.t >= lo and m.t <= hi then
                if m.known then
                    if m.sign == sign then
                        if m.amount == need then
                            exact[#exact + 1] = m
                        elseif m.amount < need then
                            known[#known + 1] = m
                        end
                    end
                elseif m.amounts then
                    for _, a in ipairs(m.amounts) do
                        if a == need then
                            generic[#generic + 1] = m
                            break
                        end
                    end
                end
            end
        end

        -- 1. a message for exactly this amount
        local m = closest(exact, p.t)
        if m then
            m.used = true
            return log_change(p, { { amount = need, cat = m.cat, who = m.who, text = m.text, t = m.t } })
        end

        -- 2. two or three messages that add up to it (bought several things at once)
        if #known >= 2 then
            table.sort(known, function(a, b)
                return math.abs(a.t - p.t) < math.abs(b.t - p.t)
            end)
            local combo = find_combo(known, need, p.t)
            if combo then
                local parts = {}
                for _, c in ipairs(combo) do
                    c.used = true
                    parts[#parts + 1] = { amount = c.amount, cat = c.cat, who = c.who, text = c.text, t = c.t }
                end
                return log_change(p, parts)
            end
        end

        -- 3. a line we don't know that mentions this amount
        m = closest(generic, p.t)
        if m then
            m.used = true
            return log_change(p, { { amount = need, cat = keyword_cat(m.text, sign), text = m.text, t = m.t } })
        end

        -- 4. a no-$ line like "added nitrous" right next to a small change (in case the price changed)
        if need <= 1000 then
            local loose = {}
            for _, x in ipairs(MSGS) do
                if not x.used and x.loose and x.sign == sign and math.abs(x.t - p.t) <= 2 then
                    loose[#loose + 1] = x
                end
            end
            m = closest(loose, p.t)
            if m then
                m.used = true
                return log_change(p, { { amount = need, cat = m.cat, text = m.text, t = m.t } })
            end
        end

        -- 5. nothing explains it
        return log_change(p, { { amount = need, cat = "Unknown", text = "" } })
    end

    local function resolve_due()
        local c = os.clock()
        local i = 1
        while i <= #PENDING do
            local p = PENDING[i]
            if c >= p.t + C.RESOLVE_AFTER then
                table.remove(PENDING, i)
                safe("label", label_change, p)
            else
                i = i + 1
            end
        end
    end

    local function expire_msgs()
        local c = os.clock()
        local keep = {}
        for _, m in ipairs(MSGS) do
            local age = c - m.t
            if not m.used and m.bank_fallback and age >= C.GIFT_TO_BANK_AFTER then
                -- no cash change matched it, so it went to the bank
                local waiting = false
                for _, p in ipairs(PENDING) do
                    if math.abs(p.t - m.t) <= C.LOOK_BACK then
                        waiting = true
                    end
                end
                if not waiting then
                    m.used = true
                    add_bank_entry(m.sign * m.amount, m.cat, m.text, m.who)
                end
            end
            if age < C.MSG_KEEP then
                keep[#keep + 1] = m
            end
        end
        MSGS = keep
    end

    -------------------------------------------------------------------------------
    -- totals (only worked out again when something changed)
    -------------------------------------------------------------------------------

    local function new_period()
        return { inn = 0, out = 0, cats = {} }
    end

    local function period_add(p, e)
        local a = e.amount
        local c = p.cats[e.cat]
        if not c then
            c = { inn = 0, out = 0 }
            p.cats[e.cat] = c
        end
        if a > 0 then
            p.inn = p.inn + a
            c.inn = c.inn + a
        else
            p.out = p.out - a
            c.out = c.out - a
        end
    end

    local function person_add(tbl, e)
        local key = e.who:lower()
        local r = tbl[key]
        if not r then
            r = { name = e.who, paid = 0, wired = 0, got_paid = 0, got_wired = 0, n = 0, last = 0 }
            tbl[key] = r
        end
        local kind = PEOPLE_KIND[e.cat]
        r[kind] = r[kind] + math.abs(e.amount)
        r.n = r.n + 1
        if e.t > r.last then
            r.last = e.t
        end
    end

    local function merge_people(dst, src)
        for key, r in pairs(src) do
            local d = dst[key]
            if not d then
                d = { name = r.name, paid = 0, wired = 0, got_paid = 0, got_wired = 0, n = 0, last = 0 }
                dst[key] = d
            end
            d.paid, d.wired = d.paid + r.paid, d.wired + r.wired
            d.got_paid, d.got_wired = d.got_paid + r.got_paid, d.got_wired + r.got_wired
            d.n = d.n + r.n
            if r.last > d.last then
                d.last = r.last
            end
        end
    end

    local function same_b(a, b)
        for k, v in pairs(a) do
            if b[k] ~= v then
                return false
            end
        end
        for k, v in pairs(b) do
            if a[k] ~= v then
                return false
            end
        end
        return true
    end

    local function recompute()
        local now = os.time()
        local cur_key = month_key(now)
        local prev_key = prev_month_key(cur_key)
        if not DB.months[cur_key] then
            load_month(cur_key)
        end
        if not DB.months[prev_key] then
            load_month(prev_key)
        end
        for k, m in pairs(DB.months) do
            if k ~= cur_key and k ~= prev_key and k ~= UI.log_month and not m.dirty_at then
                DB.months[k] = nil
            end
        end

        local d0, w0, m0 = day_start(now), week_start(now), month_start(now)
        local lm0 = month_start(m0 - 1)
        local p30 = now - 30 * 86400
        local today, week, month, last = new_period(), new_period(), new_period(), new_period()
        local ft = {}
        local pm, p30t, pall = {}, {}, {}

        for _, m in pairs(DB.months) do
            for _, e in ipairs(m.list) do
                local t = e.t
                if e.cat ~= OWN_MOVE then
                    if t >= w0 then
                        period_add(week, e)
                    end
                    if t >= m0 then
                        period_add(month, e)
                        if t >= d0 then
                            period_add(today, e)
                        end
                    elseif t >= lm0 then
                        period_add(last, e)
                    end
                end
                if e.fight then
                    local r = ft[e.fight]
                    if not r then
                        r = { spent = 0, deaths = 0, b = {} }
                        ft[e.fight] = r
                    end
                    if e.account == "cash" and e.amount < 0 then
                        local bk = FIGHT_BUCKET[e.cat]
                        if bk then
                            r.spent = r.spent - e.amount
                            r.b[bk] = (r.b[bk] or 0) - e.amount
                        end
                        if e.cat == "Hospital" then
                            r.deaths = r.deaths + 1
                        end
                    end
                end
                if e.who and PEOPLE_KIND[e.cat] then
                    person_add(pall, e)
                    if t >= m0 then
                        person_add(pm, e)
                    end
                    if t >= p30 then
                        person_add(p30t, e)
                    end
                end
            end
        end

        local changed = false
        for _, f in ipairs(FIGHTS.list) do
            local r = ft[f.id]
            if r then
                if r.spent ~= f.spent or r.deaths ~= f.deaths or not same_b(r.b, f.b or {}) then
                    f.spent, f.deaths, f.b = r.spent, r.deaths, r.b
                    changed = true
                end
            elseif (f.start or 0) >= lm0 and ((f.spent or 0) ~= 0 or (f.deaths or 0) ~= 0) then
                f.spent, f.deaths, f.b = 0, 0, {}
                changed = true
            end
        end
        if changed then
            fights_save_soon()
        end

        local f7 = { total = 0, count = 0, deaths = 0, hosp = 0, guns = 0 }
        local w7 = now - 7 * 86400
        for _, f in ipairs(FIGHTS.list) do
            if f.start >= w7 and (f.spent or 0) > 0 then
                f7.total = f7.total + f.spent
                f7.count = f7.count + 1
                f7.deaths = f7.deaths + (f.deaths or 0)
                f7.hosp = f7.hosp + (f.b.Hospital or 0)
                f7.guns = f7.guns + (f.b.Guns or 0)
            end
        end

        SUM.today, SUM.week, SUM.month, SUM.last = today, week, month, last
        SUM.people = { month = pm, last30 = p30t, loaded = pall }
        SUM.fights7 = f7
        local net = today.inn - today.out
        SUM.hud_net, SUM.hud_pos = signed(net), net >= 0
        SUM.hud_sub = "in " .. short(today.inn) .. DOT .. "out " .. short(today.out)
        SUM.version = DB.version
        SUM.day = os.date("%Y-%m-%d", now)
    end

    -- "All time" on the People tab: read just the /pay and wire lines of older months, once
    local function scan_month_people(key)
        local agg = {}
        local f = io.open(month_file(key), "rb")
        if not f then
            return agg
        end
        for line in f:lines() do
            if line:find('"who":', 1, true) and (line:find('"cat":"Pay given"', 1, true) or line:find('"cat":"Transfer out"', 1, true)
                or line:find('"cat":"Pay received"', 1, true) or line:find('"cat":"Transfer in"', 1, true)) then
                local ok, raw = pcall(json.decode, line)
                local e = ok and clean_entry(raw)
                if e and e.who and PEOPLE_KIND[e.cat] then
                    person_add(agg, e)
                end
            end
        end
        f:close()
        return agg
    end

    local function start_people_scan()
        if SCAN.running then
            return
        end
        SCAN.running = true
        lua_thread.create(function()
            local ok, err = pcall(function()
                for _, key in ipairs(list_months()) do
                    if not DB.months[key] and not SCAN.done[key] then
                        SCAN.done[key] = scan_month_people(key)
                        SCAN.gen = SCAN.gen + 1
                        wait(0)
                    end
                end
            end)
            if not ok then
                report("people scan", err)
            end
            SCAN.running = false
            SCAN.gen = SCAN.gen + 1
        end)
    end

    -------------------------------------------------------------------------------
    -- CSV export
    -------------------------------------------------------------------------------

    local function csv_field(s)
        s = tostring(s or "")
        if s:find('[,"\r\n]') then
            s = '"' .. s:gsub('"', '""') .. '"'
        end
        return s
    end

    local function export_csv(key)
        local m = DB.months[key] or load_month(key)
        local by_id = {}
        for _, f in ipairs(FIGHTS.list) do
            by_id[f.id] = f
        end
        local rows = { "\239\187\191Date,Time,Amount,Account,Category,Person,Cash after,Bank after,Fight,Message,Note" }
        for _, e in ipairs(m.list) do
            local f = e.fight and by_id[e.fight]
            rows[#rows + 1] = table.concat({
                os.date("%Y-%m-%d", e.t), os.date("%H:%M:%S", e.t), string.format("%d", e.amount), e.account,
                csv_field(e.cat), csv_field(e.who), e.cash and string.format("%d", e.cash) or "",
                e.bank and string.format("%d", e.bank) or "", csv_field(f and f.place), csv_field(e.msg), csv_field(e.note),
            }, ",")
        end
        local p = data_path("export-" .. key .. ".csv")
        local ok, err = write_file_atomic(p, table.concat(rows, "\r\n") .. "\r\n")
        return ok, "export-" .. key .. ".csv", err
    end

    -------------------------------------------------------------------------------
    -- window: the tabs (both hosts draw them; only the frame around them differs)
    -------------------------------------------------------------------------------

    -- the drawing code lives in this block (Lua allows only 200 locals per chunk)
    local W = {}

    do

        local HEX = {
            bg = "#17161B", surface = "#1C1B21", card = "#24232A", card2 = "#2C2B33", border = "#3A3840",
            text = "#E6E1E5", text2 = "#CAC4D0", muted = "#A9A3B2",
            green = "#7BD88F", orange = "#F2A65A", red = "#E57373", blue = "#6FB6FF", purple = "#C9A0FF",
            accent = "#BB86FC", accent_dim = "#3A2C52", track = "#2E2C35",
        }
        local BUCKET_COL = { Guns = "orange", ["Health & armor"] = "blue", Vests = "purple", Hospital = "red", Other = "muted" }
        local PAL, PALU = {}, {}

        local V2 = imgui and imgui.ImVec2

        -- ImGui enum values, looked up once (imgui.Col.Text etc. builds a string on every use)
        local ENUM_SRC = {
            Always = { "Cond", "Always" },
            AutoResizeY = { "ChildFlags", "AutoResizeY" },
            Borders = { "ChildFlags", "Borders" },
            BordersInnerH = { "TableFlags", "BordersInnerH" },
            Button = { "Col", "Button" },
            ButtonActive = { "Col", "ButtonActive" },
            ButtonHovered = { "Col", "ButtonHovered" },
            ChildBg = { "Col", "ChildBg" },
            EnterReturnsTrue = { "InputTextFlags", "EnterReturnsTrue" },
            FirstUseEver = { "Cond", "FirstUseEver" },
            HeightLarge = { "ComboFlags", "HeightLarge" },
            ItemSpacing = { "StyleVar", "ItemSpacing" },
            NoCollapse = { "WindowFlags", "NoCollapse" },
            Resizable = { "TableFlags", "Resizable" },
            RowBg = { "TableFlags", "RowBg" },
            ScrollY = { "TableFlags", "ScrollY" },
            SizingStretchProp = { "TableFlags", "SizingStretchProp" },
            SizingStretchSame = { "TableFlags", "SizingStretchSame" },
            SpanAllColumns = { "SelectableFlags", "SpanAllColumns" },
            Text = { "Col", "Text" },
            WidthFixed = { "TableColumnFlags", "WidthFixed" },
            WidthStretch = { "TableColumnFlags", "WidthStretch" },
            WindowPadding = { "StyleVar", "WindowPadding" },
        }
        local E = setmetatable({}, {
            __index = function(t, k)
                local src = ENUM_SRC[k]
                local v = imgui[src[1]][src[2]]
                rawset(t, k, v)
                return v
            end,
        })

        -- colours: the host can swap in its own (Forbes uses its theme); amounts and fight bars keep theirs
        local function init_palette()
            local own = {}
            if HOST.palette then
                local ok, p = pcall(HOST.palette)
                if ok and type(p) == "table" then
                    own = p
                end
            end
            for k, h in pairs(HEX) do
                local v = own[k]
                if not v then
                    local r, g, b = tonumber(h:sub(2, 3), 16) / 255, tonumber(h:sub(4, 5), 16) / 255, tonumber(h:sub(6, 7), 16) / 255
                    v = imgui.ImVec4(r, g, b, 1)
                end
                PAL[k] = v
                PALU[k] = imgui.ColorConvertFloat4ToU32(v)
            end
            PAL.clear = imgui.ImVec4(0, 0, 0, 0)
            PAL.hover = imgui.ImVec4(1, 1, 1, 0.07)
            PAL.press = imgui.ImVec4(1, 1, 1, 0.12)
        end

        -- drawing helpers -------------------------------------------------------------

        local function icon(name)
            if HOST.icons and fa then
                return fa(name) .. "  "
            end
            return ""
        end

        local function text(s)
            imgui.TextUnformatted(s)
        end

        local function text_col(col, s)
            imgui.PushStyleColor(E.Text, col)
            imgui.TextUnformatted(s)
            imgui.PopStyleColor(1)
        end

        local function muted(s)
            text_col(PAL.muted, s)
        end

        local function label(s)
            text_col(PAL.muted, s:upper())
        end

        local function big(col, s, scale)
            imgui.PushFont(nil, imgui.GetFontSize() * (scale or 1.45))
            text_col(col, s)
            imgui.PopFont()
        end

        local function amount_col(n)
            return n >= 0 and PAL.green or PAL.orange
        end

        local function set_buf(buf, s)
            s = tostring(s or "")
            local n = ffi.sizeof(buf) - 1
            if #s > n then
                s = s:sub(1, n)
            end
            ffi.copy(buf, s, #s)
            buf[#s] = 0
        end

        local function push_button(normal, hovered, active)
            imgui.PushStyleColor(E.Button, normal)
            imgui.PushStyleColor(E.ButtonHovered, hovered or normal)
            imgui.PushStyleColor(E.ButtonActive, active or hovered or normal)
        end

        local function button(lbl, kind)
            if kind == "primary" then
                push_button(PAL.accent_dim, PAL.card2, PAL.accent_dim)
            elseif kind == "danger" then
                push_button(imgui.ImVec4(0.45, 0.16, 0.16, 1), imgui.ImVec4(0.55, 0.2, 0.2, 1), imgui.ImVec4(0.45, 0.16, 0.16, 1))
            else
                push_button(PAL.card, PAL.card2, PAL.accent_dim)
            end
            local pressed = imgui.Button(lbl)
            imgui.PopStyleColor(3)
            return pressed
        end

        local function swatch(col_u32)
            local p = imgui.GetCursorScreenPos()
            local h = imgui.GetTextLineHeight()
            local s = h * 0.55
            imgui.GetWindowDrawList():AddRectFilled(V2(p.x, p.y + (h - s) / 2), V2(p.x + s, p.y + (h + s) / 2), col_u32, 2, 0)
            imgui.Dummy(V2(s, h))
            imgui.SameLine(0, h * 0.35)
        end

        local function bucket_bar(b, total, width)
            local p = imgui.GetCursorScreenPos()
            local lh = imgui.GetTextLineHeight()
            local h = math.max(4, lh * 0.45)
            local y0 = p.y + (lh - h) / 2
            local dl = imgui.GetWindowDrawList()
            dl:AddRectFilled(V2(p.x, y0), V2(p.x + width, y0 + h), PALU.track, h / 2, 0)
            if total and total > 0 then
                local x = p.x
                for _, bk in ipairs(BUCKETS) do
                    local v = b and b[bk] or 0
                    if v > 0 then
                        local w = width * v / total
                        dl:AddRectFilled(V2(x, y0), V2(x + w, y0 + h), PALU[BUCKET_COL[bk]], 0, 0)
                        x = x + w
                    end
                end
            end
            imgui.Dummy(V2(width, lh))
        end

        local function value_bar(v, max, width, col_u32)
            local p = imgui.GetCursorScreenPos()
            local lh = imgui.GetTextLineHeight()
            local h = math.max(4, lh * 0.4)
            local y0 = p.y + (lh - h) / 2
            local dl = imgui.GetWindowDrawList()
            dl:AddRectFilled(V2(p.x, y0), V2(p.x + width, y0 + h), PALU.track, h / 2, 0)
            if max > 0 and v > 0 then
                dl:AddRectFilled(V2(p.x, y0), V2(p.x + math.max(h, width * v / max), y0 + h), col_u32, h / 2, 0)
            end
            imgui.Dummy(V2(width, lh))
        end

        local function right_text(col, s)
            local w = imgui.CalcTextSize(s).x
            imgui.SameLine()
            local avail = imgui.GetContentRegionAvail().x
            if avail > w then
                imgui.SetCursorPosX(imgui.GetCursorPosX() + avail - w)
            end
            text_col(col, s)
        end

        local function card_begin(id, w, h)
            imgui.PushStyleColor(E.ChildBg, PAL.surface)
            local flags = E.Borders
            if h == 0 then
                flags = flags + E.AutoResizeY
            end
            return imgui.BeginChild(id, V2(w, h), flags, 0)
        end

        local function card_end()
            imgui.EndChild()
            imgui.PopStyleColor(1)
        end

        local function toast(msg, bad)
            UI.toast, UI.toast_bad, UI.toast_until = msg, bad, os.clock() + 5
        end

        local function fight_how(f)
            local kind = f.kind == "point" and "point" or "turf"
            if f.manual then
                return kind .. DOT .. "started by hand"
            elseif f.how == "me" then
                return kind .. DOT .. "you started the capture for " .. (f.side or HOST.settings.side)
            elseif f.how == "side" then
                return kind .. DOT .. (f.side or HOST.settings.side) .. " started it"
            elseif f.how == "there" then
                return kind .. DOT .. "you were at it (auto tracked)"
            end
            return kind .. DOT .. "you were in it (/capture answered)"
        end

        local function result_col(r)
            if not r then
                return PAL.green
            elseif r == "Captured" then
                return PAL.green
            elseif r:find("^Lost") then
                return PAL.red
            end
            return PAL.muted
        end

        local function select_entry(e)
            UI.sel = e
            set_buf(UI.note, e and e.note or "")
        end

        local function select_fight(f)
            UI.sel_fight = f
            set_buf(UI.fname, f and f.place or "")
            set_buf(UI.fnote, f and f.note or "")
            UI.del_confirm = nil
        end

        local function show_log(opts)
            UI.tab = "log"
            UI.log_fight, UI.log_who, UI.log_cat = opts.fight, opts.who, nil
            UI.log_who_name = opts.who_name or opts.who
            UI.log_month = opts.month or month_key(os.time())
            set_buf(UI.search, "")
            select_entry(nil)
            UI.rows_sig = nil
        end

        -- header ----------------------------------------------------------------------

        local TABS = {
            { "fights", "Fights", "FLAG" },
            { "log", "Log", "LIST" },
            { "people", "People", "USERS" },
            { "cats", "Categories", "CHART_PIE" },
            { "items", "Mats & drugs", "GUN" },
            { "settings", "Settings", "GEAR" },
        }

        local function draw_header()
            local parts = {}
            if POLL.base then
                parts[#parts + 1] = "Cash " .. money(POLL.base)
            else
                parts[#parts + 1] = "Cash: waiting for it to settle after you spawn"
            end
            if S.bank then
                parts[#parts + 1] = "Bank " .. money(S.bank) .. " (from " .. tostring(S.bank_src or "?") .. ", " .. os.date("%H:%M", S.bank_time or os.time()) .. ")"
            else
                parts[#parts + 1] = "Bank: type /stats once so I can see it"
            end
            muted(table.concat(parts, DOT))
            if UI.toast and os.clock() < UI.toast_until then
                right_text(UI.toast_bad and PAL.red or PAL.green, UI.toast)
            end

            for i, t in ipairs(TABS) do
                if i > 1 then
                    imgui.SameLine(0, 4)
                end
                local active = UI.tab == t[1]
                if active then
                    push_button(PAL.accent_dim, PAL.accent_dim, PAL.accent_dim)
                    imgui.PushStyleColor(E.Text, PAL.text)
                else
                    push_button(PAL.clear, PAL.hover, PAL.press)
                    imgui.PushStyleColor(E.Text, PAL.text2)
                end
                if imgui.Button(icon(t[3]) .. t[2] .. "##tab_" .. t[1]) and UI.tab ~= t[1] then
                    UI.tab = t[1]
                    HOST.settings.tab = t[1]
                    save_settings_soon()
                end
                imgui.PopStyleColor(4)
            end
            local lbl = icon("FILE_EXPORT") .. "Export CSV"
            local w = imgui.CalcTextSize(lbl).x + imgui.GetStyle().FramePadding.x * 2
            imgui.SameLine()
            local avail = imgui.GetContentRegionAvail().x
            if avail > w then
                imgui.SetCursorPosX(imgui.GetCursorPosX() + avail - w)
            end
            if button(lbl .. "##export") then
                local key = (UI.tab == "log" and UI.log_month) or month_key(os.time())
                local ok, name = export_csv(key)
                if ok then
                    toast("Saved " .. name .. " in moonloader\\config\\moneytracker")
                else
                    toast("Couldn't save the CSV. Is it open in Excel?", true)
                end
            end
            if imgui.IsItemHovered() then
                imgui.SetTooltip("%s", "Saves the month you're looking at (Log tab) or this month as a CSV file you can open in Excel.")
            end
            imgui.Separator()
        end

        -- Fights tab --------------------------------------------------------------------

        local function bucket_lines(f, show_zero)
            for _, bk in ipairs(BUCKETS) do
                local v = f.b and f.b[bk] or 0
                if v > 0 or (show_zero and bk ~= "Other") then
                    swatch(PALU[BUCKET_COL[bk]])
                    local name = bk
                    if bk == "Hospital" and (f.deaths or 0) > 0 then
                        name = bk .. DOT .. f.deaths .. (f.deaths == 1 and " death" or " deaths")
                    end
                    text(name)
                    right_text(PAL.text, money(v))
                end
            end
        end

        local function draw_live(fs)
            local f = FIGHTS.cur
            local turf = FIGHTS.turf
            if not f then
                muted("No fight running.")
                imgui.PushTextWrapPos(0)
                muted("One starts by itself when you /capture or start a capture" ..
                    (turf.auto and ", or when you're at any turf or point war for " .. C.TURF_DWELL .. " seconds" or "") ..
                    ", and ends when someone takes control. Everything you spend on guns, heals, vests and hospital bills in between is added to it.")
                imgui.PopTextWrapPos()
                UI.auto_turf[0] = turf.auto
                if imgui.Checkbox("Auto track every turf (only the ones you're at)##autoturf", UI.auto_turf) then
                    turf.set_auto(UI.auto_turf[0])
                    toast(turf.auto and "Auto tracking turfs you're at" or "Only your own /capture starts a fight")
                end
                if turf.auto and turf.near then
                    muted("At " .. turf.near.place .. ": counting it in " ..
                        math.max(0, math.ceil(C.TURF_DWELL - (os.clock() - turf.near.since))) .. "s")
                end
                if button(icon("PLAY") .. "Start a fight by hand##start") then
                    fight_begin(guess_place() or "Fight", "turf", "manual", { manual = true })
                end
                imgui.SameLine()
                muted("or /money fight")
                return
            end
            if imgui.BeginTable("##live", 2, E.SizingStretchProp) then
                imgui.TableSetupColumn("a", E.WidthStretch, 1.1)
                imgui.TableSetupColumn("b", E.WidthStretch, 1)
                imgui.TableNextRow()
                imgui.TableSetColumnIndex(0)
                text_col(PAL.green, "FIGHTING NOW" .. DOT .. dur(os.time() - f.start))
                big(PAL.text, f.place, 1.5)
                muted(fight_how(f))
                if button(icon("STOP") .. "Stop##stopfight") then
                    fight_finish("Stopped by hand")
                end
                imgui.SameLine()
                muted("Ends by itself after " .. C.FIGHT_IDLE_MIN .. " min with nothing happening")
                imgui.TableSetColumnIndex(1)
                label("Spent so far")
                big(PAL.orange, signed(-(f.spent or 0)), 1.6)
                bucket_lines(f, true)
                imgui.EndTable()
            end
        end

        local function build_fight_rows()
            local sig = DB.version .. "|" .. #FIGHTS.list
            if sig == UI.frows_sig then
                return
            end
            UI.frows_sig = sig
            local rows = {}
            for i = #FIGHTS.list, 1, -1 do
                local f = FIGHTS.list[i]
                if (f.spent or 0) > 0 or f.manual or f == FIGHTS.cur then
                    rows[#rows + 1] = f
                end
            end
            UI.frows = rows
        end

        local function draw_fight_detail(f, fs)
            local enter1, enter2
            imgui.AlignTextToFramePadding()
            muted("Name")
            imgui.SameLine()
            imgui.SetNextItemWidth(fs * 13)
            enter1 = imgui.InputText("##fname", UI.fname, ffi.sizeof(UI.fname), E.EnterReturnsTrue)
            imgui.SameLine()
            muted("Note")
            imgui.SameLine()
            imgui.SetNextItemWidth(math.max(fs * 8, imgui.GetContentRegionAvail().x - fs * 4.5))
            enter2 = imgui.InputTextWithHint("##fnote", "What happened? (only you see this)", UI.fnote, ffi.sizeof(UI.fnote),
                E.EnterReturnsTrue)
            imgui.SameLine()
            if button("Save##fsave") or enter1 or enter2 then
                local name = trim(ffi.string(UI.fname))
                local note = trim(ffi.string(UI.fnote))
                f.place = name ~= "" and name or f.place
                f.unknown_place = nil
                f.note = note ~= "" and note or nil
                fights_save_soon()
                UI.frows_sig = nil
                toast("Fight saved")
            end

            local ends = f.finish or os.time()
            muted(os.date("%a %d %b, %H:%M", f.start) .. DOT .. dur(ends - f.start) .. DOT .. fight_how(f))
            imgui.SameLine()
            text_col(result_col(f.result), f.result or "still going")
            right_text(PAL.orange, signed(-(f.spent or 0)))

            local first = true
            for _, bk in ipairs(BUCKETS) do
                local v = f.b and f.b[bk] or 0
                if v > 0 then
                    if not first then
                        imgui.SameLine(0, fs)
                    end
                    first = false
                    swatch(PALU[BUCKET_COL[bk]])
                    local extra = (bk == "Hospital" and (f.deaths or 0) > 0) and (" (" .. f.deaths .. " deaths)") or ""
                    text(bk .. " " .. money(v) .. extra)
                end
            end
            if (f.deaths or 0) > 0 and (f.spent or 0) > 0 then
                muted("That's " .. money(f.spent / f.deaths) .. " for every death.")
            end

            if button(icon("LIST") .. "See every purchase in this fight##fsee", "primary") then
                show_log({ fight = f.id, month = month_key(f.start) })
            end
            imgui.SameLine()
            local confirm = UI.del_confirm == f.id and os.clock() < (UI.del_until or 0)
            if button((confirm and "Click again to delete" or (icon("TRASH") .. "Delete fight")) .. "##fdel", confirm and "danger" or nil) then
                if confirm then
                    fight_delete(f)
                    UI.del_confirm = nil
                    toast("Fight deleted (the money entries stay in the Log)")
                else
                    UI.del_confirm, UI.del_until = f.id, os.clock() + 3
                end
            end
        end

        local function draw_fights()
            local fs = imgui.GetFontSize()
            if card_begin("##livecard", 0, 0) then
                draw_live(fs)
            end
            card_end()

            -- last 7 days
            local s = SUM.fights7 or { total = 0, count = 0, deaths = 0, hosp = 0, guns = 0 }
            if imgui.BeginTable("##f7", 4, E.SizingStretchSame) then
                local cells = {
                    { "Last 7 days on fights", signed(-s.total), PAL.orange, s.count .. (s.count == 1 and " fight" or " fights") },
                    { "Per fight", money(s.count > 0 and s.total / s.count or 0), PAL.text, "average" },
                    { "Deaths", tostring(s.deaths), PAL.red, s.deaths > 0 and (money(s.hosp / s.deaths) .. " hospital each") or "none" },
                    { "Where it goes", s.total > 0 and (math.floor(s.guns * 100 / s.total + 0.5) .. "% guns") or "-", PAL.text, "of fight spending" },
                }
                imgui.TableNextRow()
                for i, c in ipairs(cells) do
                    imgui.TableSetColumnIndex(i - 1)
                    if card_begin("##f7c" .. i, 0, fs * 4.4) then
                        label(c[1])
                        big(c[3], c[2], 1.35)
                        muted(c[4])
                    end
                    card_end()
                end
                imgui.EndTable()
            end

            build_fight_rows()
            local rows = UI.frows
            if UI.sel_fight and not fight_by_id(UI.sel_fight.id) then
                UI.sel_fight = nil
            end
            local detail_h = UI.sel_fight and (imgui.GetFrameHeightWithSpacing() * 4 + fs * 1.6) or 0
            local table_h = math.max(fs * 5, imgui.GetContentRegionAvail().y - detail_h)
            if #rows == 0 then
                muted("No fights yet. They show up here once you've spent something in one.")
            end
            local flags = E.ScrollY + E.RowBg + E.BordersInnerH + E.SizingStretchProp
            if #rows > 0 and imgui.BeginTable("##fights", 7, flags, V2(0, table_h)) then
                imgui.TableSetupScrollFreeze(0, 1)
                imgui.TableSetupColumn("When", E.WidthFixed, fs * 7)
                imgui.TableSetupColumn("Where", E.WidthStretch, 1.4)
                imgui.TableSetupColumn("Length", E.WidthFixed, fs * 4.2)
                imgui.TableSetupColumn("Result", E.WidthStretch, 1)
                imgui.TableSetupColumn("Deaths", E.WidthFixed, fs * 3.4)
                imgui.TableSetupColumn("Spent", E.WidthFixed, fs * 5.6)
                imgui.TableSetupColumn("Spent on", E.WidthFixed, fs * 7)
                imgui.TableHeadersRow()
                local clip = UI.clip_fights
                clip:Begin(#rows)
                while clip:Step() do
                    for i = clip.DisplayStart + 1, clip.DisplayEnd do
                        local f = rows[i]
                        imgui.TableNextRow()
                        imgui.TableSetColumnIndex(0)
                        if imgui.Selectable(os.date("%d %b %H:%M", f.start) .. "##fr" .. f.id, UI.sel_fight == f, E.SpanAllColumns) then
                            select_fight(UI.sel_fight ~= f and f or nil)
                        end
                        imgui.TableSetColumnIndex(1)
                        text(f.place .. (f.note and "  *" or ""))
                        imgui.TableSetColumnIndex(2)
                        muted(dur((f.finish or os.time()) - f.start))
                        imgui.TableSetColumnIndex(3)
                        text_col(result_col(f.result), f.result or "fighting now")
                        imgui.TableSetColumnIndex(4)
                        text(tostring(f.deaths or 0))
                        imgui.TableSetColumnIndex(5)
                        text_col(PAL.orange, signed(-(f.spent or 0)))
                        imgui.TableSetColumnIndex(6)
                        bucket_bar(f.b, f.spent, imgui.GetContentRegionAvail().x)
                    end
                end
                imgui.EndTable()
            end
            if UI.sel_fight then
                if card_begin("##fdetail", 0, 0) then
                    draw_fight_detail(UI.sel_fight, fs)
                end
                card_end()
            end
        end

        -- Log tab -------------------------------------------------------------------------

        local function build_rows()
            local q = trim(ffi.string(UI.search)):lower()
            local sig = table.concat({ DB.version, UI.log_month or "", UI.log_cat or "", q, UI.log_fight or "", UI.log_who or "" }, "|")
            if sig == UI.rows_sig then
                return
            end
            UI.rows_sig = sig
            local rows = {}
            local m = DB.months[UI.log_month] or load_month(UI.log_month)
            local cat, fid, who = UI.log_cat, UI.log_fight, UI.log_who
            local inn, out = 0, 0
            for i = #m.list, 1, -1 do
                local e = m.list[i]
                if (not cat or e.cat == cat) and (not fid or e.fight == fid) and (not who or (e.who and e.who:lower() == who)) then
                    if q == "" or e.msg:lower():find(q, 1, true) or e.cat:lower():find(q, 1, true)
                        or (e.note and e.note:lower():find(q, 1, true)) or (e.who and e.who:lower():find(q, 1, true))
                        or signed(e.amount):find(q, 1, true) then
                        rows[#rows + 1] = e
                        if e.cat ~= OWN_MOVE then
                            if e.amount > 0 then
                                inn = inn + e.amount
                            else
                                out = out - e.amount
                            end
                        end
                    end
                end
            end
            UI.rows, UI.rows_in, UI.rows_out = rows, inn, out
            if UI.sel then
                local still = false
                for _, e in ipairs(rows) do
                    if e == UI.sel then
                        still = true
                        break
                    end
                end
                if not still then
                    select_entry(nil)
                end
            end
        end

        local function summary_card(id, title, p, fs)
            if card_begin(id, 0, fs * 4.4) then
                label(title)
                local net = p and (p.inn - p.out) or 0
                big(amount_col(net), signed(net), 1.35)
                muted("In " .. money(p and p.inn or 0) .. DOT .. "Out " .. money(p and p.out or 0))
            end
            card_end()
        end

        local function draw_entry_detail(e, fs)
            text_col(amount_col(e.amount), signed(e.amount))
            imgui.SameLine()
            muted(os.date("%a %d %b %Y, %H:%M:%S", e.t) .. DOT .. e.account .. (e.who and (DOT .. e.who) or "")
                .. (e.cash and (DOT .. "cash after " .. money(e.cash)) or "") .. (e.bank and (DOT .. "bank after " .. money(e.bank)) or ""))
            local f = fight_by_id(e.fight)
            if f then
                imgui.SameLine()
                text_col(PAL.purple, DOT .. "fight: " .. f.place)
            end
            if e.src == "log" or tostring(e.id):find("^imp") then
                imgui.SameLine()
                muted(DOT .. "from your chat log")
            end
            imgui.PushTextWrapPos(0)
            if e.msg ~= "" then
                text(e.msg)
            else
                muted("Your cash changed but no server message explained it.")
            end
            imgui.PopTextWrapPos()

            imgui.AlignTextToFramePadding()
            muted("Category")
            imgui.SameLine()
            imgui.SetNextItemWidth(fs * 10)
            if imgui.BeginCombo("##ecat", e.cat, E.HeightLarge) then
                for _, c in ipairs(CAT_LIST) do
                    if imgui.Selectable(c, c == e.cat) then
                        set_category(e, c)
                    end
                end
                imgui.EndCombo()
            end
            if e.auto ~= e.cat then
                imgui.SameLine()
                muted("(was " .. e.auto .. ")")
            end
            imgui.SameLine()
            muted("Note")
            imgui.SameLine()
            imgui.SetNextItemWidth(math.max(fs * 8, imgui.GetContentRegionAvail().x - fs * 4.5))
            local enter = imgui.InputTextWithHint("##enote", "Add a note", UI.note, ffi.sizeof(UI.note), E.EnterReturnsTrue)
            imgui.SameLine()
            if button("Save##esave") or enter then
                set_note(e, ffi.string(UI.note))
                toast("Note saved")
            end
        end

        local function draw_log()
            local fs = imgui.GetFontSize()
            if not UI.log_month then
                UI.log_month = month_key(os.time())
            end

            if imgui.BeginTable("##sum", 3, E.SizingStretchSame) then
                imgui.TableNextRow()
                imgui.TableSetColumnIndex(0)
                summary_card("##sday", "Today", SUM.today, fs)
                imgui.TableSetColumnIndex(1)
                summary_card("##sweek", "This week", SUM.week, fs)
                imgui.TableSetColumnIndex(2)
                summary_card("##smonth", month_label(month_key(os.time())), SUM.month, fs)
                imgui.EndTable()
            end

            imgui.SetNextItemWidth(fs * 13)
            imgui.InputTextWithHint("##search", "Search messages, people, notes", UI.search, ffi.sizeof(UI.search))
            imgui.SameLine()
            imgui.SetNextItemWidth(fs * 9)
            if imgui.BeginCombo("##fcat", UI.log_cat or "All categories", E.HeightLarge) then
                if imgui.Selectable("All categories", UI.log_cat == nil) then
                    UI.log_cat = nil
                end
                for _, c in ipairs(CAT_LIST) do
                    if imgui.Selectable(c, UI.log_cat == c) then
                        UI.log_cat = c
                    end
                end
                imgui.EndCombo()
            end
            imgui.SameLine()
            imgui.SetNextItemWidth(fs * 8)
            if imgui.BeginCombo("##fmonth", month_label(UI.log_month), E.HeightLarge) then
                for _, k in ipairs(UI.months) do
                    if imgui.Selectable(month_label(k), k == UI.log_month) then
                        UI.log_month = k
                        select_entry(nil)
                    end
                end
                imgui.EndCombo()
            end
            if UI.log_fight then
                local f = fight_by_id(UI.log_fight)
                imgui.SameLine()
                if button("Fight: " .. (f and f.place or "?") .. "  x##clrf", "primary") then
                    UI.log_fight = nil
                end
            end
            if UI.log_who then
                imgui.SameLine()
                if button("Person: " .. tostring(UI.log_who_name or UI.log_who) .. "  x##clrw", "primary") then
                    UI.log_who = nil
                end
            end

            build_rows()
            local rows = UI.rows
            muted(#rows .. (#rows == 1 and " entry" or " entries") .. DOT .. "in " .. money(UI.rows_in) .. DOT .. "out " .. money(UI.rows_out)
                .. ((UI.log_cat == nil and #rows > 0) and (DOT .. "own bank moves not counted") or "")
                .. (IMPORT.status and (DOT .. IMPORT.status) or ""))

            local detail_h = UI.sel and (imgui.GetFrameHeightWithSpacing() * 3 + imgui.GetTextLineHeightWithSpacing() * 2 + fs) or 0
            local table_h = math.max(fs * 5, imgui.GetContentRegionAvail().y - detail_h)
            local flags = E.ScrollY + E.RowBg + E.BordersInnerH
                + E.SizingStretchProp + E.Resizable
            if #rows == 0 then
                local filtered = UI.log_cat or UI.log_fight or UI.log_who or trim(ffi.string(UI.search)) ~= ""
                muted(filtered and "Nothing matches. Clear the search or filters above." or "Nothing logged this month yet. Every change in your cash shows up here.")
            elseif imgui.BeginTable("##log", 6, flags, V2(0, table_h)) then
                imgui.TableSetupScrollFreeze(0, 1)
                imgui.TableSetupColumn("Time", E.WidthFixed, fs * 6.6)
                imgui.TableSetupColumn("Amount", E.WidthFixed, fs * 6)
                imgui.TableSetupColumn("Category", E.WidthFixed, fs * 8.4)
                imgui.TableSetupColumn("Cash after", E.WidthFixed, fs * 6.2)
                imgui.TableSetupColumn("Bank after", E.WidthFixed, fs * 6.2)
                imgui.TableSetupColumn("Message", E.WidthStretch, 1)
                imgui.TableHeadersRow()
                local clip = UI.clip_log
                clip:Begin(#rows)
                while clip:Step() do
                    for i = clip.DisplayStart + 1, clip.DisplayEnd do
                        local e = rows[i]
                        e._ts = e._ts or os.date("%d %b %H:%M", e.t)
                        e._as = e._as or signed(e.amount)
                        imgui.TableNextRow()
                        imgui.TableSetColumnIndex(0)
                        if imgui.Selectable(e._ts .. "##le" .. e.id, UI.sel == e, E.SpanAllColumns) then
                            select_entry(UI.sel ~= e and e or nil)
                        end
                        imgui.TableSetColumnIndex(1)
                        text_col(e.cat == OWN_MOVE and PAL.muted or amount_col(e.amount), e._as)
                        imgui.TableSetColumnIndex(2)
                        if e.cat == "Unknown" then
                            muted(e.cat)
                        else
                            text(e.cat)
                        end
                        if e.account == "bank" then
                            imgui.SameLine(0, 4)
                            muted("(bank)")
                        end
                        imgui.TableSetColumnIndex(3)
                        e._cs = e._cs or (e.cash and money(e.cash) or "")
                        muted(e._cs)
                        imgui.TableSetColumnIndex(4)
                        e._bs = e._bs or (e.bank and money(e.bank) or "")
                        muted(e._bs)
                        imgui.TableSetColumnIndex(5)
                        if e.msg ~= "" then
                            text(e.msg)
                        else
                            muted("cash changed, no message matched")
                        end
                        if e.note then
                            imgui.SameLine()
                            text_col(PAL.purple, "note: " .. e.note)
                        end
                    end
                end
                imgui.EndTable()
            end
            if UI.sel then
                if card_begin("##edetail", 0, 0) then
                    draw_entry_detail(UI.sel, fs)
                end
                card_end()
            end
        end

        -- People tab ------------------------------------------------------------------------

        local PEOPLE_PERIODS = { { "month", "This month" }, { "last30", "Last 30 days" }, { "all", "All time" } }

        local function people_source()
            local P = SUM.people or {}
            if UI.people_period == "month" then
                return P.month or {}
            elseif UI.people_period == "last30" then
                return P.last30 or {}
            end
            local all = {}
            merge_people(all, P.loaded or {})
            for key, agg in pairs(SCAN.done) do
                if not DB.months[key] then
                    merge_people(all, agg)
                end
            end
            return all
        end

        local function build_people_rows()
            local q = trim(ffi.string(UI.psearch)):lower()
            local sig = table.concat({ SUM.version, UI.people_period, q, SCAN.gen }, "|")
            if sig == UI.prows_sig then
                return
            end
            UI.prows_sig = sig
            local rows = {}
            for key, r in pairs(people_source()) do
                if q == "" or key:find(q, 1, true) then
                    r.key = key
                    r.sent = r.paid + r.wired
                    r.got = r.got_paid + r.got_wired
                    -- formatted once here, not on every frame
                    r.s_paid = r.paid > 0 and money(r.paid) or "-"
                    r.s_wired = r.wired > 0 and money(r.wired) or "-"
                    r.s_sent = r.sent > 0 and money(r.sent) or "-"
                    r.s_got = r.got > 0 and money(r.got) or "-"
                    r.s_net = signed(r.got - r.sent)
                    r.s_last = os.date("%d %b", r.last)
                    rows[#rows + 1] = r
                end
            end
            table.sort(rows, function(a, b)
                if a.sent ~= b.sent then
                    return a.sent > b.sent
                end
                if a.got ~= b.got then
                    return a.got > b.got
                end
                return a.key < b.key
            end)
            UI.prows = rows
        end

        local function person_entries(key)
            local sig = key .. "|" .. DB.version
            if UI.pent_sig == sig then
                return UI.pent
            end
            local list = {}
            for _, m in pairs(DB.months) do
                for _, e in ipairs(m.list) do
                    if e.who and PEOPLE_KIND[e.cat] and e.who:lower() == key then
                        list[#list + 1] = e
                    end
                end
            end
            table.sort(list, function(a, b)
                return a.t > b.t
            end)
            UI.pent_sig, UI.pent = sig, list
            return list
        end

        local function draw_people()
            local fs = imgui.GetFontSize()
            for i, p in ipairs(PEOPLE_PERIODS) do
                if i > 1 then
                    imgui.SameLine(0, 4)
                end
                if button(p[2] .. "##pp" .. p[1], UI.people_period == p[1] and "primary" or nil) then
                    UI.people_period = p[1]
                    if p[1] == "all" then
                        start_people_scan()
                    end
                end
            end
            imgui.SameLine()
            imgui.SetNextItemWidth(fs * 11)
            imgui.InputTextWithHint("##psearch", "Find a person", UI.psearch, ffi.sizeof(UI.psearch))
            if UI.people_period == "all" and SCAN.running then
                imgui.SameLine()
                muted("reading older months...")
            end

            build_people_rows()
            local rows = UI.prows
            local tsent, tgot = 0, 0
            for _, r in ipairs(rows) do
                tsent, tgot = tsent + r.sent, tgot + r.got
            end
            muted("You sent " .. money(tsent) .. " to " .. #rows .. (#rows == 1 and " person" or " people") .. DOT .. "got back " .. money(tgot)
                .. DOT .. "only /pay and /wiretransfer count here")

            local sel = UI.sel_person
            local detail_h = sel and (fs * 9) or 0
            local table_h = math.max(fs * 5, imgui.GetContentRegionAvail().y - detail_h)
            if #rows == 0 then
                muted("Nobody yet. When you /pay or /wiretransfer someone (or they send you money) they show up here.")
            end
            local flags = E.ScrollY + E.RowBg + E.BordersInnerH + E.SizingStretchProp
            if #rows > 0 and imgui.BeginTable("##people", 7, flags, V2(0, table_h)) then
                imgui.TableSetupScrollFreeze(0, 1)
                imgui.TableSetupColumn("Person", E.WidthStretch, 1.5)
                imgui.TableSetupColumn("Paid (/pay)", E.WidthStretch, 1)
                imgui.TableSetupColumn("Wired", E.WidthStretch, 1)
                imgui.TableSetupColumn("Total sent", E.WidthStretch, 1)
                imgui.TableSetupColumn("Got back", E.WidthStretch, 1)
                imgui.TableSetupColumn("Net", E.WidthStretch, 1)
                imgui.TableSetupColumn("Last", E.WidthFixed, fs * 4.4)
                imgui.TableHeadersRow()
                local clip = UI.clip_people
                clip:Begin(#rows)
                while clip:Step() do
                    for i = clip.DisplayStart + 1, clip.DisplayEnd do
                        local r = rows[i]
                        imgui.TableNextRow()
                        imgui.TableSetColumnIndex(0)
                        if imgui.Selectable(r.name .. "##pr" .. r.key, sel == r.key, E.SpanAllColumns) then
                            UI.sel_person = sel ~= r.key and r.key or nil
                            UI.sel_person_name = r.name
                        end
                        imgui.TableSetColumnIndex(1)
                        text_col(r.paid > 0 and PAL.text or PAL.muted, r.s_paid)
                        imgui.TableSetColumnIndex(2)
                        text_col(r.wired > 0 and PAL.text or PAL.muted, r.s_wired)
                        imgui.TableSetColumnIndex(3)
                        text_col(r.sent > 0 and PAL.orange or PAL.muted, r.s_sent)
                        imgui.TableSetColumnIndex(4)
                        text_col(r.got > 0 and PAL.green or PAL.muted, r.s_got)
                        imgui.TableSetColumnIndex(5)
                        text_col(amount_col(r.got - r.sent), r.s_net)
                        imgui.TableSetColumnIndex(6)
                        muted(r.s_last)
                    end
                end
                imgui.EndTable()
            end

            if sel then
                if card_begin("##pdetail", 0, detail_h - imgui.GetStyle().ItemSpacing.y) then
                    local name = UI.sel_person_name or sel
                    text(name)
                    imgui.SameLine()
                    if button(icon("LIST") .. "Show in Log##plog", "primary") then
                        show_log({ who = sel, who_name = name })
                    end
                    imgui.SameLine()
                    muted("everything with " .. name .. " this month, vests and dice too")
                    local list = person_entries(sel)
                    if #list == 0 then
                        muted("Their payments are in older months; pick the month in the Log to see them.")
                    end
                    for i = 1, math.min(#list, 40) do
                        local e = list[i]
                        muted(os.date("%d %b %H:%M", e.t))
                        imgui.SameLine(fs * 6)
                        text(PEOPLE_LABEL[PEOPLE_KIND[e.cat]])
                        imgui.SameLine(fs * 11.5)
                        text_col(amount_col(e.amount), signed(e.amount))
                        if e.note then
                            imgui.SameLine()
                            text_col(PAL.purple, "note: " .. e.note)
                        end
                    end
                end
                card_end()
            end
        end

        -- Categories tab ----------------------------------------------------------------------

        local CAT_PERIODS = { { "today", "Today" }, { "week", "This week" }, { "month", "This month" }, { "last", "Last month" } }

        local function draw_cat_list(title, list, max, col, colu, fs)
            label(title)
            if #list == 0 then
                muted("nothing")
            end
            for _, c in ipairs(list) do
                text(c[1])
                right_text(col, money(c[2]))
                value_bar(c[2], max, imgui.GetContentRegionAvail().x, colu)
            end
        end

        local function draw_cats()
            local fs = imgui.GetFontSize()
            for i, p in ipairs(CAT_PERIODS) do
                if i > 1 then
                    imgui.SameLine(0, 4)
                end
                if button(p[2] .. "##cp" .. p[1], UI.cat_period == p[1] and "primary" or nil) then
                    UI.cat_period = p[1]
                end
            end
            local p = SUM[UI.cat_period] or new_period()
            local sig = SUM.version .. "|" .. UI.cat_period .. "|" .. SUM.day
            if sig ~= UI.crows_sig then
                UI.crows_sig = sig
                local inn, out = {}, {}
                for name, c in pairs(p.cats) do
                    if c.inn > 0 then
                        inn[#inn + 1] = { name, c.inn }
                    end
                    if c.out > 0 then
                        out[#out + 1] = { name, c.out }
                    end
                end
                local by = function(a, b)
                    return a[2] > b[2]
                end
                table.sort(inn, by)
                table.sort(out, by)
                UI.crows = { inn = inn, out = out }
            end
            local net = p.inn - p.out
            imgui.SameLine()
            imgui.SetCursorPosX(imgui.GetCursorPosX() + fs)
            text_col(amount_col(net), "Net " .. signed(net))
            imgui.SameLine()
            muted("in " .. money(p.inn) .. DOT .. "out " .. money(p.out))

            local max = 0
            for _, c in ipairs(UI.crows.inn) do
                max = math.max(max, c[2])
            end
            for _, c in ipairs(UI.crows.out) do
                max = math.max(max, c[2])
            end
            local h = math.max(fs * 5, imgui.GetContentRegionAvail().y - imgui.GetTextLineHeightWithSpacing())
            if imgui.BeginTable("##cats", 2, E.SizingStretchSame + E.ScrollY, V2(0, h)) then
                imgui.TableNextRow()
                imgui.TableSetColumnIndex(0)
                draw_cat_list("Money in", UI.crows.inn, max, PAL.green, PALU.green, fs)
                imgui.TableSetColumnIndex(1)
                draw_cat_list("Money out", UI.crows.out, max, PAL.orange, PALU.orange, fs)
                imgui.EndTable()
            end
            muted("Own bank moves (withdraw and deposit) aren't counted. Click a row in the Log to change its category.")
        end

        -- Mats & drugs tab ------------------------------------------------------------------

        local ITEM_PERIODS = { { "today", "Today" }, { "week", "This week" }, { "month", "This month" } }

        function ITEMS.amount(item, n)
            return item == "mats" and commas(n) or (commas(n) .. " g")
        end

        function ITEMS.draw_cards(sum, fs)
            if not imgui.BeginTable("##isum", 3, E.SizingStretchSame) then
                return
            end
            imgui.TableNextRow()
            for i, p in ipairs(ITEM_PERIODS) do
                imgui.TableSetColumnIndex(i - 1)
                local s = sum[p[1]]
                if card_begin("##ic" .. p[1], 0, fs * 5.6) then
                    label(p[1] == "month" and month_label(month_key(os.time())) or p[2])
                    for _, k in ipairs(ITEMS.ORDER) do
                        local it = s.items[k]
                        local net = it.inn - it.out
                        text(ITEMS.NAMES[k])
                        right_text(net == 0 and PAL.muted or amount_col(net), (net > 0 and "+" or (net < 0 and "-" or "")) .. ITEMS.amount(k, math.abs(net)))
                        if imgui.IsItemHovered() then
                            imgui.SetTooltip("%s", "In " .. ITEMS.amount(k, it.inn) .. ", out " .. ITEMS.amount(k, it.out) .. " (storage moves not counted)")
                        end
                    end
                end
                card_end()
            end
            imgui.EndTable()
        end

        function ITEMS.draw_reasons(sum, fs)
            for i, p in ipairs(ITEM_PERIODS) do
                if i > 1 then
                    imgui.SameLine(0, 4)
                end
                if button(p[2] .. "##ip" .. p[1], UI.item_period == p[1] and "primary" or nil) then
                    UI.item_period = p[1]
                end
            end
            imgui.SameLine()
            muted("Why it changed")
            local cats = sum[UI.item_period].cats
            local rows = {}
            for _, c in ipairs(ITEMS.CATS) do
                if cats[c] then
                    rows[#rows + 1] = c
                end
            end
            for c in pairs(cats) do
                local known = false
                for _, k in ipairs(ITEMS.CATS) do
                    known = known or k == c
                end
                if not known then
                    rows[#rows + 1] = c
                end
            end
            if #rows == 0 then
                muted("Nothing changed in this time.")
                return
            end
            local h = math.min(fs * 9, (#rows + 1) * imgui.GetTextLineHeightWithSpacing() + fs)
            if imgui.BeginTable("##ireasons", 4, E.SizingStretchSame + E.RowBg + E.ScrollY, V2(0, h)) then
                imgui.TableSetupScrollFreeze(0, 1)
                imgui.TableSetupColumn("Reason", E.WidthStretch, 1)
                for _, k in ipairs(ITEMS.ORDER) do
                    imgui.TableSetupColumn(ITEMS.NAMES[k], E.WidthStretch, 1)
                end
                imgui.TableHeadersRow()
                for _, c in ipairs(rows) do
                    imgui.TableNextRow()
                    imgui.TableSetColumnIndex(0)
                    if c == "Unknown" or c == "Storage" then
                        muted(c)
                    else
                        text(c)
                    end
                    for j, k in ipairs(ITEMS.ORDER) do
                        imgui.TableSetColumnIndex(j)
                        local v = cats[c][k]
                        if v == 0 then
                            muted("-")
                        else
                            text_col(amount_col(v), (v > 0 and "+" or "-") .. ITEMS.amount(k, math.abs(v)))
                        end
                    end
                end
                imgui.EndTable()
            end
        end

        function ITEMS.build_rows()
            local key = UI.item_month or month_key(os.time())
            local m = ITEMS.months[key] or ITEMS.load_month(key)
            local sig = ITEMS.version .. "|" .. key .. "|" .. tostring(UI.item_filter)
            if sig == UI.irows_sig then
                return UI.irows
            end
            local rows = {}
            for i = #m.list, 1, -1 do
                local e = m.list[i]
                if not UI.item_filter or e.item == UI.item_filter then
                    rows[#rows + 1] = e
                end
            end
            UI.irows, UI.irows_sig = rows, sig
            return rows
        end

        function ITEMS.draw_detail(e, fs)
            text_col(amount_col(e.n), (e.n > 0 and "+" or "-") .. ITEMS.amount(e.item, math.abs(e.n)) .. " " .. ITEMS.NAMES[e.item]:lower())
            imgui.SameLine()
            muted(os.date("%a %d %b %Y, %H:%M:%S", e.t) .. (e.who and (DOT .. e.who) or "")
                .. (e.after and (DOT .. "after: " .. ITEMS.amount(e.item, e.after)) or ""))
            imgui.PushTextWrapPos(0)
            if e.msg ~= "" then
                text(e.msg)
            else
                muted("No message.")
            end
            imgui.PopTextWrapPos()
            imgui.AlignTextToFramePadding()
            muted("Reason")
            imgui.SameLine()
            imgui.SetNextItemWidth(fs * 10)
            if imgui.BeginCombo("##icat", e.cat, E.HeightLarge) then
                for _, c in ipairs(ITEMS.CATS) do
                    if imgui.Selectable(c, c == e.cat) then
                        ITEMS.set_category(e, c)
                    end
                end
                imgui.EndCombo()
            end
        end

        local function draw_items()
            local fs = imgui.GetFontSize()
            if not UI.clip_items then
                UI.clip_items = imgui.ImGuiListClipper()
            end
            UI.item_period = UI.item_period or "today"
            local parts = {}
            for _, k in ipairs(ITEMS.ORDER) do
                if ITEMS.bal[k] then
                    parts[#parts + 1] = ITEMS.NAMES[k] .. " " .. ITEMS.amount(k, ITEMS.bal[k])
                end
            end
            if #parts > 0 then
                muted("You have " .. table.concat(parts, DOT) .. " (" .. tostring(ITEMS.bal_src or "?") .. ", "
                    .. os.date("%H:%M", ITEMS.bal_t or os.time()) .. ")")
            else
                muted("Type /stats once so I can see how much you have. Changes are logged either way.")
            end

            local sum = ITEMS.totals()
            ITEMS.draw_cards(sum, fs)
            ITEMS.draw_reasons(sum, fs)

            imgui.SetNextItemWidth(fs * 8)
            if imgui.BeginCombo("##ifilter", UI.item_filter and ITEMS.NAMES[UI.item_filter] or "Everything", E.HeightLarge) then
                if imgui.Selectable("Everything", UI.item_filter == nil) then
                    UI.item_filter = nil
                end
                for _, k in ipairs(ITEMS.ORDER) do
                    if imgui.Selectable(ITEMS.NAMES[k], UI.item_filter == k) then
                        UI.item_filter = k
                    end
                end
                imgui.EndCombo()
            end
            imgui.SameLine()
            UI.item_month = UI.item_month or month_key(os.time())
            imgui.SetNextItemWidth(fs * 8)
            if imgui.BeginCombo("##imonth", month_label(UI.item_month), E.HeightLarge) then
                if os.clock() - (UI.item_months_at or -100) > 30 then
                    UI.item_months, UI.item_months_at = ITEMS.months_list(), os.clock()
                end
                for _, k in ipairs(UI.item_months) do
                    if imgui.Selectable(month_label(k), k == UI.item_month) then
                        UI.item_month, UI.item_sel = k, nil
                    end
                end
                imgui.EndCombo()
            end
            local rows = ITEMS.build_rows()
            imgui.SameLine()
            muted(#rows .. (#rows == 1 and " change" or " changes"))

            local detail_h = UI.item_sel and (imgui.GetFrameHeightWithSpacing() * 2 + imgui.GetTextLineHeightWithSpacing() * 2 + fs) or 0
            local table_h = math.max(fs * 5, imgui.GetContentRegionAvail().y - detail_h)
            if #rows == 0 then
                muted("Nothing logged this month yet. Using, giving, getting or storing mats, pot or crack shows up here.")
            elseif imgui.BeginTable("##ilog", 6, E.ScrollY + E.RowBg + E.BordersInnerH + E.SizingStretchProp + E.Resizable, V2(0, table_h)) then
                imgui.TableSetupScrollFreeze(0, 1)
                imgui.TableSetupColumn("Time", E.WidthFixed, fs * 6.6)
                imgui.TableSetupColumn("Item", E.WidthFixed, fs * 4.6)
                imgui.TableSetupColumn("Change", E.WidthFixed, fs * 5.6)
                imgui.TableSetupColumn("Reason", E.WidthFixed, fs * 6)
                imgui.TableSetupColumn("After", E.WidthFixed, fs * 5.6)
                imgui.TableSetupColumn("Message", E.WidthStretch, 1)
                imgui.TableHeadersRow()
                local clip = UI.clip_items
                clip:Begin(#rows)
                while clip:Step() do
                    for i = clip.DisplayStart + 1, clip.DisplayEnd do
                        local e = rows[i]
                        e._ts = e._ts or os.date("%d %b %H:%M", e.t)
                        imgui.TableNextRow()
                        imgui.TableSetColumnIndex(0)
                        if imgui.Selectable(e._ts .. "##ie" .. e.id, UI.item_sel == e, E.SpanAllColumns) then
                            UI.item_sel = UI.item_sel ~= e and e or nil
                        end
                        imgui.TableSetColumnIndex(1)
                        text(ITEMS.NAMES[e.item])
                        imgui.TableSetColumnIndex(2)
                        text_col(amount_col(e.n), (e.n > 0 and "+" or "-") .. ITEMS.amount(e.item, math.abs(e.n)))
                        imgui.TableSetColumnIndex(3)
                        if e.cat == "Unknown" or e.cat == "Storage" then
                            muted(e.cat)
                        else
                            text(e.cat)
                        end
                        imgui.TableSetColumnIndex(4)
                        muted(e.after and ITEMS.amount(e.item, e.after) or "")
                        imgui.TableSetColumnIndex(5)
                        text(e.msg)
                    end
                end
                imgui.EndTable()
            end
            if UI.item_sel then
                if card_begin("##idetail", 0, 0) then
                    ITEMS.draw_detail(UI.item_sel, fs)
                end
                card_end()
            end
        end

        -- Settings tab ------------------------------------------------------------------------

        -- Settings tab: drawn by the host (each one has different keys and HUD options)
        local function draw_settings()
            if HOST.draw_settings then
                HOST.draw_settings()
            else
                muted("Nothing to set here.")
            end
        end

        local TAB_DRAW = { fights = draw_fights, log = draw_log, people = draw_people, cats = draw_cats, items = draw_items, settings = draw_settings }

        local function draw_paused()
            label("Switched off")
            imgui.PushTextWrapPos(0)
            text("Forbes has the money tracker built in and is tracking right now, so this separate copy stays off " ..
                "(nothing is counted twice). Open it from the Forbes menu (Money Tracker page) or with Alt+4. Both use the same history.")
            imgui.PopTextWrapPos()
        end

        local function draw_body()
            if not PAL.text then
                init_palette()
            end
            if not UI.clip_log then
                UI.clip_log = imgui.ImGuiListClipper()
                UI.clip_fights = imgui.ImGuiListClipper()
                UI.clip_people = imgui.ImGuiListClipper()
            end
            if M.paused then
                return draw_paused()
            end
            if not S.ready then
                muted("Loading your money history...")
                return
            end
            if os.clock() - (UI.months_at or -100) > 30 then
                UI.months, UI.months_at = list_months(), os.clock()
            end
            draw_header()
            local draw = TAB_DRAW[UI.tab] or draw_fights
            draw()
        end

        local recover_state
        pcall(function()
            recover_state = ffi.new("ImGuiErrorRecoveryState")
        end)

        -- draws the tabs inside the host's window or page. An error is logged and ImGui is put back the way
        -- it was before the tabs started, so the rest of the window (or the Forbes menu) keeps working.
        local function draw_body_safe()
            local io, old_assert
            if recover_state then
                pcall(imgui.ErrorRecoveryStoreState, recover_state)
                pcall(function()
                    io = imgui.GetIO()
                    old_assert = io.ConfigErrorRecoveryEnableAssert
                    io.ConfigErrorRecoveryEnableAssert = false
                end)
            end
            local ok, err = pcall(draw_body)
            if not ok then
                report("window", err)
                UI.errors = UI.errors + 1
                if recover_state then
                    pcall(imgui.ErrorRecoveryTryToRecoverState, recover_state)
                end
            end
            if io and old_assert ~= nil then
                pcall(function()
                    io.ConfigErrorRecoveryEnableAssert = old_assert
                end)
            end
            return ok
        end

        W.tab_ok = function(id)
            return TAB_DRAW[id] ~= nil
        end
        W.draw_body_safe = draw_body_safe
        W.toast = toast
        W.select_fight = select_fight
        W.select_entry = select_entry
        W.show_log = show_log
        W.ui = {
            PAL = PAL, PALU = PALU, E = E, V2 = V2, init_palette = init_palette, icon = icon, text = text,
            text_col = text_col, muted = muted, label = label, big = big, button = button, set_buf = set_buf,
            toast = toast, right_text = right_text,
        }
    end

    -------------------------------------------------------------------------------
    -- what the hosts call
    -------------------------------------------------------------------------------

    -- the HUD box: lines with {RRGGBB} colours (Forbes draws them with TextRGB) plus the plain values
    local function update_hud_state()
        local ok, spawned = pcall(sampIsLocalPlayerSpawned)
        UI.hud_ok = ok and spawned or false
        local f = FIGHTS.cur
        if f then
            UI.hud_fight = f.place
            UI.hud_fight_line = signed(-(f.spent or 0)) .. DOT .. (f.deaths or 0) .. ((f.deaths or 0) == 1 and " death" or " deaths")
        else
            UI.hud_fight = nil
        end
        local lines = {
            "{A9A3B2}MONEY TODAY",
            (SUM.hud_pos ~= false and "{7BD88F}" or "{F2A65A}") .. (SUM.hud_net or "$0"),
            "{A9A3B2}" .. (SUM.hud_sub or ""),
        }
        if UI.hud_fight then
            lines[#lines + 1] = "{A9A3B2}FIGHT" .. DOT .. UI.hud_fight
            lines[#lines + 1] = "{F2A65A}" .. (UI.hud_fight_line or "")
        end
        UI.hud_rgb = lines
    end

    local last_me_check = 0

    function M.tick()
        if not S.ready or M.paused then
            return
        end
        local c = os.clock()
        if not S.me or c - last_me_check > 10 then
            last_me_check = c
            refresh_me()
        end
        safe("cash", poll_cash)
        resolve_due()
        safe("messages", expire_msgs)
        if S.stmt and c - S.stmt.t > 5 then
            S.stmt = nil
        end
        local f = FIGHTS.cur
        if f and os.time() - (f.last or f.start) > C.FIGHT_IDLE_MIN * 60 then
            fight_finish("No result seen", f.last or f.start)
        end
        if SUM.version ~= DB.version or SUM.day ~= os.date("%Y-%m-%d") then
            safe("totals", recompute)
        end
        for _, m in pairs(DB.months) do
            if m.dirty_at and c - m.dirty_at > 2 then
                save_month(m)
            end
        end
        if FIGHTS.dirty_at and c - FIGHTS.dirty_at > 2 then
            fights_save_now()
        end
        safe("turfs", FIGHTS.turf.tick)
        safe("items", ITEMS.tick)
        safe("hud", update_hud_state)
        safe("coverage", IMPORT.cover_tick)
        safe("chat log import", IMPORT.step)
    end

    function M.save_all()
        if M.paused then
            return -- another copy owns the files right now
        end
        for _, m in pairs(DB.months) do
            if m.dirty_at then
                save_month(m)
            end
        end
        if S.ready then
            fights_save_now()
            if FIGHTS.turf.dirty_at then
                safe("save turfs", FIGHTS.turf.save_now)
            end
            safe("coverage", IMPORT.cover_save)
            safe("save items", ITEMS.save_all)
        end
    end

    local function load_all(yield)
        fights_load()
        safe("items", ITEMS.load)
        local ck = month_key(os.time())
        load_month(prev_month_key(ck), yield)
        load_month(ck, yield)
        recompute()
        fights_resume()
        recompute()
    end

    function M.start(yield)
        if not doesDirectoryExist(HOST.dir) then
            createDirectory(HOST.dir)
        end
        math.randomseed(os.time() + math.floor((os.clock() % 1) * 100000))
        load_all(yield)
        UI.tab = W.tab_ok(HOST.settings.tab) and HOST.settings.tab or "fights"
        S.ready = true
        safe("hud", update_hud_state)
    end

    -- the separate copy steps aside while Forbes is tracking, and reads the files again when it takes back over
    function M.pause(on)
        on = on and true or false
        if on == (M.paused or false) then
            return
        end
        M.paused = on
        POLL.base, POLL.cand, POLL.seen = nil, nil, nil
        for i = #PENDING, 1, -1 do
            PENDING[i] = nil
        end
        MSGS = {}
        IMPORT.reset()
        if not on and S.ready then
            DB.months = {}
            FIGHTS.list, FIGHTS.cur = {}, nil
            SCAN.done = {}
            UI.sel, UI.sel_fight, UI.sel_person = nil, nil, nil
            UI.rows_sig, UI.frows_sig, UI.prows_sig, UI.crows_sig = nil, nil, nil, nil
            UI.irows_sig, UI.item_sel = nil, nil
            safe("reload", load_all)
        end
    end

    function M.on_chat(color, text)
        if M.paused then
            return
        end
        safe("chat", on_chat, color, text)
    end

    function M.on_dialog(id, style, title, b1, b2, body)
        if M.paused then
            return
        end
        safe("dialog", on_dialog, id, style, title, b1, b2, body)
    end

    local function key_text()
        local ok, t = pcall(HOST.key_text)
        return ok and tostring(t or "") or "?"
    end

    local function command(arg)
        arg = trim(tostring(arg or "")):lower()
        if M.paused then
            say("Forbes has the money tracker built in right now: open it from the Forbes menu or with Alt+4.")
            return
        end
        if arg == "" then
            pcall(HOST.open)
        elseif arg == "fight" then
            if FIGHTS.cur then
                local f = FIGHTS.cur
                fight_finish("Stopped by hand")
                say("Fight stopped. " .. f.place .. " cost you " .. money(f.spent or 0) .. ".")
            else
                fight_begin(guess_place() or "Fight", "turf", "manual", { manual = true })
                say("Fight started. Type /money fight again to stop it.")
            end
        elseif arg == "turfs" then
            FIGHTS.turf.set_auto(not FIGHTS.turf.auto)
            say(FIGHTS.turf.auto and "Auto tracking every turf: a war counts once you're at it." or
                "Auto tracking off: only your own /capture starts a fight.")
        elseif arg == "hud" then
            if HOST.toggle_hud then
                local ok, on = pcall(HOST.toggle_hud)
                if ok then
                    say("HUD box " .. (on and "on" or "off") .. ".")
                end
            end
        elseif arg == "items" or arg == "mats" or arg == "drugs" then
            UI.tab = "items"
            HOST.settings.tab = "items"
            save_settings_soon()
            pcall(HOST.open)
        elseif arg == "import" then
            IMPORT.step(true)
            say("Reading your chat logs for money the tracker missed. New entries show up in the Log tab in a few seconds.")
        elseif arg == "export" then
            local ok, name = export_csv(month_key(os.time()))
            say(ok and ("Saved " .. name .. " in moonloader\\config\\moneytracker.") or "Couldn't save the CSV. Is it open in Excel?")
        else
            say("/money opens it (or " .. key_text() .. "). /money fight starts or stops a fight. /money turfs turns auto turf tracking on or off. /money hud shows the HUD box. /money items shows your mats, pot and crack. /money export saves this month as CSV. /money import reads your chat logs again.")
        end
    end

    function M.command(arg)
        safe("/money", command, arg)
    end

    function M.hud_visible()
        return S.ready and not M.paused and UI.hud_ok == true
    end

    function M.hud_rgb()
        return UI.hud_rgb or {}
    end

    function M.hud()
        return { net = SUM.hud_net, pos = SUM.hud_pos, sub = SUM.hud_sub, fight = UI.hud_fight, fight_line = UI.hud_fight_line }
    end

    M.paused = false
    M.draw_body_safe = W.draw_body_safe
    M.toast = W.toast
    M.ui = W.ui
    M.UI = UI
    M.S = S
    M.POLL_MS = C.POLL_MS
    M.DOT = DOT
    M.VERSION = "1.4"
    M.util = {
        json = json, read_file = read_file, write_file_atomic = write_file_atomic, file_exists = file_exists, trim = trim,
        money = money, signed = signed, data_path = data_path, month_key = month_key,
    }

    -- offline tests only
    M._t = {
        S = S, POLL = POLL, MSGS = function() return MSGS end, PENDING = PENDING, DB = DB, FIGHTS = FIGHTS, SUM = SUM, IMPORT = IMPORT,
        UI = UI, HOST = HOST, json = json, recompute = recompute, label_change = label_change, export_csv = export_csv,
        item_cat = item_cat, keyword_cat = keyword_cat, set_category = set_category, set_note = set_note,
        fight_begin = fight_begin, fight_finish = fight_finish, fight_delete = fight_delete, select_fight = W.select_fight,
        select_entry = W.select_entry, show_log = W.show_log, scan_month_people = scan_month_people,
        start_people_scan = start_people_scan, SCAN = SCAN, list_months = list_months, commas = commas, signed = signed,
        short = short, week_start = week_start, ITEMS = ITEMS,
    }

    return M
end)()

-- the updater (src/updater.lua)
local new_updater = (function()
    -------------------------------------------------------------------------------
    -- updates: looks on GitHub for a newer Money Tracker and installs it only when you type /moneyupdate
    -------------------------------------------------------------------------------
    -- The update folder (UPDATE_URL at the top of moneytracker.lua) holds two files:
    --   version.txt       first line the version (1.3), the next line a short note about what changed
    --   moneytracker.lua  the script itself
    -- It only reads those two files. It never sends anything to the game server.

    return function(deps)
        local say, report, util = deps.say, deps.report, deps.util
        local DIR, SEP = deps.dir, deps.sep

        local Up = {
            url = deps.url or "",
            mine = deps.version,
            available = nil, -- { version = "1.3", note = "..." } once a newer one is found
            busy = false,
        }

        -- MoonLoader's download states (moonloader.lua); the numbers are the fallback
        local ST_END = 58
        pcall(function()
            local ds = require("moonloader").download_status
            ST_END = ds.STATUSEX_ENDDOWNLOAD or ST_END
        end)

        local function parse_version(s)
            local v = tostring(s or ""):match("^%s*[vV]?(%d+[%.%d]*)")
            if not v then
                return nil
            end
            local t = {}
            for n in v:gmatch("%d+") do
                t[#t + 1] = tonumber(n)
            end
            return t, v:gsub("%.+$", "")
        end

        -- true when version a is newer than version b
        local function newer(a, b)
            local x, y = parse_version(a), parse_version(b)
            if not x or not y then
                return false
            end
            for i = 1, math.max(#x, #y) do
                local p, q = x[i] or 0, y[i] or 0
                if p ~= q then
                    return p > q
                end
            end
            return false
        end

        local function base_url()
            local u = util.trim(tostring(Up.url or ""))
            if u == "" then
                return nil
            end
            if u:sub(-1) ~= "/" then
                u = u .. "/"
            end
            return u
        end

        local function update_dir()
            local d = DIR .. SEP .. "update"
            if not doesDirectoryExist(d) then
                createDirectory(d)
            end
            return d
        end

        -- downloads one file and returns its text; call it inside a lua_thread
        local function fetch(name)
            local path = update_dir() .. SEP .. name .. ".download"
            os.remove(path)
            local done = false
            local url = base_url() .. name .. "?t=" .. os.time() -- skips the Windows download cache
            local ok, err = pcall(downloadUrlToFile, url, path, function(_, status)
                pcall(function()
                    if status == ST_END then
                        done = true
                    end
                end)
            end)
            if not ok then
                return nil, "download failed: " .. tostring(err)
            end
            local give_up = os.clock() + 30
            while not done and os.clock() < give_up do
                wait(100)
            end
            local s = util.read_file(path)
            os.remove(path)
            if not done then
                return nil, "timed out"
            end
            if not s or s == "" then
                return nil, "nothing came back"
            end
            return s
        end

        -- nil when the downloaded script is fine, otherwise why not
        local function verify(s, want)
            if #s < 50000 or #s > 5000000 then
                return "wrong size (" .. #s .. " bytes)"
            end
            if not s:find('script_name("Money Tracker")', 1, true) or not s:find('script_author("Tay Forbes")', 1, true) then
                return "not the Money Tracker"
            end
            local v = s:match('script_version%("([^"]+)"%)')
            if v ~= want then
                return "says version " .. tostring(v) .. ", expected " .. want
            end
            if s:find("sampSendChat%s*[%(\"'{]") then
                return "it would send chat"
            end
            local compile = loadstring or load
            local fn, err = compile(s, "=moneytracker update")
            if not fn then
                return "it doesn't load: " .. tostring(err)
            end
            return nil
        end

        local function do_check(manual, auto)
            if not base_url() then
                if manual then
                    say("Updates aren't set up in this copy (UPDATE_URL at the top of the file is empty).")
                end
                return
            end
            local s, err = fetch("version.txt")
            if not s then
                report("update check", err)
                if manual then
                    say("Couldn't check for updates (" .. tostring(err):sub(1, 60) .. ").")
                end
                return
            end
            s = s:gsub("^\239\187\191", "")
            local first, rest = s:match("^([^\r\n]*)\r?\n?(.*)$")
            local _, v = parse_version(first)
            if not v then
                report("update check", "version.txt doesn't start with a version")
                if manual then
                    say("Couldn't check for updates (the version file looks wrong).")
                end
                return
            end
            if newer(v, Up.mine) then
                local note = util.trim((rest or ""):match("^([^\r\n]*)") or "")
                Up.available = { version = v, note = note }
                if auto then
                    say("Money Tracker " .. v .. " is out (you have " .. Up.mine .. "). Installing it now (turn this off in Settings).")
                else
                    say("Money Tracker " .. v .. " is out (you have " .. Up.mine .. "). Type {7BD88F}/moneyupdate{E6E1E5} to install it.")
                end
                if note ~= "" then
                    say("What's new: " .. note:sub(1, 90))
                end
            else
                Up.available = nil
                if manual then
                    say("You have the newest Money Tracker (" .. Up.mine .. ").")
                end
            end
        end

        local function do_install(auto)
            local want = Up.available and Up.available.version
            if not want then
                return
            end
            Up.bad = want -- cleared once it's installed; the automatic check won't retry a version that failed
            say("Downloading Money Tracker " .. want .. "...")
            local s, err = fetch("moneytracker.lua")
            if not s then
                say("Download failed (" .. tostring(err):sub(1, 60) .. "). Nothing was changed.")
                return
            end
            local why = verify(s, want)
            if why then
                report("update", why)
                say("The download didn't look right (" .. why:sub(1, 60) .. "). Nothing was changed.")
                return
            end
            local me = thisScript().path
            local old = me and util.read_file(me)
            if not old then
                say("Couldn't read this script's own file. Nothing was changed.")
                return
            end
            -- keep the old file: config\moneytracker\backup\moneytracker-1.2-20261201-0930.lua
            local bdir = DIR .. SEP .. "backup"
            if not doesDirectoryExist(bdir) then
                createDirectory(bdir)
            end
            local bname = "moneytracker-" .. Up.mine .. "-" .. os.date("%Y%m%d-%H%M%S") .. ".lua"
            local bok = util.write_file_atomic(bdir .. SEP .. bname, old)
            if not bok or util.read_file(bdir .. SEP .. bname) ~= old then
                say("Couldn't save a backup of the old version, so nothing was changed.")
                return
            end
            local wok, werr = util.write_file_atomic(me, s)
            if not wok then
                report("update", werr)
                util.write_file_atomic(me, old)
                say("Couldn't replace the script (" .. tostring(werr):sub(1, 50) .. "). The old version is still in place.")
                return
            end
            Up.bad = nil
            Up.available = nil
            -- an automatic update waits for the money window to be closed before it reloads
            if auto and deps.can_reload then
                while not deps.can_reload() do
                    wait(1000)
                end
            end
            say("Updated to " .. want .. ". The old one is saved in moonloader\\config\\moneytracker\\backup\\. Reloading...")
            wait(500)
            thisScript():reload()
        end

        local function run(tag, fn, ...)
            if Up.busy then
                say("Still working on the last update request.")
                return
            end
            Up.busy = true
            local args = { ... }
            lua_thread.create(function()
                local ok, err = pcall(fn, unpack(args))
                Up.busy = false
                if not ok then
                    report(tag, err)
                    say("The update hit an error and stopped. Nothing was changed. Details are in moonloader.log.")
                end
            end)
        end

        -- a little after you load in (and again every every_ms if given). Says something only when there's a newer
        -- version, and installs it by itself when "Install it by itself" is on.
        function Up.start_auto(first_ms, every_ms)
            if not base_url() then
                return
            end
            lua_thread.create(function()
                local ok, err = pcall(function()
                    wait(first_ms or 10000)
                    while true do
                        if deps.checks_on() and not Up.busy then
                            Up.busy = true
                            local ok2, err2 = pcall(function()
                                local auto = deps.auto_on()
                                if not Up.available then
                                    do_check(false, auto)
                                end
                                if auto and Up.available and Up.bad ~= Up.available.version then
                                    do_install(true)
                                end
                            end)
                            Up.busy = false
                            if not ok2 then
                                report("auto update", err2)
                            end
                        end
                        if not every_ms then
                            break
                        end
                        wait(every_ms)
                    end
                end)
                if not ok then
                    report("update loop", err)
                end
            end)
        end

        function Up.check()
            run("update check", do_check, true)
        end

        -- /moneyupdate: installs a version you were told about; otherwise it checks first and tells you
        function Up.command(arg)
            arg = util.trim(tostring(arg or "")):lower()
            if Up.available and arg ~= "check" then
                run("update", do_install)
                return
            end
            if base_url() and not Up.busy then
                say("Checking for updates...")
            end
            Up.check()
        end

        Up.newer = newer
        Up.verify = verify
        return Up
    end
end)()

-------------------------------------------------------------------------------
-- the separate version: its own window, HUD box, settings and keys
-------------------------------------------------------------------------------

local function try_require(name)
    local ok, mod = pcall(require, name)
    if ok and type(mod) == "table" then
        return mod
    end
    return nil
end

local imgui = try_require("upmimgui") or try_require("mimgui")
-- the tabs are ImGui tables (ImGui 1.80 or newer). An older mimgui only throws errors, so treat it as missing.
local IMGUI_TOO_OLD = false
if imgui then
    local ok, has = pcall(function()
        return imgui.BeginTable ~= nil and imgui.TableFlags ~= nil and imgui.TableFlags.ScrollY ~= nil
    end)
    if not ok or not has then
        imgui, IMGUI_TOO_OLD = nil, true
    end
end
local sampev = try_require("samp.events")
local fa = try_require("fAwesome7")
local vkeys = try_require("vkeys")

local U = Core.util
local UI = Core.UI
local DOT = Core.DOT
local SEP = package.config:sub(1, 1)
local DIR = getWorkingDirectory() .. SEP .. "config" .. SEP .. "moneytracker"

local function report(tag, err)
    print("[MoneyTracker] " .. tostring(tag) .. ": " .. tostring(err))
end

local function safe(tag, fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then
        report(tag, err)
    end
    return ok
end

local function say(msg)
    pcall(sampAddChatMessage, "{7BD88F}[Money]{E6E1E5} " .. msg, 0xE6E1E5)
end

-- settings.json ---------------------------------------------------------------

local TAB_IDS = { fights = true, log = true, people = true, cats = true, settings = true }

local settings = {
    hotkey = { vk = 0x34, alt = true, ctrl = false, shift = false }, -- Alt+4 (Forbes uses Alt+J, Alt+X, Alt+Q)
    hud = false,
    hud_corner = 3, -- 1 top left, 2 top right, 3 bottom right, 4 bottom left
    side = "Law Enforcement",
    win = nil,
    tab = "fights",
    update_check = true, -- look for a newer version on GitHub when you load in
    auto_install = true, -- and install it without asking
}

local settings_dirty_at = nil

local function save_settings_soon()
    settings_dirty_at = os.clock()
end

local function save_settings_now()
    settings_dirty_at = nil
    local ok, err = U.write_file_atomic(DIR .. SEP .. "settings.json", U.json.encode(settings) .. "\n")
    if not ok then
        report("save settings", err)
    end
end

local function load_settings()
    local s = U.read_file(DIR .. SEP .. "settings.json")
    if not s then
        return
    end
    local ok, t = pcall(U.json.decode, s)
    if not ok or type(t) ~= "table" then
        report("settings.json", t)
        return
    end
    local hk = t.hotkey
    if type(hk) == "table" and tonumber(hk.vk) then
        settings.hotkey = { vk = math.floor(tonumber(hk.vk)), alt = hk.alt == true, ctrl = hk.ctrl == true, shift = hk.shift == true }
    end
    if type(t.hud) == "boolean" then
        settings.hud = t.hud
    end
    local c = tonumber(t.hud_corner)
    if c and c >= 1 and c <= 4 then
        settings.hud_corner = math.floor(c)
    end
    if type(t.side) == "string" and t.side ~= "" then
        settings.side = t.side
    end
    local w = t.win
    if type(w) == "table" and tonumber(w.x) and tonumber(w.y) and tonumber(w.w) and tonumber(w.h) then
        settings.win = { x = tonumber(w.x), y = tonumber(w.y), w = tonumber(w.w), h = tonumber(w.h) }
    end
    if type(t.tab) == "string" and TAB_IDS[t.tab] then
        settings.tab = t.tab
    end
    if type(t.update_check) == "boolean" then
        settings.update_check = t.update_check
    end
    if type(t.auto_install) == "boolean" then
        settings.auto_install = t.auto_install
    end
end

-- updates (src/updater.lua): only download and install when you type /moneyupdate
local Updater = new_updater({
    url = UPDATE_URL, version = Core.VERSION, dir = DIR, sep = SEP, say = say, report = report, util = U,
    checks_on = function()
        return settings.update_check
    end,
    auto_on = function()
        return settings.auto_install
    end,
    can_reload = function()
        return not (UI.open and UI.open[0])
    end,
})

-- keys --------------------------------------------------------------------------

local function key_name(hk)
    local parts = {}
    if hk.ctrl then
        parts[#parts + 1] = "Ctrl"
    end
    if hk.alt then
        parts[#parts + 1] = "Alt"
    end
    if hk.shift then
        parts[#parts + 1] = "Shift"
    end
    local vk = hk.vk
    local name
    if (vk >= 0x30 and vk <= 0x39) or (vk >= 0x41 and vk <= 0x5A) then
        name = string.char(vk)
    elseif vk >= 0x70 and vk <= 0x7B then
        name = "F" .. (vk - 0x6F)
    elseif vkeys and vkeys.id_to_name then
        local ok, n = pcall(vkeys.id_to_name, vk)
        name = ok and n or nil
    end
    parts[#parts + 1] = name or ("key " .. vk)
    return table.concat(parts, "+")
end

-- Forbes has the tracker built in: while it says so (owner.txt, refreshed every 5 s), this copy stays off
local function forbes_has_it()
    local s = U.read_file(DIR .. SEP .. "owner.txt")
    local who, t = tostring(s or ""):match("^(%a+)%s+(%d+)")
    return who == "forbes" and math.abs(os.time() - (tonumber(t) or 0)) <= 15
end

-- window ----------------------------------------------------------------------------

local W = {}

do
    local CORNERS = { "Top left", "Top right", "Bottom right", "Bottom left" }
    local V2 = imgui and imgui.ImVec2
    local HUD_FLAGS

    local function ui()
        return Core.ui
    end

    local function apply_style()
        local PAL = ui().PAL
        local style = imgui.GetStyle()
        style.WindowRounding = 10
        style.ChildRounding = 8
        style.FrameRounding = 6
        style.PopupRounding = 8
        style.GrabRounding = 6
        style.ScrollbarRounding = 8
        style.WindowBorderSize = 1
        style.ChildBorderSize = 1
        style.FrameBorderSize = 0
        style.WindowPadding = V2(14, 12)
        style.FramePadding = V2(8, 5)
        style.ItemSpacing = V2(8, 7)
        style.CellPadding = V2(6, 5)
        style.ScrollbarSize = 12
        style.WindowTitleAlign = V2(0, 0.5)
        local C, K = style.Colors, imgui.Col
        C[K.Text] = PAL.text
        C[K.TextDisabled] = PAL.muted
        C[K.WindowBg] = PAL.bg
        C[K.ChildBg] = PAL.clear
        C[K.PopupBg] = PAL.surface
        C[K.Border] = PAL.border
        C[K.FrameBg] = PAL.card
        C[K.FrameBgHovered] = PAL.card2
        C[K.FrameBgActive] = PAL.card2
        C[K.TitleBg] = PAL.surface
        C[K.TitleBgActive] = PAL.surface
        C[K.TitleBgCollapsed] = PAL.surface
        C[K.Button] = PAL.card
        C[K.ButtonHovered] = PAL.card2
        C[K.ButtonActive] = PAL.accent_dim
        C[K.Header] = PAL.accent_dim
        C[K.HeaderHovered] = PAL.card2
        C[K.HeaderActive] = PAL.accent_dim
        C[K.CheckMark] = PAL.accent
        C[K.ScrollbarBg] = PAL.clear
        C[K.ScrollbarGrab] = PAL.border
        C[K.ScrollbarGrabHovered] = PAL.muted
        C[K.ScrollbarGrabActive] = PAL.text2
        C[K.Separator] = PAL.border
        C[K.ResizeGrip] = PAL.clear
        C[K.ResizeGripHovered] = PAL.border
        C[K.ResizeGripActive] = PAL.muted
        C[K.TableHeaderBg] = PAL.surface
        C[K.TableBorderStrong] = PAL.border
        C[K.TableBorderLight] = PAL.border
        C[K.TableRowBg] = PAL.clear
        C[K.TableRowBgAlt] = imgui.ImVec4(1, 1, 1, 0.025)
    end

    local function ui_init()
        ui().init_palette()
        local io = imgui.GetIO()
        io.IniFilename = nil
        pcall(function()
            io.ConfigErrorRecovery = true
            io.ConfigErrorRecoveryEnableAssert = false
            io.ConfigErrorRecoveryEnableTooltip = false
        end)
        local _, sh = getScreenResolution()
        local size = math.max(12, math.min(18, 18 * sh / 1440))
        local font_path = getFolderPath(0x14) .. "\\calibri.ttf"
        if doesFileExist(font_path) then
            io.Fonts:Clear()
            io.FontDefault = io.Fonts:AddFontFromFileTTF(font_path, size)
            if fa then
                local ok = pcall(function()
                    local cfg = imgui.ImFontConfig()
                    cfg.MergeMode = true
                    io.Fonts:AddFontFromMemoryCompressedBase85TTF(fa.get_font_data_base85("solid"), size, cfg)
                end)
                Core.attach({ icons = ok })
            end
        end
        apply_style()
    end

    -- Settings tab for this version
    local function draw_settings()
        local u = ui()
        local fs = imgui.GetFontSize()
        u.label("HUD box")
        UI.hud_check[0] = settings.hud
        if imgui.Checkbox("Show a small box with today's money (and the fight you're in)##hud", UI.hud_check) then
            settings.hud = UI.hud_check[0]
            save_settings_soon()
        end
        u.muted("Corner:")
        for i, name in ipairs(CORNERS) do
            imgui.SameLine()
            if imgui.RadioButton(name .. "##corner" .. i, settings.hud_corner == i) then
                settings.hud_corner = i
                save_settings_soon()
            end
        end
        u.muted("It stays in that corner, never near players. /money hud turns it on and off.")
        imgui.Spacing()

        u.label("Hotkey")
        if UI.capture then
            u.text_col(u.PAL.accent, "Press the new key (with Alt / Ctrl / Shift if you want). Esc cancels.")
        else
            u.text("Opens this window: " .. key_name(settings.hotkey))
            imgui.SameLine()
            if u.button("Change##hk") then
                UI.capture = true
            end
            imgui.SameLine()
            if u.button("Back to Alt+4##hkreset") then
                settings.hotkey = { vk = 0x34, alt = true, ctrl = false, shift = false }
                save_settings_soon()
            end
        end
        u.muted("If another script already uses this key, pick a different one here.")
        imgui.Spacing()

        u.label("Your side in turf wars")
        imgui.SetNextItemWidth(fs * 14)
        if not UI.side_init then
            u.set_buf(UI.side, settings.side)
            UI.side_init = true
        end
        local enter = imgui.InputText("##side", UI.side, ffi.sizeof(UI.side), u.E.EnterReturnsTrue)
        imgui.SameLine()
        if u.button("Save##side") or enter then
            local v = U.trim(ffi.string(UI.side))
            if v ~= "" then
                settings.side = v
                save_settings_soon()
                u.toast("Side saved")
            end
        end
        u.muted("Learned from your own captures. A fight you're in ends as Captured when this side takes control.")
        imgui.Spacing()

        u.label("Updates")
        UI.update_check = UI.update_check or ffi.new("bool[1]", true)
        UI.update_check[0] = settings.update_check
        if imgui.Checkbox("Look for a newer version when you load in##updchk", UI.update_check) then
            settings.update_check = UI.update_check[0]
            save_settings_soon()
        end
        UI.auto_install = UI.auto_install or ffi.new("bool[1]", true)
        UI.auto_install[0] = settings.auto_install
        if imgui.Checkbox("Install it by itself (reloads once this window is closed)##updauto", UI.auto_install) then
            settings.auto_install = UI.auto_install[0]
            save_settings_soon()
        end
        if Updater.available then
            u.text_col(u.PAL.green, "Version " .. Updater.available.version .. " is out. You have " .. Core.VERSION .. ".")
            imgui.SameLine()
            if u.button("Install##updinst") then
                Updater.command("")
            end
        elseif u.button("Check now##updnow") then
            Updater.command("check")
        end
        u.muted("Every download is checked before it's used, and your old copy is kept in config\\moneytracker\\backup\\.")
        imgui.Spacing()

        u.label("Files")
        u.text("moonloader\\config\\moneytracker\\")
        u.muted("One file per month (2026-11.jsonl ...), fights.json, settings.json, and the CSV exports.")
        u.muted("Forbes has this tracker built in too (same files). While Forbes is running this copy switches itself off.")
        u.muted("Commands: /money" .. DOT .. "/money fight" .. DOT .. "/money hud" .. DOT .. "/money export" .. DOT .. "/money help")
        u.muted("Logged in as " .. (Core.S.me or "?") .. DOT .. "Money Tracker " .. Core.VERSION)
    end

    local recover_state
    pcall(function()
        recover_state = ffi.new("ImGuiErrorRecoveryState")
    end)

    local function run_frame(tag, fn)
        if recover_state then
            pcall(imgui.ErrorRecoveryStoreState, recover_state)
        end
        local ok, err = pcall(fn)
        if not ok then
            report(tag, err)
            UI.errors = UI.errors + 1
            if recover_state then
                pcall(imgui.ErrorRecoveryTryToRecoverState, recover_state)
            end
        end
        if UI.errors > 30 then
            UI.open[0] = false
            settings.hud = false
            say("The money window hit an error and was closed. Details are in moonloader.log.")
            UI.errors = 0
        end
    end

    local function on_window_closed()
        UI.capture = false
        if UI.geom then
            settings.win = UI.geom
        end
        settings.tab = UI.tab
        save_settings_soon()
    end

    local function draw_main()
        local fs = imgui.GetFontSize()
        if settings.win then
            imgui.SetNextWindowPos(V2(settings.win.x, settings.win.y), ui().E.FirstUseEver)
            imgui.SetNextWindowSize(V2(settings.win.w, settings.win.h), ui().E.FirstUseEver)
        else
            local sw, sh = getScreenResolution()
            imgui.SetNextWindowPos(V2(sw / 2, sh / 2), ui().E.FirstUseEver, V2(0.5, 0.5))
            imgui.SetNextWindowSize(V2(fs * 64, fs * 40), ui().E.FirstUseEver)
        end
        imgui.SetNextWindowSizeConstraints(V2(fs * 48, fs * 28), V2(100000, 100000))
        local visible = imgui.Begin(ui().icon("WALLET") .. "Money Tracker###moneytracker", UI.open, ui().E.NoCollapse)
        if visible then
            Core.draw_body_safe()
            local p, s = imgui.GetWindowPos(), imgui.GetWindowSize()
            UI.geom = { x = math.floor(p.x), y = math.floor(p.y), w = math.floor(s.x), h = math.floor(s.y) }
        end
        imgui.End()
        if not UI.open[0] then
            on_window_closed()
        end
    end

    local function draw_hud()
        local u = ui()
        if not u.PAL.text then
            u.init_palette()
        end
        local io = imgui.GetIO()
        local m = 14
        local Wd, Ht = io.DisplaySize.x, io.DisplaySize.y
        local c = settings.hud_corner
        local pos, pivot
        if c == 1 then
            pos, pivot = V2(m, m), V2(0, 0)
        elseif c == 2 then
            pos, pivot = V2(Wd - m, m), V2(1, 0)
        elseif c == 4 then
            pos, pivot = V2(m, Ht - m), V2(0, 1)
        else
            pos, pivot = V2(Wd - m, Ht - m), V2(1, 1)
        end
        local h = Core.hud()
        imgui.SetNextWindowPos(pos, u.E.Always, pivot)
        imgui.SetNextWindowBgAlpha(0.85)
        imgui.PushStyleVar(u.E.WindowPadding, V2(12, 9))
        imgui.PushStyleVar(u.E.ItemSpacing, V2(6, 2))
        if imgui.Begin("##moneyhud", nil, HUD_FLAGS) then
            u.label("Money today")
            u.big(h.pos ~= false and u.PAL.green or u.PAL.orange, h.net or "$0", 1.3)
            u.muted(h.sub or "")
            if h.fight then
                imgui.Spacing()
                u.label("Fight" .. DOT .. h.fight)
                u.text_col(u.PAL.orange, h.fight_line or "")
            end
        end
        imgui.End()
        imgui.PopStyleVar(2)
    end

    local function toggle_window()
        if not imgui then
            if IMGUI_TOO_OLD then
                say("Your mimgui is too old for the window (it needs ImGui 1.80 or newer). Money is still being logged.")
            else
                say("The window needs mimgui (lib\\upmimgui or lib\\mimgui). Money is still being logged.")
            end
            return
        end
        if UI.open[0] then
            UI.open[0] = false
            on_window_closed()
            return
        end
        UI.open[0] = true
        UI.months_at = nil
        UI.rows_sig, UI.frows_sig, UI.prows_sig, UI.crows_sig = nil, nil, nil, nil
    end

    if imgui then
        imgui.OnInitialize(function()
            safe("window setup", ui_init)
        end)

        local main_frame = imgui.OnFrame(function()
            local ok, show = pcall(function()
                return UI.open[0] and not Core.paused and not isPauseMenuActive()
            end)
            return ok and show
        end, function()
            run_frame("window", draw_main)
        end)
        main_frame.HideCursor = false

        local hud_frame = imgui.OnFrame(function()
            local ok, show = pcall(function()
                return settings.hud and Core.hud_visible() and not isPauseMenuActive()
            end)
            return ok and show
        end, function()
            if not HUD_FLAGS then
                local WF = imgui.WindowFlags
                HUD_FLAGS = WF.NoDecoration + WF.NoInputs + WF.AlwaysAutoResize + WF.NoSavedSettings + WF.NoFocusOnAppearing
                    + WF.NoNav + WF.NoMove + WF.NoBringToFrontOnFocus
            end
            run_frame("hud", draw_hud)
        end)
        hud_frame.HideCursor = true
    end

    W.toggle_window = toggle_window
    W.on_window_closed = on_window_closed
    W.draw_settings = draw_settings
    W.draw_main = draw_main
    W.draw_hud = draw_hud
    W.ui_init = ui_init
end

Core.attach({
    name = "standalone",
    dir = DIR,
    settings = settings,
    say = say,
    save_settings_soon = save_settings_soon,
    draw_settings = W.draw_settings,
    key_text = function()
        return key_name(settings.hotkey)
    end,
    open = W.toggle_window,
    toggle_hud = function()
        settings.hud = not settings.hud
        save_settings_soon()
        return settings.hud
    end,
})

local MOD_KEYS = { [0x10] = true, [0x11] = true, [0x12] = true, [0xA0] = true, [0xA1] = true, [0xA2] = true, [0xA3] = true,
    [0xA4] = true, [0xA5] = true, [0x5B] = true, [0x5C] = true }

local function on_key(msg, wparam, lparam)
    if Core.paused or (msg ~= 0x100 and msg ~= 0x104) then -- WM_KEYDOWN, WM_SYSKEYDOWN
        return
    end
    if UI.capture then
        if wparam == 0x1B then
            UI.capture = false
        elseif not MOD_KEYS[wparam] then
            settings.hotkey = { vk = wparam, alt = isKeyDown(0x12), ctrl = isKeyDown(0x11), shift = isKeyDown(0x10) }
            UI.capture = false
            save_settings_soon()
            Core.toast("Hotkey is now " .. key_name(settings.hotkey))
        end
        consumeWindowMessage(true, false)
        return
    end
    if UI.open[0] and wparam == 0x1B then
        UI.open[0] = false
        W.on_window_closed()
        consumeWindowMessage(true, false)
        return
    end
    local hk = settings.hotkey
    if wparam ~= hk.vk or bit.band(lparam or 0, 0x40000000) ~= 0 then
        return
    end
    if isKeyDown(0x12) ~= hk.alt or isKeyDown(0x11) ~= hk.ctrl or isKeyDown(0x10) ~= hk.shift then
        return
    end
    if sampIsChatInputActive() or sampIsDialogActive() or isSampfuncsConsoleActive() then
        return
    end
    W.toggle_window()
end

if sampev then
    function sampev.onServerMessage(color, text)
        Core.on_chat(color, text)
    end

    function sampev.onShowDialog(id, style, title, b1, b2, body)
        Core.on_dialog(id, style, title, b1, b2, body)
    end
end

local controls_on = false

-- /money and the hotkey, only while this copy is the one tracking (Forbes owns them otherwise)
local function controls()
    if controls_on then
        return
    end
    controls_on = true
    sampRegisterChatCommand("money", function(arg)
        safe("/money", function()
            if U.trim(tostring(arg or "")):lower() == "update" then
                Updater.command("")
            else
                Core.command(arg)
            end
        end)
    end)
    addEventHandler("onWindowMessage", function(msg, wparam, lparam)
        safe("keys", on_key, msg, wparam, lparam)
    end)
end

local function step_aside(forbes)
    if forbes and not Core.paused then
        Core.pause(true)
        if UI.open[0] then
            UI.open[0] = false
            W.on_window_closed()
        end
        print("[MoneyTracker] Forbes has the money tracker built in, so this separate copy is switched off.")
    elseif not forbes and Core.paused then
        Core.pause(false)
        controls()
        print("[MoneyTracker] Forbes isn't tracking money, so this separate copy took over.")
    end
end

function main()
    if not isSampLoaded() or not isSampfuncsLoaded() then
        return
    end
    while not isSampAvailable() do
        wait(100)
    end
    load_settings()
    if not safe("start", Core.start, function()
        wait(0)
    end) then
        say("Money Tracker couldn't start. Details are in moonloader.log.")
        return
    end
    if IMGUI_TOO_OLD then
        say("Money Tracker: your mimgui is too old for the window (it needs ImGui 1.80 or newer). Money is still being logged.")
    end
    if not sampev then
        say("Money Tracker needs SAMP.Lua (moonloader\\lib\\samp\\events.lua) to read server messages. Without it every change shows as Unknown.")
    end
    -- Forbes loads first and says straight away when it has the tracker; give it a few seconds
    for _ = 1, 16 do
        if forbes_has_it() then
            break
        end
        wait(250)
    end
    if forbes_has_it() then
        step_aside(true)
    else
        controls()
    end
    -- /moneyupdate works even while Forbes has the tracker (it updates this file, not Forbes)
    safe("updates", function()
        sampRegisterChatCommand("moneyupdate", function(arg)
            safe("/moneyupdate", Updater.command, arg)
        end)
        Updater.start_auto(10000)
    end)
    addEventHandler("onScriptTerminate", function(scr)
        if scr == thisScript() then
            safe("save on exit", Core.save_all)
            if settings_dirty_at then
                safe("save settings", save_settings_now)
            end
        end
    end)
    local next_check = 0
    while true do
        wait(Core.POLL_MS)
        local c = os.clock()
        if c >= next_check then
            next_check = c + 3
            safe("forbes check", function()
                step_aside(forbes_has_it())
            end)
        end
        safe("tick", Core.tick)
        if settings_dirty_at and c - settings_dirty_at > 1 then
            safe("save settings", save_settings_now)
        end
    end
end

-- offline tests only (this global never exists in the game)
local T = rawget(_G, "MONEYTRACKER_TEST")
if type(T) == "table" then
    T.api = setmetatable({
        settings = settings, on_key = on_key, cmd_money = Core.command, save_all = Core.save_all,
        draw_main = W.draw_main, draw_hud = W.draw_hud, ui_init = W.ui_init, toggle_window = W.toggle_window,
        on_chat = Core.on_chat, on_dialog = Core.on_dialog, tick = Core.tick, Core = Core, forbes_has_it = forbes_has_it,
        step_aside = step_aside, updater = Updater,
    }, { __index = Core._t })
end
