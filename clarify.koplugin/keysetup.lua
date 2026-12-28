--[[--
Lazy-loaded local LAN QR/HTTP API key setup server for Clarify (KOReader PW3 plugin).

Design guarantees (zero external server, zero extra RAM during normal reading):
  - Strictly non-blocking LuaSocket server (settimeout(0) on listener & every client; incremental read per 0.2s tick).
  - 6-char random token from /dev/urandom (fail-closed if unavailable; never touches math.randomseed).
  - Security: Host header check, Origin check on POST, rejects api_key in GET query, 4 KB body/header caps,
    max 16 pending sockets / 4 per IP, auto-shutdown on >=30 bad (403/404) requests, Referrer-Policy: no-referrer,
    Cache-Control: no-store, X-Content-Type-Options: nosniff, rel="noreferrer noopener", autocomplete="off",
    never echoes submitted API key in responses or logs.
  - Kindle firewall: opens/closes exact bound port via iptables -C/-A and loop -D (only when Device:isKindle()).
  - Auto-shuts down on successful Save (0.4s flush grace after closing listener), Cancel/Close, 180s timeout,
    device suspend, or KOReader exit.
--]]

local Blitbuffer = require("ffi/blitbuffer")
local ButtonTable = require("ui/widget/buttontable")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local QRWidget = require("ui/widget/qrwidget")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local logger = require("logger")
local _ = require("gettext")

local M = {}

M.PORT_START = 8091
M.PORT_END = 8099
M.POLL_INTERVAL_SEC = 0.2
M.SESSION_TIMEOUT_SEC = 180
M.CLIENT_IDLE_TIMEOUT_SEC = 5
M.FINISH_DELAY_SEC = 0.4
M.MAX_PENDING = 16
M.MAX_PENDING_PER_IP = 4
M.MAX_HEADER_BYTES = 4096
M.MAX_BODY_BYTES = 4096
M.MAX_BAD_REQUESTS = 30
M.TOKEN_LENGTH = 6
M.AI_STUDIO_URL = "https://aistudio.google.com/apikey"
M.API_KEY_PLACEHOLDER = "PASTE_YOUR_GOOGLE_AI_STUDIO_KEY_HERE"

-- 32 unambiguous lowercase alphanumeric characters (omits 0/o/1/l/i for easy manual typing on PC).
local TOKEN_ALPHABET = "abcdefghjkmnpqrstuvwxyz23456789"

local active_session = nil

local function trim(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- Validate and normalize a user-submitted Gemini API key.
function M.isValidApiKeyInput(raw)
    if type(raw) ~= "string" then
        return false, nil, "API key is empty."
    end
    local cleaned = trim(raw:gsub("[\r\n]", ""))
    if cleaned == "" then
        return false, nil, "API key cannot be empty."
    end
    if cleaned == M.API_KEY_PLACEHOLDER then
        return false, nil, "Please paste your real Google AI Studio API key."
    end
    if #cleaned > 256 then
        return false, nil, "API key is unexpectedly long."
    end
    if cleaned:find("%s") then
        return false, nil, "API key must not contain spaces."
    end
    if cleaned:find("[^!-~]") then
        return false, nil, "API key contains invalid characters."
    end
    return true, cleaned, nil
end

--- Generate a short cryptographic token from /dev/urandom (fail-closed if unavailable).
function M.generateToken(len, rng_fn)
    len = len or M.TOKEN_LENGTH
    local bytes
    if type(rng_fn) == "function" then
        bytes = rng_fn(len)
    else
        local fh = io.open("/dev/urandom", "rb")
        if fh then
            bytes = fh:read(len)
            fh:close()
        end
    end
    if type(bytes) ~= "string" or #bytes < len then
        return nil, "Could not generate a secure random token."
    end
    local chars = {}
    local alpha_len = #TOKEN_ALPHABET
    for i = 1, len do
        local idx = (bytes:byte(i) % alpha_len) + 1
        chars[i] = TOKEN_ALPHABET:sub(idx, idx)
    end
    return table.concat(chars), nil
end

--- Discover the e-reader's local LAN IPv4 address via LuaSocket UDP routing lookup (sends zero packets).
function M.getLocalIp(socket_mod)
    socket_mod = socket_mod or require("socket")
    if not socket_mod or type(socket_mod.udp) ~= "function" then
        return nil
    end
    local ok, ip = pcall(function()
        local udp = socket_mod.udp()
        if not udp then return nil end
        udp:setpeername("10.255.255.254", 1)
        local local_ip = udp:getsockname()
        udp:close()
        return local_ip
    end)
    if not ok or type(ip) ~= "string" or ip == "" or ip == "0.0.0.0" or ip == "127.0.0.1" then
        return nil
    end
    return ip
end

--- Safe URL percent + plus decoder (never throws on malformed %ZZ sequences).
function M.urlDecode(str)
    if type(str) ~= "string" then
        return ""
    end
    local s = str:gsub("+", " ")
    s = s:gsub("%%([0-9a-fA-F][0-9a-fA-F])", function(hex)
        return string.char(tonumber(hex, 16))
    end)
    return s
end

--- Parse application/x-www-form-urlencoded body safely into a key->value table.
function M.parseFormBody(body)
    local out = {}
    if type(body) ~= "string" or body == "" then
        return out
    end
    for pair in (body .. "&"):gmatch("(.-)&") do
        if pair ~= "" then
            local k, v = pair:match("^([^=]*)=(.*)$")
            if k then
                out[M.urlDecode(k)] = M.urlDecode(v)
            end
        end
    end
    return out
end

local function execSucceeded(res, _, code)
    if res == true or res == 0 then
        return true
    end
    if type(code) == "number" and code == 0 then
        return true
    end
    return false
end

local function openKindleFirewall(port, exec_fn)
    if not (Device.isKindle and Device:isKindle()) then
        return false
    end
    exec_fn = exec_fn or os.execute
    local ok_in = execSucceeded(exec_fn(string.format(
        "iptables -C INPUT -p tcp --dport %d -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT 2>/dev/null || "
            .. "iptables -A INPUT -p tcp --dport %d -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT",
        port, port
    )))
    local ok_out = execSucceeded(exec_fn(string.format(
        "iptables -C OUTPUT -p tcp --sport %d -m conntrack --ctstate ESTABLISHED -j ACCEPT 2>/dev/null || "
            .. "iptables -A OUTPUT -p tcp --sport %d -m conntrack --ctstate ESTABLISHED -j ACCEPT",
        port, port
    )))
    return ok_in or ok_out
end

local function closeKindleFirewall(port, exec_fn)
    if not port or not (Device.isKindle and Device:isKindle()) then
        return
    end
    exec_fn = exec_fn or os.execute
    -- Delete up to 3 times in case duplicate rules lingered from an earlier crash.
    for _ = 1, 3 do
        local ok_in = execSucceeded(exec_fn(string.format(
            "iptables -D INPUT -p tcp --dport %d -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT 2>/dev/null",
            port
        )))
        if not ok_in then break end
    end
    for _ = 1, 3 do
        local ok_out = execSucceeded(exec_fn(string.format(
            "iptables -D OUTPUT -p tcp --sport %d -m conntrack --ctstate ESTABLISHED -j ACCEPT 2>/dev/null",
            port
        )))
        if not ok_out then break end
    end
end

local function buildHtmlForm(token, error_msg)
    local err_html = ""
    if type(error_msg) == "string" and error_msg ~= "" then
        -- Never echo user input; only render fixed static validation strings.
        err_html = '<p class="err">' .. error_msg .. "</p>"
    end
    return '<!doctype html><html lang="en"><head><meta charset="utf-8">'
        .. '<meta name="viewport" content="width=device-width,initial-scale=1">'
        .. '<meta name="referrer" content="no-referrer">'
        .. "<title>Clarify — Set Gemini API Key</title>"
        .. "<style>"
        .. "body{font-family:-apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif;background:#f5f5f2;color:#111;margin:0;padding:24px;display:flex;justify-content:center;}"
        .. ".card{background:#fff;border:1.5px solid #111;border-radius:10px;max-width:420px;width:100%;padding:22px;box-sizing:border-box;}"
        .. "h1{font-size:20px;margin:0 0 8px 0;}p{font-size:14px;line-height:1.5;color:#333;margin:0 0 14px 0;}"
        .. "a{color:#111;font-weight:600;}label{display:block;font-size:13px;font-weight:600;margin-bottom:6px;}"
        .. "input{width:100%;box-sizing:border-box;padding:12px;font-size:15px;border:1.5px solid #111;border-radius:6px;margin-bottom:14px;}"
        .. "button{width:100%;padding:12px;font-size:15px;font-weight:700;background:#111;color:#fff;border:none;border-radius:6px;cursor:pointer;}"
        .. ".err{color:#b00020;font-weight:600;}.note{font-size:12px;color:#666;margin-top:12px;margin-bottom:0;}"
        .. "</style></head><body><div class=\"card\">"
        .. "<h1>&#10022; Clarify Setup</h1>"
        .. '<p>Paste your Gemini API key below to send it directly to your e-reader over local Wi-Fi. '
        .. '<a href="' .. M.AI_STUDIO_URL .. '" target="_blank" rel="noreferrer noopener">Get an API key (AI Studio) &rarr;</a></p>'
        .. err_html
        .. '<form method="POST" action="/' .. token .. '" autocomplete="off">'
        .. '<label for="k">Gemini API Key</label>'
        .. '<input id="k" name="api_key" type="password" placeholder="AIza..." required '
        .. 'autocomplete="off" autocapitalize="off" autocorrect="off" spellcheck="false">'
        .. '<button type="submit">Save to E-Reader</button>'
        .. "</form>"
        .. '<p class="note">Local Wi-Fi only &middot; One-time link closes automatically after saving.</p>'
        .. "</div></body></html>"
end

local function buildSuccessHtml()
    return '<!doctype html><html lang="en"><head><meta charset="utf-8">'
        .. '<meta name="viewport" content="width=device-width,initial-scale=1">'
        .. '<meta name="referrer" content="no-referrer">'
        .. "<title>Clarify — Saved</title>"
        .. "<style>"
        .. "body{font-family:-apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif;background:#f5f5f2;color:#111;margin:0;padding:24px;display:flex;justify-content:center;}"
        .. ".card{background:#fff;border:1.5px solid #111;border-radius:10px;max-width:420px;width:100%;padding:24px;text-align:center;}"
        .. "h1{font-size:20px;margin:0 0 8px 0;}p{font-size:14px;color:#333;margin:0;}"
        .. "</style></head><body><div class=\"card\">"
        .. "<h1>&#10022; API Key Saved</h1>"
        .. "<p>You can close this tab and return to KOReader.</p>"
        .. "</div></body></html>"
end

local function formatHttpResponse(status, content_type, body)
    body = body or ""
    return "HTTP/1.1 " .. status .. "\r\n"
        .. "Content-Type: " .. content_type .. "\r\n"
        .. "Content-Length: " .. tostring(#body) .. "\r\n"
        .. "Cache-Control: no-store\r\n"
        .. "Referrer-Policy: no-referrer\r\n"
        .. "X-Content-Type-Options: nosniff\r\n"
        .. "Connection: close\r\n"
        .. "\r\n"
        .. body
end

local function sendAndClose(client, resp)
    pcall(function()
        client:settimeout(0)
        client:send(resp)
        client:close()
    end)
end

local function bindListener(socket_mod, ip)
    for port = M.PORT_START, M.PORT_END do
        local listener = nil
        local ok_create = pcall(function()
            local s = socket_mod.tcp()
            if not s then return end
            if s.setoption then
                pcall(s.setoption, s, "reuseaddr", true)
            end
            local ok_b = s:bind(ip, port)
            if not ok_b then
                ok_b = s:bind("*", port)
            end
            if ok_b and s:listen(8) then
                s:settimeout(0)
                listener = s
            else
                pcall(s.close, s)
            end
        end)
        if ok_create and listener then
            return listener, port
        end
    end
    return nil, nil
end

--------------------------------------------------------------------------------
-- Centered PW3 E-Ink QR Setup Modal (QRWidget + printed LAN URL + Type / Close)
--------------------------------------------------------------------------------
local KeySetupQRDialog = InputContainer:extend{
    modal = true,
    url = "",
    on_close = nil,
    on_manual = nil,
}

function KeySetupQRDialog:init()
    local screen = Device.screen
    local screen_w = screen:getWidth()
    local screen_h = screen:getHeight()
    self._closed = false

    if Device.isTouchDevice and Device:isTouchDevice() then
        self.ges_events = self.ges_events or {}
        self.ges_events.TapClose = {
            GestureRange:new{
                ges = "tap",
                range = Geom:new{ x = 0, y = 0, w = screen_w, h = screen_h },
            },
        }
    end

    local card_w = math.floor(math.min(screen_w, screen_h) * 0.78)
    local pad = Size.padding.large
    local border = Size.border.window
    local inner_w = math.max(160, card_w - 2 * pad - 2 * border)
    -- Clamp QR size to 42% of the shorter screen edge so buttons remain visible in both portrait & landscape.
    local qr_size = math.max(120, math.floor(math.min(screen_w, screen_h) * 0.42))
    qr_size = math.min(qr_size, inner_w)

    local title_w = TextBoxWidget:new{
        text = _("Set Gemini API Key"),
        face = Font:getFace("tfont", 22),
        alignment = "center",
        width = inner_w,
    }
    local sub_w = TextBoxWidget:new{
        text = _("Scan with phone or open URL on PC (same Wi-Fi):"),
        face = Font:getFace("xx_smallinfofont"),
        alignment = "center",
        width = inner_w,
    }
    local qr_w = QRWidget:new{
        text = self.url,
        width = qr_size,
        height = qr_size,
    }
    local qr_box = CenterContainer:new{
        dimen = Geom:new{ w = inner_w, h = qr_size },
        qr_w,
    }
    local url_w = TextBoxWidget:new{
        text = self.url,
        face = Font:getFace("x_smallinfofont"),
        alignment = "center",
        width = inner_w,
    }
    local hint_w = TextBoxWidget:new{
        text = _("One-time link · Auto-closes in 3 min"),
        face = Font:getFace("xx_smallinfofont"),
        alignment = "center",
        width = inner_w,
    }
    local btn_table = ButtonTable:new{
        width = inner_w,
        buttons = {
            {
                {
                    text = _("Type on device"),
                    callback = function()
                        self:triggerManual()
                    end,
                },
                {
                    text = _("Close"),
                    callback = function()
                        self:onClose()
                    end,
                },
            },
        },
        zero_sep = true,
        show_parent = self,
    }

    local vgroup = VerticalGroup:new{
        align = "center",
        title_w,
        VerticalSpan:new{ width = Size.span.vertical_default },
        sub_w,
        VerticalSpan:new{ width = Size.padding.default },
        qr_box,
        VerticalSpan:new{ width = Size.padding.default },
        url_w,
        VerticalSpan:new{ width = Size.span.vertical_default },
        hint_w,
        VerticalSpan:new{ width = Size.padding.default },
        btn_table,
    }

    self.frame = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        radius = Size.radius.window,
        bordersize = border,
        padding = pad,
        margin = 0,
        vgroup,
    }
    self[1] = CenterContainer:new{
        dimen = Geom:new{ w = screen_w, h = screen_h },
        self.frame,
    }
end

function KeySetupQRDialog:onShow()
    if UIManager.setDirty then
        UIManager:setDirty(self, function()
            return "ui", self.frame and self.frame.dimen or nil
        end)
    end
    return true
end

function KeySetupQRDialog:onCloseWidget()
    if not self._closed then
        self._closed = true
        if type(self.on_close) == "function" then
            self.on_close()
        end
    end
    if self[1] and type(self[1].free) == "function" then
        self[1]:free()
    end
    if UIManager.setDirty and self.frame and self.frame.dimen then
        UIManager:setDirty(nil, function()
            return "ui", self.frame.dimen
        end)
    end
end

function KeySetupQRDialog:onTapClose(_, ges_ev)
    if not (self.frame and self.frame.dimen) then
        return true
    end
    if ges_ev and ges_ev.pos and type(ges_ev.pos.notIntersectWith) == "function" then
        if ges_ev.pos:notIntersectWith(self.frame.dimen) then
            self:onClose()
        end
    else
        self:onClose()
    end
    return true
end

function KeySetupQRDialog:triggerManual()
    if self._closed then
        return
    end
    self._closed = true
    UIManager:close(self)
    if type(self.on_manual) == "function" then
        self.on_manual()
    end
end

function KeySetupQRDialog:onClose()
    if self._closed then
        return true
    end
    self._closed = true
    UIManager:close(self)
    if type(self.on_close) == "function" then
        self.on_close()
    end
    return true
end

function KeySetupQRDialog:dismissQuietly()
    if self._closed then
        return
    end
    self._closed = true
    UIManager:close(self)
end

M.KeySetupQRDialog = KeySetupQRDialog

--- Stop any active QR/LAN key setup session idempotently.
function M.stop(opts)
    opts = opts or {}
    local sess = active_session
    if not sess then
        return
    end
    active_session = nil
    sess.stopped = true

    if UIManager.unschedule then
        if sess.poll_fn then UIManager:unschedule(sess.poll_fn) end
        if sess.timeout_fn then UIManager:unschedule(sess.timeout_fn) end
        if sess.finish_fn then UIManager:unschedule(sess.finish_fn) end
    end

    for _, item in ipairs(sess.pending) do
        pcall(function() item.client:close() end)
    end
    sess.pending = {}

    if sess.listener then
        pcall(function() sess.listener:close() end)
        sess.listener = nil
    end

    if sess.iptables_opened then
        sess.iptables_opened = false
        closeKindleFirewall(sess.port, sess.exec_fn)
    end

    if sess.dialog and not sess.dialog._closed then
        sess.dialog:dismissQuietly()
    end

    if type(sess.on_stopped) == "function" and not opts.suppress_callback then
        sess.on_stopped(opts)
    end
end

function M.isActive()
    return active_session ~= nil
end

--- Start a one-shot non-blocking LAN QR/HTTP API key setup session.
--- Caller must ensure Wi-Fi is connected first (via NetworkMgr:runWhenConnected).
function M.start(opts)
    opts = opts or {}
    -- Singleton guard: clean up any previous active session before starting a new one.
    if active_session then
        M.stop({ skip_wifi_restore = true, suppress_callback = true })
    end

    local socket_mod = opts.socket or require("socket")
    local clock_fn = opts.clock or os.time
    local exec_fn = opts.exec or os.execute

    local token, tok_err = M.generateToken(M.TOKEN_LENGTH, opts.rng_bytes)
    if not token then
        logger.warn("Clarify: QR keysetup token generation failed:", tostring(tok_err))
        if type(opts.on_error) == "function" then
            opts.on_error(_("Could not initialize QR setup. Use 'Type on device' or edit koreader/settings/clarify.lua."))
        end
        return false
    end

    local ip = M.getLocalIp(socket_mod)
    if not ip then
        logger.warn("Clarify: QR keysetup could not determine local Wi-Fi IP")
        if type(opts.on_error) == "function" then
            opts.on_error(_("Could not detect your e-reader's local Wi-Fi IP.\n\nUse 'Type on device' or plug into a PC and edit koreader/settings/clarify.lua."))
        end
        return false
    end

    local listener, port = bindListener(socket_mod, ip)
    if not listener then
        logger.warn("Clarify: QR keysetup could not bind ports", M.PORT_START, "-", M.PORT_END)
        if type(opts.on_error) == "function" then
            opts.on_error(_("Could not open a local setup port (8091-8099 busy).\n\nUse 'Type on device' or edit koreader/settings/clarify.lua."))
        end
        return false
    end

    local iptables_opened = openKindleFirewall(port, exec_fn)
    local expected_host = (ip .. ":" .. tostring(port)):lower()
    local expected_origin = "http://" .. expected_host
    local expected_path = "/" .. token
    local url = "http://" .. ip .. ":" .. tostring(port) .. expected_path

    local sess = {
        ip = ip,
        port = port,
        token = token,
        url = url,
        listener = listener,
        iptables_opened = iptables_opened,
        exec_fn = exec_fn,
        pending = {},
        bad_requests = 0,
        completed = false,
        stopped = false,
        on_stopped = opts.on_stopped,
    }
    active_session = sess

    local function countPendingForIp(peer_ip)
        local n = 0
        for _, item in ipairs(sess.pending) do
            if item.ip == peer_ip then
                n = n + 1
            end
        end
        return n
    end

    local function recordBadRequest()
        sess.bad_requests = sess.bad_requests + 1
        if sess.bad_requests >= M.MAX_BAD_REQUESTS then
            logger.warn("Clarify: QR keysetup closed after too many invalid LAN requests")
            M.stop({ reason = "rate_limited" })
            UIManager:show(InfoMessage:new{
                text = _("QR setup closed for security after repeated invalid requests."),
                timeout = 4,
            })
        end
    end

    local function handleCompleteRequest(item)
        local header_block = item.buf:sub(1, item.header_end - 1)
        local body = item.buf:sub(item.header_end + 4, item.header_end + 3 + (item.content_length or 0))

        local first_line = header_block:match("^([^\r\n]+)")
        local method, target = nil, nil
        if first_line then
            method, target = first_line:match("^(%u+)%s+(%S+)%s+HTTP/")
        end
        if not method or not target then
            sendAndClose(item.client, formatHttpResponse("400 Bad Request", "text/plain; charset=utf-8", "Bad Request"))
            return
        end

        local headers = {}
        local line_count = 0
        for hline in header_block:gmatch("\r\n([^\r\n]+)") do
            line_count = line_count + 1
            if line_count > 64 then
                sendAndClose(item.client, formatHttpResponse("431 Request Header Fields Too Large", "text/plain; charset=utf-8", "Too Many Headers"))
                return
            end
            local hk, hv = hline:match("^([^:]+):%s*(.-)%s*$")
            if hk then
                headers[hk:lower()] = hv
            end
        end

        -- Defend against DNS rebinding: require exact Host: <ip>:<port>.
        local host_hdr = (headers["host"] or ""):lower()
        if host_hdr ~= expected_host then
            sendAndClose(item.client, formatHttpResponse("403 Forbidden", "text/plain; charset=utf-8", "Forbidden"))
            recordBadRequest()
            return
        end

        local path, query_str = target:match("^([^?]*)%??(.*)$")
        if path ~= expected_path then
            sendAndClose(item.client, formatHttpResponse("404 Not Found", "text/plain; charset=utf-8", "Not Found"))
            recordBadRequest()
            return
        end

        -- Never accept API keys via GET query string (prevents browser history/log exposure).
        if method == "GET" then
            if query_str and query_str:lower():find("api_key=", 1, true) then
                sendAndClose(item.client, formatHttpResponse("400 Bad Request", "text/html; charset=utf-8",
                    buildHtmlForm(token, "Please submit the API key using the form button.")))
                return
            end
            sendAndClose(item.client, formatHttpResponse("200 OK", "text/html; charset=utf-8", buildHtmlForm(token)))
            return
        end

        if method == "POST" then
            -- Cross-site POST protection: if Origin is sent, it must match our exact local origin.
            local origin_hdr = headers["origin"]
            if origin_hdr and origin_hdr ~= "" and origin_hdr:lower() ~= expected_origin then
                sendAndClose(item.client, formatHttpResponse("403 Forbidden", "text/plain; charset=utf-8", "Forbidden"))
                recordBadRequest()
                return
            end

            local ctype = (headers["content-type"] or ""):lower()
            if ctype ~= "" and not ctype:find("^application/x%-www%-form%-urlencoded") then
                sendAndClose(item.client, formatHttpResponse("415 Unsupported Media Type", "text/plain; charset=utf-8", "Unsupported Media Type"))
                return
            end

            local form = M.parseFormBody(body)
            local valid, cleaned_key, val_err = M.isValidApiKeyInput(form.api_key)
            if not valid then
                sendAndClose(item.client, formatHttpResponse("400 Bad Request", "text/html; charset=utf-8",
                    buildHtmlForm(token, val_err)))
                return
            end

            if sess.completed then
                sendAndClose(item.client, formatHttpResponse("200 OK", "text/html; charset=utf-8", buildSuccessHtml()))
                return
            end

            -- Lock session immediately before sending 200 OK to prevent double-POST races!
            sess.completed = true
            if UIManager.unschedule then
                if sess.poll_fn then UIManager:unschedule(sess.poll_fn) end
                if sess.timeout_fn then UIManager:unschedule(sess.timeout_fn) end
            end
            if sess.listener then
                pcall(function() sess.listener:close() end)
                sess.listener = nil
            end

            local save_ok = true
            if type(opts.save_key) == "function" then
                local ok_call, ok_res = pcall(opts.save_key, cleaned_key)
                save_ok = ok_call and (ok_res ~= false)
            end
            if not save_ok then
                sendAndClose(item.client, formatHttpResponse("500 Internal Server Error", "text/plain; charset=utf-8", "Failed to save key on e-reader."))
                M.stop({ reason = "save_error" })
                UIManager:show(InfoMessage:new{
                    text = _("Could not save API key. Check device storage and try again."),
                    timeout = 4,
                })
                return
            end

            sendAndClose(item.client, formatHttpResponse("200 OK", "text/html; charset=utf-8", buildSuccessHtml()))

            -- Brief 0.4s grace so TCP FIN flushes cleanly before iptables -D & dialog swap.
            sess.finish_fn = function()
                if sess.stopped then return end
                M.stop({ reason = "saved", skip_wifi_restore = (type(opts.on_saved) == "function") })
                if type(opts.on_saved) == "function" then
                    opts.on_saved()
                end
            end
            UIManager:scheduleIn(M.FINISH_DELAY_SEC, sess.finish_fn)
            return
        end

        sendAndClose(item.client, formatHttpResponse("405 Method Not Allowed", "text/plain; charset=utf-8", "Method Not Allowed"))
    end

    local function readClientStep(item)
        local data, err, partial = item.client:receive(4096)
        local chunk = data or partial
        if chunk and #chunk > 0 then
            item.buf = item.buf .. chunk
        end

        if not item.headers_done then
            local hend = item.buf:find("\r\n\r\n", 1, true)
            if hend then
                if hend > M.MAX_HEADER_BYTES then
                    sendAndClose(item.client, formatHttpResponse("431 Request Header Fields Too Large", "text/plain; charset=utf-8", "Headers Too Large"))
                    return true
                end
                item.headers_done = true
                item.header_end = hend
                local header_block = item.buf:sub(1, hend - 1)
                local cl_str = header_block:lower():match("\r\ncontent%-length:%s*(%d+)")
                local cl = tonumber(cl_str) or 0
                if cl > M.MAX_BODY_BYTES then
                    sendAndClose(item.client, formatHttpResponse("413 Payload Too Large", "text/plain; charset=utf-8", "Payload Too Large"))
                    return true
                end
                item.content_length = cl
            elseif #item.buf > M.MAX_HEADER_BYTES then
                sendAndClose(item.client, formatHttpResponse("431 Request Header Fields Too Large", "text/plain; charset=utf-8", "Headers Too Large"))
                return true
            end
        end

        if item.headers_done then
            local have_body = #item.buf - (item.header_end + 3)
            if have_body >= (item.content_length or 0) then
                local ok_h, h_err = pcall(handleCompleteRequest, item)
                if not ok_h then
                    logger.warn("Clarify: QR keysetup request error:", tostring(h_err))
                    pcall(function() item.client:close() end)
                end
                return true
            end
        end

        if err == "closed" then
            pcall(function() item.client:close() end)
            return true
        end
        return false
    end

    sess.poll_fn = function()
        if sess.stopped or sess.completed then
            return
        end

        local now = clock_fn()
        -- Accept new connections without blocking, enforcing global & per-IP caps.
        if sess.listener then
            for _ = 1, 8 do
                local client = sess.listener:accept()
                if not client then break end
                local ok_p, peer_ip = pcall(function() return client:getpeername() end)
                peer_ip = (ok_p and type(peer_ip) == "string") and peer_ip or "unknown"
                if #sess.pending >= M.MAX_PENDING or countPendingForIp(peer_ip) >= M.MAX_PENDING_PER_IP then
                    pcall(function() client:close() end)
                else
                    pcall(function() client:settimeout(0) end)
                    table.insert(sess.pending, {
                        client = client,
                        ip = peer_ip,
                        since = now,
                        buf = "",
                        headers_done = false,
                    })
                end
            end
        end

        -- Non-blocking incremental read of any readable pending clients.
        for i = #sess.pending, 1, -1 do
            if sess.stopped or sess.completed then
                break
            end
            local item = sess.pending[i]
            if (now - item.since) >= M.CLIENT_IDLE_TIMEOUT_SEC then
                pcall(function() item.client:close() end)
                table.remove(sess.pending, i)
            else
                local ready = socket_mod.select({ item.client }, nil, 0)
                if type(ready) == "table" and #ready > 0 then
                    local done = readClientStep(item)
                    if done then
                        table.remove(sess.pending, i)
                    end
                end
            end
        end

        if not sess.stopped and not sess.completed then
            UIManager:scheduleIn(M.POLL_INTERVAL_SEC, sess.poll_fn)
        end
    end

    sess.timeout_fn = function()
        if sess.stopped or sess.completed then
            return
        end
        M.stop({ reason = "timeout" })
        UIManager:show(InfoMessage:new{
            text = _("QR setup timed out after 3 minutes."),
            timeout = 3,
        })
    end

    local dialog = KeySetupQRDialog:new{
        url = url,
        on_close = function()
            M.stop({ reason = "cancelled" })
        end,
        on_manual = function()
            M.stop({ reason = "manual", skip_wifi_restore = true })
            if type(opts.on_manual) == "function" then
                opts.on_manual()
            end
        end,
    }
    sess.dialog = dialog
    UIManager:show(dialog)

    UIManager:scheduleIn(M.POLL_INTERVAL_SEC, sess.poll_fn)
    UIManager:scheduleIn(M.SESSION_TIMEOUT_SEC, sess.timeout_fn)
    return true, sess
end

return M
