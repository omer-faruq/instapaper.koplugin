local ButtonDialog = require("ui/widget/buttondialog")
local DataStorage = require("datastorage")
local FFIUtil = require("ffi/util")
local InfoMessage = require("ui/widget/infomessage")
local JSON = require("json")
local LuaSettings = require("luasettings")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local NetworkMgr = require("ui/network/manager")
local SpinWidget = require("ui/widget/spinwidget")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local https = require("ssl.https")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local ltn12 = require("ltn12")
local socketutil = require("socketutil")
local util = require("util")
local _ = require("gettext")
local N_ = _.ngettext
local T = FFIUtil.template
local Dispatcher = require("dispatcher")
local Event = require("ui/event")

local base64_encode = require("mime").b64
local sha2 = require("ffi/sha2")
local V2 = require("instapaper_v2")
local ReaderReturn = require("instapaper_reader_return")
require("instapaper_doccache_guard")

-- Per-run memory, shared by the file manager's and the reader's plugin
-- instances (main.lua is loaded once per KOReader run):
--   last_list: the last article list shown, for "Continue"
--   finished:  bookmark ids queued by "When finished" in this run
--   progress:  reading progress made on this device, by bookmark id
--   unread_tag and unread_tag_mode: shared by the file manager and reader
local session = {
    last_list = nil,
    finished = {},
    progress = {},
}

-- Background sync (opening a book, Wi-Fi coming up, resume, closing) runs on
-- the UI thread, so it has to stay cheap. NetworkMgr:isOnline() is a blocking
-- DNS lookup that takes 5 s whenever DNS is slow; only check that the device
-- has an address, and only once there is something to send. A request that
-- cannot reach the server fails on its own and stays queued.
local function hasNetwork()
    return NetworkMgr:isConnected() and true or false
end

-- Background requests give up on a silent server well before the 60 s
-- default, and a failed one ends the run instead of trying every item.
local BACKGROUND_BLOCK_TIMEOUT = 5
local BACKGROUND_TOTAL_TIMEOUT = 10

-- Archive attempts for a finished article before it is dropped from the queue.
local FINISHED_MAX_ATTEMPTS = 5
-- The same for a star queued from the end-of-article dialog.
local STAR_MAX_ATTEMPTS = 5
local background_depth = 0

local function inBackground(fn)
    background_depth = background_depth + 1
    local ok, err = pcall(fn)
    background_depth = background_depth - 1
    if not ok then
        error(err, 0)
    end
end

local function isBackground()
    return background_depth > 0
end

local function setRequestTimeout()
    if isBackground() then
        socketutil:set_timeout(BACKGROUND_BLOCK_TIMEOUT, BACKGROUND_TOTAL_TIMEOUT)
    else
        socketutil:set_timeout(
            socketutil.DEFAULT_BLOCK_TIMEOUT,
            socketutil.DEFAULT_TOTAL_TIMEOUT)
    end
end

-- Display name of a list: built-in names, else the folder name we were given.
local function folderTitle(folder_id, folder_name)
    local folder_names = {
        unread  = _("Unread"),
        starred = _("Starred"),
        archive = _("Archive"),
    }
    local title = folder_name or folder_names[folder_id] or folder_id
    if type(title) ~= "string" then
        title = _("Articles")
    end
    return title
end

--------------------------------------------------------------------
-- OAuth 1.0a helpers
--------------------------------------------------------------------

-- RFC 3986 percent-encoding
local function percent_encode(str)
    if not str then return "" end
    str = tostring(str)
    return (str:gsub("([^%w%-%.%_%~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function generate_nonce()
    local chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    local t = {}
    for i = 1, 32 do
        local idx = math.random(1, #chars)
        t[i] = chars:sub(idx, idx)
    end
    return table.concat(t)
end

--------------------------------------------------------------------
-- Plugin
--------------------------------------------------------------------

local Instapaper = WidgetContainer:extend{
    name = "instapaper",
    api_base = "https://www.instapaper.com",
}

-- OAuth 1.0a signature (HMAC-SHA1)
function Instapaper:oauthSign(method, request_url, all_params, consumer_secret, token_secret)
    local keys = {}
    for k in pairs(all_params) do keys[#keys + 1] = k end
    table.sort(keys)

    local parts = {}
    for _, k in ipairs(keys) do
        parts[#parts + 1] = percent_encode(k) .. "=" .. percent_encode(all_params[k])
    end
    local param_string = table.concat(parts, "&")

    local base_string = method:upper()
        .. "&" .. percent_encode(request_url)
        .. "&" .. percent_encode(param_string)

    local signing_key = percent_encode(consumer_secret or "")
        .. "&" .. percent_encode(token_secret or "")

    local hmac_hex = sha2.hmac(sha2.sha1, signing_key, base_string)
    local hmac_binary = sha2.hex_to_bin(hmac_hex)
    return base64_encode(hmac_binary)
end

-- Signed POST request to the Instapaper API.
-- Returns ok, body, http_code.
-- When raw_response is true the body is returned as-is (for non-JSON endpoints).
function Instapaper:apiRequest(endpoint, body_params, raw_response)
    local request_url = self.api_base .. endpoint
    body_params = body_params or {}

    -- OAuth parameters
    local oauth = {
        oauth_consumer_key     = self.consumer_key,
        oauth_nonce            = generate_nonce(),
        oauth_signature_method = "HMAC-SHA1",
        oauth_timestamp        = tostring(os.time()),
        oauth_version          = "1.0",
    }
    if self.oauth_token and self.oauth_token ~= "" then
        oauth.oauth_token = self.oauth_token
    end

    -- Merge all params for signature computation
    local all_params = {}
    for k, v in pairs(oauth)        do all_params[k] = v end
    for k, v in pairs(body_params)  do all_params[k] = v end

    oauth.oauth_signature = self:oauthSign(
        "POST", request_url, all_params,
        self.consumer_secret, self.oauth_token_secret)

    -- Build Authorization header
    local auth_parts = {}
    local oauth_keys = {}
    for k in pairs(oauth) do oauth_keys[#oauth_keys + 1] = k end
    table.sort(oauth_keys)
    for _, k in ipairs(oauth_keys) do
        auth_parts[#auth_parts + 1] = percent_encode(k)
            .. '="' .. percent_encode(oauth[k]) .. '"'
    end
    local auth_header = "OAuth " .. table.concat(auth_parts, ", ")

    -- Build POST body
    local bp = {}
    for k, v in pairs(body_params) do
        bp[#bp + 1] = percent_encode(k) .. "=" .. percent_encode(v)
    end
    local body = table.concat(bp, "&")

    -- Execute request
    local chunks = {}
    setRequestTimeout()
    local result, code = https.request{
        url     = request_url,
        method  = "POST",
        headers = {
            ["Authorization"]  = auth_header,
            ["Content-Type"]   = "application/x-www-form-urlencoded",
            ["Content-Length"]  = tostring(#body),
        },
        source = ltn12.source.string(body),
        sink   = ltn12.sink.table(chunks),
    }
    socketutil:reset_timeout()

    local response_body = table.concat(chunks)

    if result ~= 1 then
        logger.warn("Instapaper: network error on", endpoint, code)
        return false, tostring(code), 0
    end

    if raw_response then
        return code == 200, response_body, code
    end

    if code ~= 200 then
        local ok_json, err_data = pcall(JSON.decode, response_body)
        if ok_json and type(err_data) == "table" then
            for _, item in ipairs(err_data) do
                if item.type == "error" then
                    return false, item.message or "Unknown error", code
                end
            end
        end
        return false, response_body, code
    end

    return true, response_body, code
end

-- "HTTP 402: Instaparser free credit limit exceeded", or the network error.
local function httpError(code, message)
    code = tonumber(code) or 0
    if code == 0 then
        return message or "network error"
    end
    if message and message ~= "" then
        return "HTTP " .. code .. ": " .. message
    end
    return "HTTP " .. code
end

-- Bearer-token request to the Instapaper API v2 (JSON in, JSON out).
-- Returns ok, data (decoded JSON table or nil), http_code, error_message.
function Instapaper:apiRequestV2(method, path, query, json_body)
    local request_url = self.api_base .. "/api/2" .. path .. V2.buildQuery(query)
    local headers = {
        ["Authorization"] = "Bearer " .. (self.oauth_token or ""),
        ["Accept"]        = "application/json",
    }
    local source
    if json_body ~= nil then
        local body = JSON.encode(json_body)
        headers["Content-Type"]   = "application/json"
        headers["Content-Length"] = tostring(#body)
        source = ltn12.source.string(body)
    elseif method == "POST" then
        headers["Content-Length"] = "0"
    end

    local chunks = {}
    setRequestTimeout()
    local result, code = https.request{
        url     = request_url,
        method  = method,
        headers = headers,
        source  = source,
        sink    = ltn12.sink.table(chunks),
    }
    socketutil:reset_timeout()

    if result ~= 1 then
        logger.warn("Instapaper v2: network error on", method, path, code)
        return false, nil, 0, tostring(code)
    end

    local response_body = table.concat(chunks)
    local data
    if response_body ~= "" then
        local ok_json, decoded = pcall(JSON.decode, response_body)
        if ok_json and type(decoded) == "table" then
            data = decoded
        end
    end

    if type(code) ~= "number" or code < 200 or code >= 300 then
        local message = V2.errorMessage(data)
        logger.warn("Instapaper v2:", method, path, code, message)
        if code == 401 and self:switchToV1AfterRejection() then
            message = _("Instapaper API v2 did not accept this login, so the plugin switched back to API v1. Please try again.")
        end
        return false, data, code, message
    end

    if not self.v2_confirmed then
        self.v2_confirmed = true
        self.settings:saveSetting("v2_confirmed", true)
        self.settings:flush()
    end
    return true, data, code
end

--------------------------------------------------------------------
-- API version
--------------------------------------------------------------------

-- Logged in through xAuth: consumer credentials plus token and token secret,
-- which is everything a signed v1 request needs.
function Instapaper:hasV1Credentials()
    return self:isConfigured()
       and self.oauth_token        and self.oauth_token        ~= ""
       and self.oauth_token_secret and self.oauth_token_secret ~= ""
       and true or false
end

-- v2 is the default. v1 stays selectable (Settings → API) for xAuth logins, as
-- a way back while v2 is new; a personal access token only works with v2.
function Instapaper:usesV2()
    return not (self.api_version == "v1" and self:hasV1Credentials())
end

-- Instapaper says tokens issued through xAuth work as v2 bearer tokens. If an
-- account's token is turned away before v2 ever worked for it, fall back to
-- v1 rather than leave an existing login broken. Returns true when it switched.
function Instapaper:switchToV1AfterRejection()
    if self.v2_confirmed or not self:hasV1Credentials() then
        return false
    end
    logger.warn("Instapaper: v2 rejected the xAuth token, switching to API v1")
    self.api_version = "v1"
    self.settings:saveSetting("api_version", "v1")
    self.settings:flush()
    return true
end

--------------------------------------------------------------------
-- API calls (v2, or v1 when selected)
--------------------------------------------------------------------

-- One page of a list. folder_id is the plugin's own list name: "unread",
-- "starred", "archive" or a folder id. Returns ok, bookmarks|error, page_count,
-- total (v2 only, may be nil).
-- v1 has no offset: it always returns the first page.
function Instapaper:apiListBookmarks(folder_id, limit, offset, tag, tag_mode)
    if self:usesV2() then
        local query = V2.listParams(folder_id)
        query.limit = tostring(limit)
        if offset and offset > 0 then
            query.offset = tostring(offset)
        end
        local ok, data, code, err = self:apiRequestV2("GET", "/bookmarks", query)
        if not ok then
            return false, httpError(code, err)
        end
        local bookmarks, page_count, total = V2.parseBookmarkList(data, tag, tag_mode)
        return true, bookmarks, page_count, total
    end

    local params = { limit = tostring(limit) }
    if folder_id then
        params.folder_id = folder_id
    end
    local ok, body, code = self:apiRequest("/api/1/bookmarks/list", params)
    if not ok then
        return false, httpError(code, body)
    end
    local parse_ok, data = pcall(JSON.decode, body)
    if not parse_ok or type(data) ~= "table" then
        return false, _("Failed to parse article list.")
    end
    -- /api/1/bookmarks/list returns array of objects, first is user info
    local bookmarks = {}
    for _, item in ipairs(data) do
        if type(item) == "table" and item.type == "bookmark" then
            table.insert(bookmarks, item)
        end
    end
    return true, bookmarks, #bookmarks
end

-- Article HTML as a full document. Returns html, or nil + error.
function Instapaper:apiGetArticleHtml(bookmark)
    local id = tostring(bookmark.bookmark_id)
    if self:usesV2() then
        local ok, data, code, err = self:apiRequestV2("GET", "/bookmarks/" .. id .. "/parse")
        if not ok then
            return nil, httpError(code, err)
        end
        local html, author = V2.buildArticleHtml(data, bookmark)
        if not html then
            return nil, _("The article has no text.")
        end
        if author and not bookmark.author then
            bookmark.author = author
        end
        if type(data) == "table" and type(data.content) == "table"
                and data.content.paywalled == true then
            logger.info("Instapaper: article looks paywalled, body may be a preview", id)
        end
        return html
    end

    local ok, html, code = self:apiRequest("/api/1/bookmarks/get_text", {
        bookmark_id = id,
    }, true)
    if not ok then
        return nil, httpError(code)
    end
    return html
end

local V1_ACTIONS = {
    archive = "/api/1/bookmarks/archive",
    delete  = "/api/1/bookmarks/delete",
    star    = "/api/1/bookmarks/star",
}

-- "archive", "delete" or "star". Returns ok, error.
function Instapaper:apiBookmarkAction(action, bookmark_id)
    local id = tostring(bookmark_id)
    if self:usesV2() then
        local method, path, body
        if action == "archive" then
            method, path, body = "POST", "/bookmarks/" .. id .. "/move", { section = "archive" }
        elseif action == "delete" then
            method, path = "DELETE", "/bookmarks/" .. id
        else -- star
            method, path = "POST", "/bookmarks/" .. id .. "/like"
        end
        local ok, _d, code, err = self:apiRequestV2(method, path, nil, body)
        return ok, (not ok) and httpError(code, err) or nil
    end

    local ok, body, code = self:apiRequest(V1_ACTIONS[action], { bookmark_id = id })
    return ok, (not ok) and httpError(code, body) or nil
end

-- progress is 0..1. Returns ok, error.
function Instapaper:apiSetProgress(bookmark_id, progress, timestamp)
    local id = tostring(bookmark_id)
    if self:usesV2() then
        local ok, _d, code, err = self:apiRequestV2("POST", "/bookmarks/" .. id, nil, {
            progress = { percentage = progress, timestamp = timestamp },
        })
        return ok, (not ok) and httpError(code, err) or nil
    end

    local ok, body, code = self:apiRequest("/api/1/bookmarks/update_read_progress", {
        bookmark_id        = id,
        progress           = string.format("%.6f", progress),
        progress_timestamp = tostring(timestamp),
    })
    return ok, (not ok) and httpError(code, body) or nil
end

-- params: url, and optional title/description. Returns ok, error.
function Instapaper:apiAddBookmark(params)
    if self:usesV2() then
        local ok, _d, code, err = self:apiRequestV2("POST", "/bookmarks", nil, params)
        return ok, (not ok) and httpError(code, err) or nil
    end

    local ok, body, code = self:apiRequest("/api/1/bookmarks/add", params)
    return ok, (not ok) and httpError(code, body) or nil
end

-- User-created folders as {text, value}, or nil + error.
function Instapaper:apiListFolders()
    if self:usesV2() then
        local ok, data, code, err = self:apiRequestV2("GET", "/folders")
        if not ok then
            return nil, httpError(code, err)
        end
        return V2.parseFolders(data)
    end

    local ok, body, code = self:apiRequest("/api/1/folders/list", {})
    if not ok then
        return nil, httpError(code, body)
    end
    local parse_ok, data = pcall(JSON.decode, body)
    if not parse_ok or type(data) ~= "table" then
        return nil, _("Failed to parse folder list.")
    end
    local folders = {}
    for _, item in ipairs(data) do
        if type(item) == "table" and item.type == "folder" then
            table.insert(folders, {
                text  = item.title or item.slug or tostring(item.folder_id),
                value = tostring(item.folder_id),
            })
        end
    end
    return folders
end

--------------------------------------------------------------------
-- Profile Actions
--------------------------------------------------------------------

function Instapaper:onInstapaperBulkDownload()
    self:ensureOnlineAndLoggedIn(function()
        self:showBulkDownloadDialog()
    end)
    return true
end

function Instapaper:onInstapaperDownloadUnread()
    self:ensureOnlineAndLoggedIn(function()
        local folder_val    = "unread"
        local days_limit    = 0 -- 0 = no limit
        local archive_after = self.settings:readSetting("bulk_archive_after") or false
        local delete_after  = self.settings:readSetting("bulk_delete_after") or false
        self:runBulkDownload(folder_val, days_limit, archive_after, delete_after)
    end)
    return true
end

function Instapaper:onInstapaperUnread()
    self:ensureOnlineAndLoggedIn(function()
        self:fetchAndShowArticles("unread")
    end)
    return true
end

-- One shortcut for every list: a small popup to pick which one to open.
function Instapaper:showListPicker()
    local picker
    local function row(text, action)
        return { {
            text = text,
            callback = function()
                UIManager:close(picker)
                action()
            end,
        } }
    end
    local function folderRow(text, folder_id)
        return row(text, function()
            self:ensureOnlineAndLoggedIn(function()
                self:fetchAndShowArticles(folder_id)
            end)
        end)
    end

    local buttons = {}
    local continue_label = self:getLastListLabel()
    if continue_label then
        buttons[#buttons + 1] = row(continue_label, function()
            self:continueLastList()
        end)
    end
    buttons[#buttons + 1] = folderRow(_("Unread articles"), "unread")
    buttons[#buttons + 1] = folderRow(_("Starred articles"), "starred")
    buttons[#buttons + 1] = folderRow(_("Archived articles"), "archive")
    buttons[#buttons + 1] = row(_("Custom folders"), function()
        self:ensureOnlineAndLoggedIn(function()
            self:fetchAndShowUserFolders()
        end)
    end)

    picker = ButtonDialog:new{
        title = _("Instapaper"),
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(picker)
end

function Instapaper:onInstapaperListPicker()
    self:showListPicker()
    return true
end

function Instapaper:onInstapaperContinueList()
    if self:getLastList() then
        self:continueLastList()
        return true
    end

    -- Nothing recent to restore: open the last used folder (or Unread) fresh
    -- from the server, and say so, since it is not the saved list.
    local folder_id, folder_name = "unread", nil
    local expired = self:getLastList(true)
    local saved = self.settings:readSetting("last_list_folder")
    if expired then
        folder_id, folder_name = expired.folder_id, expired.folder_name
    elseif type(saved) == "table" and saved.value then
        folder_id, folder_name = saved.value, saved.text
    end
    self:ensureOnlineAndLoggedIn(function()
        self:fetchAndShowArticles(folder_id, folder_name,
            T(_("No recent list to continue.\nOpening %1…"),
                folderTitle(folder_id, folder_name)))
    end)
    return true
end

function Instapaper:onDispatcherRegisterActions()
    Dispatcher:registerAction("instapaper_bulk_download",
        { category = "none", event = "InstapaperBulkDownload", title = _("Instapaper bulk download"), general = true, })
    Dispatcher:registerAction("instapaper_download_unread",
        { category = "none", event = "InstapaperDownloadUnread", title = _("Instapaper download unread"), general = true, })
    Dispatcher:registerAction("instapaper_list_picker",
        { category = "none", event = "InstapaperListPicker", title = _("Instapaper: choose list"), general = true, })
    Dispatcher:registerAction("instapaper_unread",
        { category = "none", event = "InstapaperUnread", title = _("Instapaper: unread"), general = true, })
    Dispatcher:registerAction("instapaper_continue_list",
        { category = "none", event = "InstapaperContinueList", title = _("Instapaper: continue last list"), general = true, separator = true, })
end

--------------------------------------------------------------------
-- Settings
--------------------------------------------------------------------

function Instapaper:init()
    self.ui.menu:registerToMainMenu(self)
    self:onDispatcherRegisterActions()
    self:loadSettings()
    self:loadPendingPool()
    if self.ui and self.ui.link then
        self:registerLinkPopupButton()
    end
end

function Instapaper:onReaderReady()
    -- Reader modules have finished loading their normal sidecar position at this
    -- point. Apply a newer Instapaper position on the next UI tick.
    UIManager:nextTick(function()
        self:restoreRemoteReadingProgress()
    end)

    -- "Back to the list" button, corner tap, end-of-article dialog, Back key.
    local ok, err = pcall(ReaderReturn.setup, self)
    if not ok then
        logger.warn("Instapaper: reader return setup failed", tostring(err))
    end

    if hasNetwork() then
        UIManager:scheduleIn(2, function()
            self:backgroundSync({ pending = true, silent = true })
        end)
    end
end

local pack = table.pack or function(...) return { n = select("#", ...), ... } end
local unpack = table.unpack or unpack

-- In a forked child: the child's settings writes would race the parent's
-- copy, so flushing is off in there. API state it changes is sent back
-- instead (childApiState / adoptApiState).
local function muteChildSettings(plugin)
    local function noFlush() end
    if plugin.settings then
        plugin.settings.flush = noFlush
    end
    if plugin.pending_pool then
        plugin.pending_pool.flush = noFlush
    end
end

local function childApiState(plugin)
    return { api_version = plugin.api_version, v2_confirmed = plugin.v2_confirmed }
end

-- Only plain data crosses the pipe (string.buffer cannot encode functions or
-- userdata, which a JSON null may be).
local function plainCopy(value, depth)
    local kind = type(value)
    if kind == "string" or kind == "number" or kind == "boolean" then
        return value
    end
    if kind ~= "table" or (depth or 0) > 20 then
        return nil
    end
    local copy = {}
    for k, v in pairs(value) do
        if type(k) == "string" or type(k) == "number" then
            copy[k] = plainCopy(v, (depth or 0) + 1)
        end
    end
    return copy
end

-- The plugin instance of whatever is on screen now. A closed reader's instance
-- only lives on in callbacks it scheduled, and its settings copy is stale by
-- then: queue edits go through the live one.
local function liveInstance(fallback)
    local ReaderUI = require("apps/reader/readerui")
    local FileManager = require("apps/filemanager/filemanager")
    local ui = ReaderUI.instance or FileManager.instance
    return ui and ui.instapaper or fallback
end

-- One detached sync at a time, shared by the reader's and the file manager's
-- instances. A sync asked for while one runs is folded into a single rerun.
local detached_sync = { running = false, again = nil }

-- Sends whatever is queued. Costs nothing when every queue is empty.
-- opts.pending: also send the pending URL pool; opts.silent: no report for it.
-- The requests run in a forked process: on the UI thread a single one held
-- the screen for 7 s. The child only talks to the server; the queues are
-- edited here once it reports back. Without fork, sends on the UI thread.
function Instapaper:backgroundSync(opts)
    opts = opts or {}
    if detached_sync.running then
        local again = detached_sync.again or { silent = true }
        again.pending = again.pending or opts.pending
        again.silent = again.silent and opts.silent and true or false
        detached_sync.again = again
        return
    end
    if not self:isLoggedIn() or not hasNetwork() then
        return
    end

    local jobs = self:collectSyncJobs(opts)
    if not jobs then
        return
    end
    if #jobs.urls + #jobs.progress + #jobs.star + #jobs.archive == 0 then
        -- Only local work left (deleting archived articles).
        self:applySyncResults({}, opts)
        return
    end

    local pid, read_fd
    if type(FFIUtil.runInSubProcess) == "function" then
        pid, read_fd = FFIUtil.runInSubProcess(function(_pid, child_write_fd)
            local ok, done = pcall(self.runSyncJobs, self, jobs)
            FFIUtil.writeToFD(child_write_fd, ok and JSON.encode(done) or "", true)
        end, true)
    end
    if not pid then
        self:syncInForeground(opts)
        return
    end

    detached_sync.running = true
    local function collect()
        if not FFIUtil.isSubProcessDone(pid) then
            UIManager:scheduleIn(1, collect)
            return
        end
        detached_sync.running = false
        local live = liveInstance(self)
        local decoded, done = pcall(JSON.decode, FFIUtil.readAllFromFD(read_fd))
        if decoded and type(done) == "table" then
            local ok, err = pcall(live.applySyncResults, live, done, opts)
            if not ok then
                logger.warn("Instapaper: applying sync results failed", tostring(err))
            end
        else
            logger.warn("Instapaper: background sync process returned nothing")
        end
        local again = detached_sync.again
        detached_sync.again = nil
        if again then
            live:backgroundSync(again)
        end
    end
    UIManager:scheduleIn(1, collect)
end

-- What a child changed about the API (v2 confirmed, switched to v1 after a
-- rejection) and could not save itself.
function Instapaper:adoptApiState(state)
    if type(state) ~= "table" or not self.settings then
        return
    end
    local changed = false
    if state.api_version and state.api_version ~= self.api_version then
        self.api_version = state.api_version
        self.settings:saveSetting("api_version", self.api_version)
        changed = true
    end
    if state.v2_confirmed and not self.v2_confirmed then
        self.v2_confirmed = true
        self.settings:saveSetting("v2_confirmed", true)
        changed = true
    end
    if changed then
        self.settings:flush()
    end
end

-- Run fn(self) in a forked process behind a message saying `text`, so a slow
-- server (11 s seen for one list) does not freeze the screen and a tap on the
-- message cancels. on_done(...) then gets fn's results, on a later tick and
-- outside Trapper's coroutine (which would swallow its errors). When
-- cancelled, on_cancel() runs instead, if given.
function Instapaper:runDetached(text, fn, on_done, on_cancel)
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        local completed, result = Trapper:dismissableRunInSubprocess(function()
            muteChildSettings(self)
            local results = pack(fn(self))
            return { results = plainCopy(results), api = childApiState(self) }
        end, text .. "\n\n" .. _("Tap to cancel."))
        if not completed or type(result) ~= "table" or type(result.results) ~= "table" then
            -- Cancelled (or the fork failed, which Trapper reports the same way).
            logger.info("Instapaper: request cancelled or failed:", text)
            if on_cancel then
                UIManager:nextTick(on_cancel)
            end
            return
        end
        UIManager:nextTick(function()
            self:adoptApiState(result.api)
            on_done(unpack(result.results, 1, result.results.n))
        end)
    end)
end

-- The old way, for when fork is unavailable.
function Instapaper:syncInForeground(opts)
    inBackground(function()
        if opts.pending and self:countPending() > 0 then
            self:drainPendingQueue({ silent = opts.silent })
        end
        self:drainProgressQueue()
        self:drainStarQueue()
        self:drainFinishedQueue()
    end)
end

-- Snapshot of the queues for the child. nil when there is nothing to do.
function Instapaper:collectSyncJobs(opts)
    local jobs = { urls = {}, progress = {}, star = {}, archive = {} }

    if opts.pending then
        for _, item in ipairs(self:getPendingUrls()) do
            jobs.urls[#jobs.urls + 1] = {
                url = item.url, title = item.title, added_at = item.added_at,
            }
        end
    end

    local pending = self:getPendingProgress()
    local malformed = false
    for bookmark_id, item in pairs(pending) do
        local progress = type(item) == "table" and tonumber(item.progress)
        local timestamp = type(item) == "table" and tonumber(item.progress_timestamp)
        if progress and timestamp then
            jobs.progress[#jobs.progress + 1] = {
                bookmark_id = bookmark_id, progress = progress, timestamp = timestamp,
            }
        else
            -- Discard rather than retry forever.
            pending[bookmark_id] = nil
            malformed = true
        end
    end
    if malformed then
        self:savePendingProgress(pending)
    end

    for bookmark_id in pairs(self:getPendingStarred()) do
        jobs.star[#jobs.star + 1] = bookmark_id
    end

    local local_work = false
    for bookmark_id, item in pairs(self:getPendingFinished()) do
        if type(item) == "table" then
            if item.archived then
                local_work = true
            else
                jobs.archive[#jobs.archive + 1] = bookmark_id
            end
        end
    end

    if #jobs.urls + #jobs.progress + #jobs.star + #jobs.archive == 0 and not local_work then
        return nil
    end
    return jobs
end

-- Runs in the forked child: requests only, the queues are edited by the
-- parent. Each queue stops at its first failure, like the background drains.
function Instapaper:runSyncJobs(jobs)
    muteChildSettings(self)

    local done = {
        urls = {}, progress = {}, starred = {}, star_failed = {},
        archived = {}, archive_failed = {},
    }
    for _, item in ipairs(jobs.urls) do
        if not self:addBookmark(item.url, item.title) then
            break
        end
        done.urls[#done.urls + 1] = item
    end
    for _, item in ipairs(jobs.progress) do
        if not self:sendReadingProgress(item.bookmark_id, item.progress, item.timestamp) then
            break
        end
        done.progress[#done.progress + 1] = item
    end
    for _, bookmark_id in ipairs(jobs.star or {}) do
        local call_ok, starred, err = pcall(self.apiBookmarkAction, self, "star", bookmark_id)
        if not (call_ok and starred) then
            logger.warn("Instapaper: queued star failed", bookmark_id, tostring(err or starred))
            done.star_failed[#done.star_failed + 1] = bookmark_id
            break
        end
        done.starred[#done.starred + 1] = bookmark_id
    end
    for _, bookmark_id in ipairs(jobs.archive) do
        local call_ok, archived, err = pcall(self.apiBookmarkAction, self, "archive", bookmark_id)
        if not (call_ok and archived) then
            logger.warn("Instapaper: archive after finishing failed",
                bookmark_id, tostring(err or archived))
            done.archive_failed[#done.archive_failed + 1] = bookmark_id
            break
        end
        done.archived[#done.archived + 1] = bookmark_id
    end
    done.api = childApiState(self)
    return done
end

-- Back in the parent: take what went through off the queues. Re-reads every
-- queue, so entries added while the child ran are kept.
function Instapaper:applySyncResults(done, opts)
    self:adoptApiState(done.api)
    for _, item in ipairs(done.progress or {}) do
        self:removeQueuedReadingProgress(item.bookmark_id, tonumber(item.timestamp) or 0)
    end
    self:applyStarResults(done.starred, done.star_failed)

    local archived, failed = {}, {}
    for _, bookmark_id in ipairs(done.archived or {}) do
        archived[tostring(bookmark_id)] = true
    end
    for _, bookmark_id in ipairs(done.archive_failed or {}) do
        failed[tostring(bookmark_id)] = true
    end
    local finished = self:getPendingFinished()
    local changed = false
    for bookmark_id, item in pairs(finished) do
        if type(item) == "table" then
            if archived[bookmark_id] then
                item.archived = true
                changed = true
            elseif failed[bookmark_id] then
                item.attempts = (tonumber(item.attempts) or 0) + 1
                if item.attempts >= FINISHED_MAX_ATTEMPTS then
                    finished[bookmark_id] = nil
                end
                changed = true
            end
            -- Delete only after the server has the article archived.
            if item.archived and (not item.filepath
                    or self:deleteLocalArticle(item.filepath)) then
                finished[bookmark_id] = nil
                changed = true
            end
        end
    end
    if changed then
        self:savePendingFinished(finished)
    end

    local sent_urls = done.urls or {}
    if #sent_urls == 0 and not (opts.pending and not opts.silent) then
        return
    end
    local sent = {}
    for _, item in ipairs(sent_urls) do
        sent[tostring(item.url) .. "\0" .. tostring(item.added_at)] = true
    end
    local remaining = {}
    for _, item in ipairs(self:getPendingUrls()) do
        if not sent[tostring(item.url) .. "\0" .. tostring(item.added_at)] then
            remaining[#remaining + 1] = item
        end
    end
    if #sent_urls > 0 then
        self:savePendingUrls(remaining)
    end

    if opts.silent or not opts.pending then
        return
    end
    local parts = {}
    if #sent_urls > 0 then
        parts[#parts + 1] = T(_("Sent %1 pending URL(s) to Instapaper."), #sent_urls)
    end
    if #remaining > 0 then
        parts[#parts + 1] = T(_("%1 still pending."), #remaining)
    end
    if #parts > 0 then
        local Notification = require("ui/widget/notification")
        UIManager:show(Notification:new{ text = table.concat(parts, " ") })
    end
end

function Instapaper:onNetworkConnected()
    UIManager:scheduleIn(1, function()
        -- If an Instapaper article is currently open, include its current
        -- position in the batch that is about to be sent.
        self:captureCurrentReadingProgress()
        self:backgroundSync({ pending = true, silent = false })
    end)
end

function Instapaper:onResume()
    -- A suspend may have queued progress while Wi-Fi was unavailable or while
    -- the device was going to sleep. Retry silently after resume if already
    -- online; this never turns Wi-Fi on by itself.
    if hasNetwork() then
        UIManager:scheduleIn(1, function()
            self:backgroundSync()
        end)
    end
end

function Instapaper:onSuspend()
    -- Persist locally only. Avoid blocking suspend on a network request.
    self:captureCurrentReadingProgress()
end

function Instapaper:onCloseDocument()
    -- CloseDocument is emitted while the reader still exposes the live reading
    -- position. Queue it, then send without holding the close up. The results
    -- come back after the reader is gone, so a finished article can be deleted.
    self:captureCurrentReadingProgress()
    self:queueFinishedCurrentDocument()
    self:backgroundSync()

    -- Reading an article opened from a list counts as using that list, so
    -- "Continue" is still offered for an hour after a long read.
    if session.last_list and self.ui and self.ui.document
            and ReaderReturn.isArticle(self.ui.document.file) then
        session.last_list.time = os.time()
    end
end

function Instapaper:loadSettings()
    self.settings = LuaSettings:open(
        DataStorage:getSettingsDir() .. "/instapaper.lua")
    self.consumer_key       = self.settings:readSetting("consumer_key")
    self.consumer_secret    = self.settings:readSetting("consumer_secret")
    self.oauth_token        = self.settings:readSetting("oauth_token")
    self.oauth_token_secret = self.settings:readSetting("oauth_token_secret")
    self.username           = self.settings:readSetting("username")
    self.api_version        = self.settings:readSetting("api_version") or "v2"
    self.v2_confirmed       = self.settings:readSetting("v2_confirmed") or false
    self.article_limit      = self.settings:readSetting("article_limit") or 50
    if session.unread_tag == nil then
        session.unread_tag = self.settings:readSetting("unread_tag")
            or self.settings:readSetting("unread_excluded_tag") or ""
        session.unread_tag_mode = self.settings:readSetting("unread_tag_mode") or "hide"
    end
    self.output_format      = self.settings:readSetting("output_format") or "html"
    self.include_images     = self.settings:readSetting("include_images") or false
    -- Designed EPUB cover (title + lead image + author): on unless turned off.
    local designed_cover    = self.settings:readSetting("designed_cover")
    self.designed_cover     = (designed_cover == nil) and true or designed_cover
    self.after_download_action = self.settings:readSetting("after_download_action") or "none"
    self.after_finish_action = self.settings:readSetting("after_finish_action") or "none"
    self.cache_folder       = self.settings:readSetting("cache_folder")
    self.auto_connect_network = self.settings:readSetting("auto_connect_network")
    if self.auto_connect_network == nil then
        self.auto_connect_network = true
    end
end

function Instapaper:saveSettings()
    self.settings:saveSetting("consumer_key",       self.consumer_key)
    self.settings:saveSetting("consumer_secret",    self.consumer_secret)
    self.settings:saveSetting("oauth_token",        self.oauth_token)
    self.settings:saveSetting("oauth_token_secret", self.oauth_token_secret)
    self.settings:saveSetting("username",           self.username)
    self.settings:saveSetting("api_version",        self.api_version)
    self.settings:saveSetting("v2_confirmed",       self.v2_confirmed)
    self.settings:saveSetting("article_limit",      self.article_limit)
    self.settings:saveSetting("unread_tag", session.unread_tag)
    self.settings:saveSetting("unread_tag_mode", session.unread_tag_mode)
    self.settings:saveSetting("output_format",      self.output_format)
    self.settings:saveSetting("include_images",     self.include_images)
    self.settings:saveSetting("designed_cover",     self.designed_cover)
    self.settings:saveSetting("after_download_action", self.after_download_action)
    self.settings:saveSetting("after_finish_action", self.after_finish_action)
    self.settings:saveSetting("cache_folder",       self.cache_folder)
    self.settings:saveSetting("auto_connect_network", self.auto_connect_network)
    self.settings:flush()
end

--------------------------------------------------------------------
-- Reading progress sync
--------------------------------------------------------------------

-- Pending progress is stored in the existing Instapaper settings file.
-- The table is keyed by bookmark_id, so only the newest unsent position for
-- each article is retained.
function Instapaper:getPendingProgress()
    if not self.settings then
        return {}
    end
    local pending = self.settings:readSetting("pending_progress")
    if type(pending) ~= "table" then
        return {}
    end
    return pending
end

function Instapaper:savePendingProgress(pending)
    if not self.settings then
        return
    end
    self.settings:saveSetting("pending_progress", pending or {})
    self.settings:flush()
end

function Instapaper:queueReadingProgress(bookmark_id, progress, timestamp)
    if bookmark_id == nil or progress == nil then
        return
    end

    local key = tostring(bookmark_id)
    local pending = self:getPendingProgress()
    local previous = pending[key]
    local previous_timestamp = type(previous) == "table"
        and tonumber(previous.progress_timestamp or 0) or 0

    if previous_timestamp <= timestamp then
        pending[key] = {
            bookmark_id = key,
            progress = progress,
            progress_timestamp = timestamp,
        }
        self:savePendingProgress(pending)
    end
end

function Instapaper:removeQueuedReadingProgress(bookmark_id, timestamp)
    local key = tostring(bookmark_id)
    local pending = self:getPendingProgress()
    local item = pending[key]

    -- Do not remove a newer position that may have replaced the one just sent.
    if type(item) == "table"
            and tonumber(item.progress_timestamp or 0) <= timestamp then
        pending[key] = nil
        self:savePendingProgress(pending)
    end
end

function Instapaper:sendReadingProgress(bookmark_id, progress, timestamp)
    if not self:isLoggedIn() or not hasNetwork() then
        return false
    end

    local call_ok, ok, err = pcall(
        self.apiSetProgress, self, bookmark_id, progress, timestamp)

    if not call_ok then
        logger.warn("Instapaper progress sync: request error", tostring(ok))
        return false
    end

    if not ok then
        logger.warn(
            "Instapaper progress sync: update failed",
            tostring(bookmark_id), tostring(err))
        return false
    end

    return true
end

function Instapaper:drainProgressQueue()
    if self._progress_queue_draining or not self:isLoggedIn() then
        return
    end

    local pending = self:getPendingProgress()
    if next(pending) == nil or not hasNetwork() then
        return
    end

    self._progress_queue_draining = true

    local ok, err = pcall(function()
        local ids = {}
        for bookmark_id in pairs(pending) do
            ids[#ids + 1] = bookmark_id
        end

        for _, bookmark_id in ipairs(ids) do
            if not hasNetwork() then
                break
            end

            -- Reload before every send in case the stored value changed.
            local latest = self:getPendingProgress()[bookmark_id]
            if type(latest) == "table" then
                local progress = tonumber(latest.progress)
                local timestamp = tonumber(latest.progress_timestamp)

                if progress and timestamp then
                    if self:sendReadingProgress(
                            bookmark_id, progress, timestamp) then
                        self:removeQueuedReadingProgress(
                            bookmark_id, timestamp)
                    else
                        -- Retry the remaining entries on a later network event.
                        break
                    end
                else
                    -- Discard malformed queue entries rather than retrying them
                    -- forever.
                    local cleaned = self:getPendingProgress()
                    cleaned[bookmark_id] = nil
                    self:savePendingProgress(cleaned)
                end
            end
        end
    end)

    self._progress_queue_draining = false

    if not ok then
        logger.warn("Instapaper progress sync: queue error", tostring(err))
    end
end

function Instapaper:getCurrentInstapaperBookmarkId()
    if not self.ui or not self.ui.doc_settings then
        return nil
    end

    local ok, bookmark_id = pcall(
        self.ui.doc_settings.readSetting,
        self.ui.doc_settings,
        "instapaper_bookmark_id"
    )
    if not ok or bookmark_id == nil or tostring(bookmark_id) == "" then
        return nil
    end

    return tostring(bookmark_id)
end

function Instapaper:getCurrentReadingProgress()
    if not self.ui or not self.ui.document then
        return nil
    end

    local ok, progress = pcall(function()
        local info = self.ui.document.info or {}

        if info.has_pages then
            if self.ui.paging and self.ui.paging.getLastPercent then
                return self.ui.paging:getLastPercent()
            end
        else
            if self.ui.rolling and self.ui.rolling.getLastPercent then
                return self.ui.rolling:getLastPercent()
            end
        end

        return nil
    end)

    if not ok then
        logger.warn(
            "Instapaper progress sync: could not read position",
            tostring(progress))
        return nil
    end

    progress = tonumber(progress)
    if not progress then
        return nil
    end

    if progress < 0 then progress = 0 end
    if progress > 1 then progress = 1 end
    return progress
end

function Instapaper:saveCurrentLocalProgressTimestamp(timestamp)
    if not self.ui or not self.ui.doc_settings then
        return
    end

    local ok, err = pcall(function()
        self.ui.doc_settings:saveSetting(
            "instapaper_local_progress_timestamp",
            timestamp
        )
        self.ui.doc_settings:flush()
    end)

    if not ok then
        logger.warn(
            "Instapaper progress sync: could not save local timestamp",
            tostring(err))
    end
end

function Instapaper:restoreRemoteReadingProgress()
    if not self.ui or not self.ui.document or not self.ui.doc_settings then
        return
    end

    local bookmark_id = self:getCurrentInstapaperBookmarkId()
    if not bookmark_id then
        return
    end

    local ok, remote_progress, remote_timestamp, local_timestamp = pcall(function()
        return
            self.ui.doc_settings:readSetting("instapaper_remote_progress"),
            self.ui.doc_settings:readSetting("instapaper_remote_progress_timestamp"),
            self.ui.doc_settings:readSetting("instapaper_local_progress_timestamp")
    end)

    if not ok then
        logger.warn(
            "Instapaper progress sync: could not read saved remote progress",
            tostring(remote_progress))
        return
    end

    remote_progress = tonumber(remote_progress)
    remote_timestamp = tonumber(remote_timestamp) or 0
    local_timestamp = tonumber(local_timestamp) or 0

    if not remote_progress then
        return
    end

    if remote_progress < 0 then remote_progress = 0 end
    if remote_progress > 1 then remote_progress = 1 end

    -- Normally timestamps decide which copy is newer. The fallback covers old
    -- Instapaper records that carry progress but no usable progress timestamp.
    local should_apply = remote_timestamp > local_timestamp
        or (local_timestamp == 0
            and remote_timestamp == 0
            and remote_progress > 0)

    if not should_apply then
        return
    end

    -- KOReader's GotoPercent event expects 0..100, while Instapaper stores 0..1.
    self.ui:handleEvent(Event:new("GotoPercent", remote_progress * 100))

    -- Treat the pulled position as the local baseline. A later page turn/close
    -- will get a newer os.time() value and can then be pushed back normally.
    self:saveCurrentLocalProgressTimestamp(remote_timestamp)

    logger.info(
        "Instapaper progress sync: restored remote position",
        bookmark_id, string.format("%.1f%%", remote_progress * 100))
end

function Instapaper:captureCurrentReadingProgress()
    local bookmark_id = self:getCurrentInstapaperBookmarkId()
    if not bookmark_id then
        return
    end

    local progress = self:getCurrentReadingProgress()
    if progress == nil then
        return
    end

    local timestamp = os.time()
    session.progress[bookmark_id] = progress

    -- Remember when this device last produced a reading position. This is used
    -- to decide whether a subsequently downloaded Instapaper position is newer.
    self:saveCurrentLocalProgressTimestamp(timestamp)

    -- Persist first so an interrupted request cannot lose the newest position.
    -- Skip queuing while logged out: pending_progress is account-scoped, and a
    -- later login (possibly to a different account) must not inherit stale
    -- entries that logout() already cleared.
    if self:isLoggedIn() then
        self:queueReadingProgress(bookmark_id, progress, timestamp)
    end

end

-- Store the remote bookmark id in KOReader's normal per-document sidecar.
-- This lets the reader-side plugin recognise downloaded Instapaper documents
-- without changing filenames or EPUB contents.
function Instapaper:writeInstapaperDocumentIdentity(filepath, bookmark)
    if not filepath
            or type(bookmark) ~= "table"
            or bookmark.bookmark_id == nil then
        return
    end

    local ok, err = pcall(function()
        local DocSettings = require("docsettings")
        local doc_settings = DocSettings:open(filepath)
        doc_settings:saveSetting(
            "instapaper_bookmark_id",
            tostring(bookmark.bookmark_id)
        )
        -- KOReader only hashes the file when this is unset, and progress sync
        -- matches documents by it. Images and the designed cover can differ
        -- between devices, so derive it from the article instead. Variants whose
        -- DOM differs stay apart: positions do not carry over between them.
        local variant = filepath:match("%.(%w+)$")
        if variant == "epub" and self.include_images then
            variant = "epub+images"
        end
        doc_settings:saveSetting(
            "partial_md5_checksum",
            sha2.md5("instapaper:" .. tostring(bookmark.bookmark_id) .. ":" .. variant)
        )
        -- A fresh download is a new reading pass: let finishing it count again.
        doc_settings:delSetting("instapaper_finished_queued")

        if bookmark.progress ~= nil then
            doc_settings:saveSetting(
                "instapaper_remote_progress",
                tonumber(bookmark.progress) or 0
            )
        end

        if bookmark.progress_timestamp ~= nil then
            doc_settings:saveSetting(
                "instapaper_remote_progress_timestamp",
                tonumber(bookmark.progress_timestamp) or 0
            )
        end

        doc_settings:flush()
    end)

    if not ok then
        logger.warn(
            "Instapaper progress sync: could not write document identity for",
            tostring(filepath), tostring(err))
    end
end

--------------------------------------------------------------------
-- After finishing an article
--------------------------------------------------------------------

-- Finished articles waiting to be archived (and optionally deleted locally),
-- keyed by bookmark_id. Like pending_progress, this is account-scoped and
-- survives restarts so an offline close is archived on the next connection.
-- (FINISHED_MAX_ATTEMPTS is declared at the top: backgroundSync uses it too.)

function Instapaper:getPendingFinished()
    if not self.settings then
        return {}
    end
    local pending = self.settings:readSetting("pending_finished")
    if type(pending) ~= "table" then
        return {}
    end
    return pending
end

function Instapaper:savePendingFinished(pending)
    if not self.settings then
        return
    end
    self.settings:saveSetting("pending_finished", pending or {})
    self.settings:flush()
end

-- Finished = marked as finished in KOReader, or the end of the text reached.
function Instapaper:isCurrentDocumentFinished()
    local ok, finished = pcall(function()
        local summary = self.ui.doc_settings:readSetting("summary")
        if type(summary) == "table" and summary.status == "complete" then
            return true
        end

        local progress = self:getCurrentReadingProgress()
        if progress and progress >= 0.99 then
            return true
        end

        -- In scroll mode the percentage is taken from the top of the screen,
        -- so it never reaches 100%: check whether the bottom is visible.
        local rolling = self.ui.rolling
        if rolling and self.ui.view and self.ui.view.view_mode ~= "page" then
            local doc_height = self.ui.document.info.doc_height
            local Screen = require("device").screen
            return doc_height and rolling.current_pos
                and rolling.current_pos + Screen:getHeight() >= doc_height
        end
        return false
    end)
    return ok and finished or false
end

function Instapaper:queueFinishedCurrentDocument()
    local action = self.after_finish_action
    if action ~= "archive" and action ~= "delete" then
        return
    end
    local bookmark_id = self:getCurrentInstapaperBookmarkId()
    if not bookmark_id or not self:isLoggedIn() then
        return
    end
    if self.ui.doc_settings:isTrue("instapaper_finished_queued")
            or not self:isCurrentDocumentFinished() then
        return
    end

    local pending = self:getPendingFinished()
    pending[bookmark_id] = {
        bookmark_id = bookmark_id,
        filepath = action == "delete" and self.ui.document.file or nil,
    }
    self:savePendingFinished(pending)
    session.finished[bookmark_id] = true

    -- ReaderUI has already saved the sidecar before CloseDocument, so flush
    -- again to keep the flag. It stops re-archiving on every later close.
    pcall(function()
        self.ui.doc_settings:saveSetting("instapaper_finished_queued", true)
        self.ui.doc_settings:flush()
    end)
    -- The callers send it with backgroundSync().
end

-- Returns true once the file is gone, false to retry later.
function Instapaper:deleteLocalArticle(filepath)
    if lfs.attributes(filepath, "mode") ~= "file" then
        return true
    end
    local ReaderUI = require("apps/reader/readerui")
    if ReaderUI.instance and ReaderUI.instance.document
            and ReaderUI.instance.document.file == filepath then
        return false
    end

    -- FileManager's helper also removes the sidecar and the history and
    -- collection entries; it does not use self for a single file.
    local FileManager = require("apps/filemanager/filemanager")
    if not FileManager.deleteFile(FileManager.instance or FileManager, filepath, true) then
        return false
    end
    if FileManager.instance then
        FileManager.instance:onRefresh()
    end
    return true
end

function Instapaper:drainFinishedQueue()
    if self._finished_queue_draining or not self:isLoggedIn() then
        return
    end

    local ids = {}
    for bookmark_id in pairs(self:getPendingFinished()) do
        ids[#ids + 1] = bookmark_id
    end
    if #ids == 0 or not hasNetwork() then
        return
    end

    self._finished_queue_draining = true

    local ok, err = pcall(function()
        for _, bookmark_id in ipairs(ids) do
            if not hasNetwork() then
                break
            end

            local pending = self:getPendingFinished()
            local item = pending[bookmark_id]
            local failed = false
            if type(item) == "table" then
                if not item.archived then
                    local call_ok, archived, archive_err = pcall(
                        self.apiBookmarkAction, self, "archive", bookmark_id)
                    if call_ok and archived then
                        item.archived = true
                    else
                        failed = true
                        logger.warn("Instapaper: archive after finishing failed",
                            bookmark_id, tostring(archive_err or archived))
                        item.attempts = (tonumber(item.attempts) or 0) + 1
                        if item.attempts >= FINISHED_MAX_ATTEMPTS then
                            pending[bookmark_id] = nil
                        end
                    end
                end

                -- Delete only after the server has the article archived.
                if item.archived and (not item.filepath
                        or self:deleteLocalArticle(item.filepath)) then
                    pending[bookmark_id] = nil
                end
                self:savePendingFinished(pending)
            end
            if failed and isBackground() then
                break
            end
        end
    end)

    self._finished_queue_draining = false

    if not ok then
        logger.warn("Instapaper: finished queue error", tostring(err))
    end
end

-- Consumer key and secret: only needed for the email/password (xAuth) login
-- and for v1 requests. A personal access token works without them.
function Instapaper:isConfigured()
    return self.consumer_key    and self.consumer_key    ~= ""
       and self.consumer_secret and self.consumer_secret ~= ""
end

-- Any saved token counts: xAuth tokens work on both APIs, a personal access
-- token (no token secret) on v2 only, and usesV2() routes accordingly.
function Instapaper:isLoggedIn()
    return self.oauth_token and self.oauth_token ~= "" and true or false
end

--------------------------------------------------------------------
-- Main menu
--------------------------------------------------------------------

function Instapaper:addToMainMenu(menu_items)
    menu_items.instapaper = {
        text = _("Instapaper"),
        sorting_hint = "tools",
        sub_item_table_func = function()
            return self:getMainMenuItems()
        end,
    }
end

function Instapaper:getMainMenuItems()
    local items = {
        {
            text = _("Unread articles"),
            callback = function()
                self:ensureOnlineAndLoggedIn(function()
                    self:fetchAndShowArticles("unread")
                end)
            end,
        },
        {
            text = _("Starred articles"),
            callback = function()
                self:ensureOnlineAndLoggedIn(function()
                    self:fetchAndShowArticles("starred")
                end)
            end,
        },
        {
            text = _("Archived articles"),
            callback = function()
                self:ensureOnlineAndLoggedIn(function()
                    self:fetchAndShowArticles("archive")
                end)
            end,
            separator = true,
        },
        {
            text = _("Custom folders"),
            callback = function()
                self:ensureOnlineAndLoggedIn(function()
                    self:fetchAndShowUserFolders()
                end)
            end,
        },
        {
            text = _("Bulk download..."),
            callback = function()
                self:ensureOnlineAndLoggedIn(function()
                    self:showBulkDownloadDialog()
                end)
            end,
        },
        {
            text = _("Open downloads folder"),
            callback = function()
                self:openDownloadsFolder()
            end,
        },
        {
            text = _("Clear downloads cache"),
            keep_menu_open = true,
            callback = function()
                self:clearDownloadsCache()
            end,
        },
        {
            text_func = function()
                local count = #self:getPendingUrls()
                if count > 0 then
                    return T(_("Process pending URLs (%1)"), tostring(count))
                else
                    return _("Process pending URLs")
                end
            end,
            callback = function()
                self:processPendingPool()
            end,
            separator = true,
        },
        {
            text = _("Settings"),
            sub_item_table_func = function()
                return self:getSettingsMenuItems()
            end,
        },
        {
            text = _("API credentials"),
            keep_menu_open = true,
            callback = function()
                self:showCredentialsDialog()
            end,
        },
        {
            text_func = function()
                if self:isLoggedIn() then
                    if self.username and self.username ~= "" then
                        return T(_("Log out (%1)"), self.username)
                    else
                        return _("Log out")
                    end
                else
                    return _("Log in")
                end
            end,
            keep_menu_open = true,
            callback = function()
                if self:isLoggedIn() then
                    self:logout()
                else
                    self:showLoginMethodDialog()
                end
            end,
        },
    }

    -- Back to the list left within the last hour, as it was.
    local continue_label = self:getLastListLabel()
    if continue_label then
        table.insert(items, 1, {
            text = continue_label,
            callback = function()
                self:continueLastList()
            end,
            separator = true,
        })
    end
    return items
end

function Instapaper:ensureOnlineAndLoggedIn(callback)
    if not self:isLoggedIn() then
        UIManager:show(InfoMessage:new{
            text = _("Please log in to Instapaper first."),
        })
        return
    end
    NetworkMgr:runWhenOnline(function()
        callback()
    end)
end

--------------------------------------------------------------------
-- Dialogs
--------------------------------------------------------------------

function Instapaper:showCredentialsDialog()
    self.cred_dialog = MultiInputDialog:new{
        title = _("Instapaper API credentials"),
        fields = {
            {
                text = self.consumer_key or "",
                hint = _("Consumer key"),
            },
            {
                text = self.consumer_secret or "",
                hint = _("Consumer secret"),
            },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(self.cred_dialog)
                    end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local fields = self.cred_dialog:getFields()
                        local changed = fields[1] ~= (self.consumer_key or "")
                                     or fields[2] ~= (self.consumer_secret or "")
                        self.consumer_key    = fields[1]
                        self.consumer_secret = fields[2]
                        -- An xAuth token is bound to the consumer credentials it
                        -- was issued for; a personal access token is not.
                        if changed and self.oauth_token_secret then
                            self.oauth_token        = nil
                            self.oauth_token_secret = nil
                            self.v2_confirmed       = false
                        end
                        self:saveSettings()
                        UIManager:close(self.cred_dialog)
                        UIManager:show(InfoMessage:new{
                            text = _("Credentials saved."),
                            timeout = 2,
                        })
                    end,
                },
            },
        },
    }
    UIManager:show(self.cred_dialog)
    self.cred_dialog:onShowKeyboard()
end

local function unreadTagFilterLabel()
    local tag = session.unread_tag
    if tag == "" then
        return _("Unread tag filter (Off)")
    elseif session.unread_tag_mode == "show_only" then
        return T(_("Unread tag filter (Show only %1)"), tag)
    end
    return T(_("Unread tag filter (Hide %1)"), tag)
end

-- Settings as a native submenu: each row shows its current value, choices
-- open as radio lists, and every change is saved at once.
function Instapaper:getSettingsMenuItems()
    local function setValue(key, value)
        self[key] = value
        self:saveSettings()
    end

    -- A row labelled "Label: value" that opens its choices as a radio list.
    -- choices: { { text, value }, ... }
    local function choiceItem(label, key, default, choices, separator)
        local sub = {}
        for _, choice in ipairs(choices) do
            sub[#sub + 1] = {
                text = choice[1],
                radio = true,
                checked_func = function()
                    return (self[key] or default) == choice[2]
                end,
                callback = function()
                    setValue(key, choice[2])
                end,
            }
        end
        return {
            text_func = function()
                local current = self[key] or default
                for _, choice in ipairs(choices) do
                    if choice[2] == current then
                        return label .. ": " .. choice[1]
                    end
                end
                return label .. ": " .. tostring(current)
            end,
            sub_item_table = sub,
            separator = separator,
        }
    end

    local function isEpub()
        return self.output_format == "epub"
    end

    local limit_choices = {}
    for _, n in ipairs({ 10, 25, 50, 100, 200, 500 }) do
        limit_choices[#limit_choices + 1] = { tostring(n), n }
    end

    return {
        -- v2 lists are paged with "Load more", so the limit is v1 only.
        (function()
            local item = choiceItem(_("Article list limit (API v1)"),
                "article_limit", 50, limit_choices)
            item.enabled_func = function() return not self:usesV2() end
            return item
        end)(),
        {
            text_func = unreadTagFilterLabel,
            enabled_func = function() return self:usesV2() end,
            sub_item_table = {
                {
                    text = _("Hide a tag"),
                    keep_menu_open = true,
                    callback = function(touchmenu_instance)
                        self:chooseUnreadTag("hide", function(tag, mode)
                            self:setUnreadTagFilter(tag, mode)
                            touchmenu_instance:updateItems()
                        end)
                    end,
                },
                {
                    text = _("Show only a tag"),
                    keep_menu_open = true,
                    callback = function(touchmenu_instance)
                        self:chooseUnreadTag("show_only", function(tag, mode)
                            self:setUnreadTagFilter(tag, mode)
                            touchmenu_instance:updateItems()
                        end)
                    end,
                },
                {
                    text = _("Turn off"),
                    keep_menu_open = true,
                    callback = function(touchmenu_instance)
                        self:setUnreadTagFilter("", session.unread_tag_mode)
                        touchmenu_instance:updateItems()
                    end,
                },
            },
        },
        choiceItem(_("Output format"), "output_format", "html", {
            { "HTML", "html" },
            { "EPUB", "epub" },
        }),
        {
            text = _("Include images (EPUB)"),
            enabled_func = isEpub,
            checked_func = function() return self.include_images end,
            callback = function()
                setValue("include_images", not self.include_images)
            end,
        },
        {
            text = _("Designed cover (EPUB)"),
            enabled_func = isEpub,
            checked_func = function() return self.designed_cover end,
            callback = function()
                setValue("designed_cover", not self.designed_cover)
            end,
            separator = true,
        },
        choiceItem(_("After single download"), "after_download_action", "none", {
            { _("None"), "none" },
            { _("Archive only"), "archive" },
            { _("Archive + Mark read"), "read" },
        }),
        choiceItem(_("When finished"), "after_finish_action", "none", {
            { _("None"), "none" },
            { _("Archive"), "archive" },
            { _("Archive + Delete file"), "delete" },
        }),
        {
            text = _("Return to list from an article"),
            sub_item_table_func = ReaderReturn.getSettingsMenuItems,
            separator = true,
        },
        {
            text = _("Auto connect network"),
            checked_func = function() return self.auto_connect_network end,
            callback = function()
                setValue("auto_connect_network", not self.auto_connect_network)
            end,
        },
        {
            text_func = function()
                local folder = self.cache_folder
                if not folder or folder == "" then
                    return _("Cache folder: ") .. _("Default")
                end
                if #folder > 30 then
                    folder = "…" .. folder:sub(-29)
                end
                return _("Cache folder: ") .. folder
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self:showCacheFolderDialog(function(new_path)
                    if new_path ~= self.cache_folder then
                        setValue("cache_folder", new_path)
                    end
                    touchmenu_instance:updateItems()
                end, self.cache_folder)
            end,
        },
        {
            text_func = function()
                return _("API: ") .. (self:usesV2() and "v2" or "v1")
            end,
            sub_item_table = {
                {
                    text = "v2",
                    radio = true,
                    checked_func = function() return self:usesV2() end,
                    callback = function()
                        if not self:usesV2() then
                            -- Choosing v2 by hand re-arms the fallback check.
                            self.v2_confirmed = false
                            setValue("api_version", "v2")
                        end
                    end,
                },
                {
                    text = "v1",
                    radio = true,
                    enabled_func = function() return self:hasV1Credentials() end,
                    checked_func = function() return not self:usesV2() end,
                    callback = function()
                        setValue("api_version", "v1")
                    end,
                    help_text = _("API v1 needs an email and password login. An access token works with API v2 only."),
                },
            },
        },
    }
end

function Instapaper:showUnreadTagActions(on_select, on_refresh)
    local dialog
    local function choose(mode)
        UIManager:close(dialog)
        self:chooseUnreadTag(mode, on_select)
    end
    dialog = ButtonDialog:new{
        title = unreadTagFilterLabel(),
        buttons = {
            {
                { text = _("Hide a tag"), callback = function() choose("hide") end },
                { text = _("Show only a tag"), callback = function() choose("show_only") end },
            },
            {
                {
                    text = _("Turn off"),
                    enabled = session.unread_tag ~= "",
                    callback = function()
                        UIManager:close(dialog)
                        on_select("", session.unread_tag_mode)
                    end,
                },
                {
                    text = _("Refresh"),
                    callback = function()
                        UIManager:close(dialog)
                        on_refresh()
                    end,
                },
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
            },
        },
    }
    UIManager:show(dialog)
end

function Instapaper:setUnreadTagFilter(tag, mode)
    if tag == session.unread_tag and mode == session.unread_tag_mode then
        return
    end
    session.unread_tag = tag
    session.unread_tag_mode = mode
    self:saveSettings()
    if session.last_list and session.last_list.folder_id == "unread" then
        session.last_list = nil
    end
end

function Instapaper:chooseUnreadTag(mode, on_select)
    self:ensureOnlineAndLoggedIn(function()
        self:runDetached(_("Fetching tags..."), function(this)
            local ok, data, code, err = this:apiRequestV2("GET", "/tags")
            if not ok then
                return false, httpError(code, err)
            end
            if type(data) ~= "table" or type(data.tags) ~= "table" then
                return false, _("Failed to parse tag list.")
            end
            return true, data.tags
        end, function(ok, tags)
            if not ok then
                UIManager:show(InfoMessage:new{
                    text = T(_("Failed to fetch tags: %1"), tags),
                })
                return
            end
            self:showUnreadTagPicker(tags, mode, on_select)
        end)
    end)
end

function Instapaper:showUnreadTagPicker(tags, mode, on_select)
    local names = {}
    for _, tag in ipairs(tags) do
        if type(tag) == "table" and V2.str(tag.name) then
            names[#names + 1] = tag.name
        end
    end
    if #names == 0 then
        UIManager:show(InfoMessage:new{ text = _("No Instapaper tags found.") })
        return
    end
    table.sort(names, function(a, b) return a:lower() < b:lower() end)

    local picker
    local items = {}
    for _, name in ipairs(names) do
        items[#items + 1] = {
            text = name,
            callback = function()
                UIManager:close(picker)
                on_select(name, mode)
            end,
        }
    end
    picker = Menu:new{
        title = mode == "show_only" and _("Show only articles with this tag")
            or _("Hide articles with this tag"),
        item_table = items,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        close_callback = function() UIManager:close(picker) end,
    }
    UIManager:show(picker, "full")
end

function Instapaper:showCacheFolderDialog(return_callback, current_folder)
    local default_dir = DataStorage:getDataDir() .. "/instapaper"
    
    local cache_dialog
    cache_dialog = MultiInputDialog:new{
        title = _("Cache folder"),
        fields = {
            {
                text = current_folder or "",
                hint = current_folder and current_folder ~= "" and current_folder or default_dir,
            },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(cache_dialog)
                        if return_callback then
                            return_callback(current_folder)
                        end
                    end,
                },
                {
                    text = _("OK"),
                    is_enter_default = true,
                    callback = function()
                        local fields = cache_dialog:getFields()
                        local new_path = fields[1]
                        UIManager:close(cache_dialog)
                        
                        if new_path and new_path ~= "" then
                            -- Security check: prevent dangerous paths
                            if self:isDangerousPath(new_path) then
                                UIManager:show(InfoMessage:new{
                                    text = _("This path cannot be used as a cache folder for safety reasons.\n\nPlease choose a subfolder instead of a system directory."),
                                })
                                if return_callback then
                                    return_callback(current_folder)
                                end
                                return
                            end
                            
                            local attr = lfs.attributes(new_path)
                            if attr and attr.mode == "directory" then
                                if return_callback then
                                    return_callback(new_path)
                                end
                            else
                                UIManager:show(InfoMessage:new{
                                    text = _("The specified path does not exist."),
                                })
                                if return_callback then
                                    return_callback(current_folder)
                                end
                            end
                        else
                            if return_callback then
                                return_callback(nil)
                            end
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(cache_dialog)
    cache_dialog:onShowKeyboard()
end

function Instapaper:showLoginMethodDialog()
    local method_dialog
    method_dialog = ButtonDialog:new{
        title = _("Instapaper login")
            .. "\n\n" .. _("Access token: generate one at instapaper.com/developers/applications.")
            .. "\n" .. _("Email and password: needs the API credentials, and stops working for new logins on 30 September 2027."),
        buttons = {
            {
                {
                    text = _("Access token"),
                    callback = function()
                        UIManager:close(method_dialog)
                        NetworkMgr:runWhenOnline(function()
                            self:showTokenDialog()
                        end)
                    end,
                },
            },
            {
                {
                    text = _("Email and password"),
                    callback = function()
                        UIManager:close(method_dialog)
                        if not self:isConfigured() then
                            UIManager:show(InfoMessage:new{
                                text = _("Email and password login needs API credentials first.\nGet them at: instapaper.com/developers/applications"),
                            })
                            return
                        end
                        NetworkMgr:runWhenOnline(function()
                            self:showLoginDialog()
                        end)
                    end,
                },
            },
            {
                {
                    text = _("Cancel"),
                    callback = function()
                        UIManager:close(method_dialog)
                    end,
                },
            },
        },
    }
    UIManager:show(method_dialog)
end

function Instapaper:showTokenDialog()
    self.token_dialog = MultiInputDialog:new{
        title = _("Instapaper access token"),
        fields = {
            {
                text = "",
                hint = _("Access token"),
            },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(self.token_dialog)
                    end,
                },
                {
                    text = _("Login"),
                    is_enter_default = true,
                    callback = function()
                        local fields = self.token_dialog:getFields()
                        UIManager:close(self.token_dialog)
                        local token = util.trim(fields[1] or "")
                        if token ~= "" then
                            self:tokenLogin(token)
                        else
                            UIManager:show(InfoMessage:new{
                                text = _("Access token is required."),
                            })
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(self.token_dialog)
    self.token_dialog:onShowKeyboard()
end

function Instapaper:showLoginDialog()
    self.login_dialog = MultiInputDialog:new{
        title = _("Instapaper login"),
        fields = {
            {
                text = self.username or "",
                hint = _("Email or username"),
            },
            {
                text = "",
                hint = _("Password, if you have one"),
                text_type = "password",
            },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(self.login_dialog)
                    end,
                },
                {
                    text = _("Login"),
                    is_enter_default = true,
                    callback = function()
                        local fields = self.login_dialog:getFields()
                        UIManager:close(self.login_dialog)
                        if fields[1] and fields[1] ~= "" then
                            self:xauthLogin(fields[1], fields[2] or "")
                        else
                            UIManager:show(InfoMessage:new{
                                text = _("Username is required."),
                            })
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(self.login_dialog)
    self.login_dialog:onShowKeyboard()
end

--------------------------------------------------------------------
-- Auth
--------------------------------------------------------------------

function Instapaper:xauthLogin(username, password)
    UIManager:show(InfoMessage:new{
        text = _("Logging in..."),
        timeout = 1,
    })

    -- Temporarily clear tokens for xAuth (no token yet)
    local prev_t, prev_s = self.oauth_token, self.oauth_token_secret
    self.oauth_token, self.oauth_token_secret = nil, nil

    -- raw_response = true because xAuth returns qline, not JSON
    local ok, body, code = self:apiRequest("/api/1/oauth/access_token", {
        x_auth_username = username,
        x_auth_password = password,
        x_auth_mode     = "client_auth",
    }, true)

    if ok then
        local token  = body:match("oauth_token=([^&]+)")
        local secret = body:match("oauth_token_secret=([^&]+)")
        if token and secret then
            self.oauth_token        = token
            self.oauth_token_secret = secret
            self.username           = username
            self.v2_confirmed       = false
            self:saveSettings()
            UIManager:show(InfoMessage:new{
                text = _("Login successful!"),
                timeout = 2,
            })
            return
        end
    end

    -- Restore previous tokens on failure
    self.oauth_token, self.oauth_token_secret = prev_t, prev_s
    UIManager:show(InfoMessage:new{
        text = T(_("Login failed (HTTP %1)"), tostring(code)),
    })
end

-- Personal access token: checked against GET /me, which also gives the
-- username for the "Log out (name)" menu entry.
function Instapaper:tokenLogin(token)
    UIManager:show(InfoMessage:new{
        text = _("Logging in..."),
        timeout = 1,
    })

    local prev_t, prev_s, prev_c = self.oauth_token, self.oauth_token_secret, self.v2_confirmed
    self.oauth_token, self.oauth_token_secret = token, nil
    -- Not confirmed yet, but there is no v1 to fall back to without a secret.
    self.v2_confirmed = false

    local ok, data, code, err = self:apiRequestV2("GET", "/me")
    if ok then
        self.username = type(data) == "table" and V2.str(data.username) or nil
        self:saveSettings()
        UIManager:show(InfoMessage:new{
            text = _("Login successful!"),
            timeout = 2,
        })
        return
    end

    self.oauth_token, self.oauth_token_secret, self.v2_confirmed = prev_t, prev_s, prev_c
    UIManager:show(InfoMessage:new{
        text = T(_("Login failed (%1)"), httpError(code, err)),
    })
end

function Instapaper:logout()
    self.oauth_token        = nil
    self.oauth_token_secret = nil
    self.username           = nil
    self.v2_confirmed       = false
    -- Queued bookmark ids belong to the current Instapaper account.
    if self.settings then
        self.settings:saveSetting("pending_progress", {})
        self.settings:saveSetting("pending_finished", {})
        self.settings:saveSetting("pending_starred", {})
        self.settings:delSetting("bulk_folders")
        self.settings:delSetting("bulk_last_folder")
        self.settings:delSetting("last_list_folder")
    end
    session.last_list = nil
    session.finished = {}
    session.progress = {}
    self:saveSettings()
    UIManager:show(InfoMessage:new{
        text = _("Logged out."),
        timeout = 2,
    })
end

--------------------------------------------------------------------
-- Bookmarks
--------------------------------------------------------------------

-- v2 lists are paged: the first page is shown and "Load more" fetches the
-- next one. v1 has no offset, so it gets one page of article_limit instead.
local V2_LIST_PAGE_SIZE = 50
-- A refresh reloads everything loaded so far in one request, up to this.
local V2_LIST_MAX_PAGE_SIZE = 500
-- "Continue" offers the last list for this long after it was last used.
local LAST_LIST_TTL = 3600

function Instapaper:canFilterUnread(folder_id)
    return folder_id == "unread" and self:usesV2()
end

function Instapaper:unreadTagFilter(folder_id)
    if self:canFilterUnread(folder_id) and session.unread_tag ~= "" then
        return session.unread_tag, session.unread_tag_mode
    end
end

-- Skip pages containing only hidden articles while keeping server offsets.
function Instapaper:fetchArticlePage(folder_id, limit, offset, filter)
    offset = offset or 0
    local tag, tag_mode = self:unreadTagFilter(folder_id)
    if filter then
        tag = V2.str(filter.tag)
        tag_mode = filter.mode
    end
    local consumed = 0
    while true do
        local ok, bookmarks, count, total = self:apiListBookmarks(folder_id, limit, offset + consumed, tag, tag_mode)
        if not ok then
            return false, bookmarks
        end
        consumed = consumed + count
        local more = count > 0 and ((total and offset + consumed < total)
            or (not total and count >= limit))
        if not tag or #bookmarks > 0 or not more then
            return true, bookmarks, consumed, total, count
        end
    end
end

-- loading_text: shown instead of "Fetching articles..." while loading.
function Instapaper:fetchAndShowArticles(folder_id, folder_name, loading_text)
    local page_size = self:usesV2() and V2_LIST_PAGE_SIZE or (self.article_limit or 50)
    self:runDetached(loading_text or _("Fetching articles..."), function(this)
        return this:fetchArticlePage(folder_id, page_size)
    end, function(ok, bookmarks, page_count, total, last_page_count)
        if not ok then
            UIManager:show(InfoMessage:new{
                text = T(_("Failed to fetch articles: %1"), bookmarks),
            })
            return
        end

        if #bookmarks == 0 and not self:canFilterUnread(folder_id) then
            UIManager:show(InfoMessage:new{
                text = _("No articles found."),
            })
            return
        end

        self:showArticleMenu(bookmarks, folder_id, folder_name, {
            offset = page_count,
            total = total,
            page_size = page_size,
            last_page_count = last_page_count,
        })
    end)
end

-- The last list shown, if it was used within LAST_LIST_TTL (or at all, with
-- ignore_ttl). It lives in module memory, so a KOReader restart drops it.
function Instapaper:getLastList(ignore_ttl)
    local last = session.last_list
    if last and (ignore_ttl or os.time() - last.time <= LAST_LIST_TTL) then
        return last
    end
end

function Instapaper:getLastListLabel()
    local last = self:getLastList()
    if not last then
        return nil
    end
    local page = math.ceil(last.itemnumber / last.perpage)
    return T(_("Continue: %1 (page %2)"),
        folderTitle(last.folder_id, last.folder_name), tostring(page))
end

-- Reopen the last list where it was left, without an API call.
-- opts.ignore_ttl: also when older than an hour (back from an article).
-- opts.on_leave: run when the user closes the list (see showArticleMenu).
function Instapaper:continueLastList(opts)
    opts = opts or {}
    local last = self:getLastList(opts.ignore_ttl)
    if not last then
        return
    end

    -- Leave out articles finished since (archived by "When finished") and
    -- show the progress made on this device.
    local bookmarks = {}
    local removed = 0
    for _, bm in ipairs(last.bookmarks) do
        local id = tostring(bm.bookmark_id)
        if session.finished[id] and last.folder_id ~= "archive" then
            removed = removed + 1
        else
            if session.progress[id] then
                bm.progress = session.progress[id]
            end
            bookmarks[#bookmarks + 1] = bm
        end
    end

    -- Archived articles have left the server's list too: move the offset back
    -- so "Load more" does not skip any. Duplicates are dropped on load.
    local paging = last.paging
    if removed > 0 then
        paging.offset = math.max(0, paging.offset - removed)
        if paging.total then
            paging.total = math.max(0, paging.total - removed)
        end
    end

    if #bookmarks == 0 and not self:canFilterUnread(last.folder_id) then
        self:ensureOnlineAndLoggedIn(function()
            self:fetchAndShowArticles(last.folder_id, last.folder_name)
        end)
        return
    end
    self:showArticleMenu(bookmarks, last.folder_id, last.folder_name, paging,
        last.itemnumber, opts.on_leave)
end

-- From an article opened from a list (button, corner tap, end-of-article
-- dialog, Back key): show that list on top of the reader. Returns true when
-- a list was shown.
function Instapaper:returnToListFromArticle()
    if not self:getLastList(true) then
        UIManager:show(InfoMessage:new{
            text = _("No Instapaper list to go back to."),
            timeout = 2,
        })
        return false
    end
    -- The article is still open underneath, so CloseDocument has not run:
    -- record its progress and "When finished" now, for the list to show.
    self:captureCurrentReadingProgress()
    self:queueFinishedCurrentDocument()
    self:backgroundSync()
    self:continueLastList({
        ignore_ttl = true,
        -- Leaving the list must not drop back into the article: that would
        -- loop. Close it too and land in the file browser.
        on_leave = function()
            ReaderReturn.closeArticle(self)
        end,
    })
    return true
end

-- on_leave: run when the user closes the list (Back/close), not when an
-- article is picked from it.
function Instapaper:showArticleMenu(bookmarks, folder_id, folder_name, paging, itemnumber, on_leave)
    local menu_title = folderTitle(folder_id, folder_name)

    -- Saved for "Continue"; bookmarks and paging are shared with this menu,
    -- so "Load more" and refresh keep it up to date.
    local state = {
        folder_id = folder_id,
        folder_name = folder_name,
        bookmarks = bookmarks,
        paging = paging,
        itemnumber = itemnumber or 1,
        perpage = 1,
        time = os.time(),
    }
    session.last_list = state

    local saved = self.settings:readSetting("last_list_folder")
    if type(saved) ~= "table" or saved.value ~= folder_id then
        self.settings:saveSetting("last_list_folder", {
            value = folder_id,
            text = folder_name,
        })
        self.settings:flush()
    end

    local function hasMore()
        if not self:usesV2() then
            return false
        end
        if paging.total then
            return paging.last_page_count > 0 and paging.offset < paging.total
        end
        return paging.last_page_count >= paging.page_size
    end

    local function buildTitle()
        local title = "Instapaper - " .. menu_title
        if not self:unreadTagFilter(folder_id) and paging.total and paging.total > #bookmarks then
            title = title .. " (" .. #bookmarks .. "/" .. paging.total .. ")"
        end
        return title
    end

    local menu

    local function buildItems()
        local menu_items = {}
        if self:canFilterUnread(folder_id) and #bookmarks == 0 and not hasMore() then
            menu_items[1] = { text = _("No articles found."), dim = true, select_enabled = false }
        end
        for _, bm in ipairs(bookmarks) do
            local title = bm.title
            if not title or title == "" or type(title) ~= "string" then
                title = "Untitled"
            end

            local progress_str = nil
            if bm.progress and bm.progress > 0 then
                progress_str = string.format("%d%%", bm.progress * 100)
            end

            local item = {
                text = title,
                _bookmark = bm,
                callback = function()
                    NetworkMgr:runWhenOnline(function()
                        self:downloadAndOpenArticle(bm, menu)
                    end)
                end,
                hold_callback = function()
                    self:showArticleActions(bm, menu, folder_id)
                end,
                hold_keep_menu_open = true,
            }

            if progress_str then
                item.mandatory = progress_str
            end

            table.insert(menu_items, item)
        end

        if hasMore() then
            table.insert(menu_items, {
                text = _("Load more…"),
                bold = true,
                _load_more = true,
            })
        end
        return menu_items
    end

    local function firstItemOnPage()
        return math.max(1, ((menu.page or 1) - 1) * (menu.perpage or 1) + 1)
    end

    local function remember(n)
        state.itemnumber = n
        state.perpage = menu.perpage or 1
        state.time = os.time()
    end

    local function applyMore(ok, page, page_count, total, last_page_count)
        if not ok then
            UIManager:show(InfoMessage:new{
                text = T(_("Failed to fetch articles: %1"), page),
            })
            return
        end

        local seen = {}
        for _, bm in ipairs(bookmarks) do
            seen[tostring(bm.bookmark_id)] = true
        end
        local first_new = #bookmarks + 1
        for _, bm in ipairs(page) do
            if not seen[tostring(bm.bookmark_id)] then
                bookmarks[#bookmarks + 1] = bm
            end
        end
        paging.offset = paging.offset + page_count
        paging.total = total or paging.total
        paging.last_page_count = last_page_count
        -- Keep the reader on the first new article.
        menu:switchItemTable(buildTitle(), buildItems(), math.min(first_new, math.max(1, #bookmarks)))
        -- A whole-screen change through a partial refresh can leave half of
        -- the old page on e-ink; flash it clean.
        UIManager:setDirty(nil, "full")
        remember(firstItemOnPage())
    end

    local function loadMore()
        self:runDetached(_("Fetching articles..."), function(this)
            return this:fetchArticlePage(folder_id, paging.page_size, paging.offset)
        end, applyMore)
    end

    -- Reload what is loaded so far with the server's current data. New
    -- articles arrive at the top, so jump there when there are any; otherwise
    -- stay on the same page and say so. silent: the reload after Archive or
    -- Delete, which only has to stay put.
    local function applyRefresh(silent, reset_page, ok, page, page_count, total, last_page_count)
        if not ok then
            UIManager:show(InfoMessage:new{
                text = T(_("Failed to fetch articles: %1"), page),
            })
            return
        end

        local known = {}
        for _, bm in ipairs(bookmarks) do
            known[tostring(bm.bookmark_id)] = true
        end
        local new_count = 0
        for _, bm in ipairs(page) do
            if not known[tostring(bm.bookmark_id)] then
                new_count = new_count + 1
            end
        end

        -- Replace in place: state, buildItems and the closures share the table.
        for i = #bookmarks, 1, -1 do
            bookmarks[i] = nil
        end
        for i, bm in ipairs(page) do
            bookmarks[i] = bm
        end
        paging.offset = page_count
        paging.total = total
        paging.last_page_count = last_page_count

        local items = buildItems()
        local keep = math.min(firstItemOnPage(), math.max(#items, 1))
        if reset_page or (not silent and new_count > 0) then
            keep = 1
        end
        menu:switchItemTable(buildTitle(), items, keep)
        UIManager:setDirty(nil, "full")
        remember(firstItemOnPage())

        if not silent then
            UIManager:show(InfoMessage:new{
                text = new_count > 0
                    and T(N_("1 new article", "%1 new articles", new_count), new_count)
                    or _("No new articles."),
                timeout = 2,
            })
        end
    end

    local function refresh(silent)
        local limit = paging.page_size
        if self:usesV2() then
            limit = math.min(math.max(paging.offset, paging.page_size),
                V2_LIST_MAX_PAGE_SIZE)
        end
        self:runDetached(_("Fetching articles..."), function(this)
            return this:fetchArticlePage(folder_id, limit)
        end, function(...)
            applyRefresh(silent, false, ...)
        end)
    end

    local function applyTagFilter(tag, mode)
        if tag == session.unread_tag and mode == session.unread_tag_mode then
            return
        end
        NetworkMgr:runWhenOnline(function()
            self:runDetached(_("Fetching articles..."), function(this)
                return this:fetchArticlePage(folder_id, paging.page_size, 0, { tag = tag, mode = mode })
            end, function(ok, ...)
                if ok then
                    self:setUnreadTagFilter(tag, mode)
                    session.last_list = state
                end
                applyRefresh(true, true, ok, ...)
            end)
        end)
    end

    local function refreshFromHeader()
        NetworkMgr:runWhenOnline(function() refresh(false) end)
    end

    local can_filter = self:canFilterUnread(folder_id)
    menu = Menu:new{
        title = buildTitle(),
        item_table = buildItems(),
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        title_bar_left_icon = can_filter and "appbar.menu" or "cre.render.reload",
        onLeftButtonTap = function()
            if can_filter then
                self:showUnreadTagActions(applyTagFilter, refreshFromHeader)
            else
                refreshFromHeader()
            end
            return true
        end,
        close_callback = function()
            remember(firstItemOnPage())
            UIManager:close(menu)
            if on_leave and not menu._picked then
                on_leave()
            end
        end,
        -- Menu closes itself after any item's callback; "Load more" has to
        -- keep the list open, so it is handled here instead.
        onMenuSelect = function(menu_self, item)
            if item and item._load_more then
                NetworkMgr:runWhenOnline(loadMore)
                return true
            end
            -- An article was picked: the list stays up while it downloads,
            -- so a failed or cancelled download leaves the user in it.
            -- downloadAndOpenArticle closes it once the article opens.
            if item and type(item.callback) == "function" then
                item.callback()
                return true
            end
            return Menu.onMenuSelect(menu_self, item)
        end,
        onMenuHold = function(_, item)
            if item and type(item.hold_callback) == "function" then
                item.hold_callback()
            end
            return true
        end,
    }
    if can_filter and self.path then
        local icon_path = self.path .. "/icons/Filter Cog Icons.svg"
        local button = menu.title_bar and menu.title_bar.left_button
        if button and button.image and lfs.attributes(icon_path, "mode") == "file" then
            -- KOReader looks up named icons in its own icon directories.
            button.image:free()
            button.image.file = icon_path
            button:update()
        end
    end
    -- Archive/Delete from the long-press dialog reload the list through this.
    menu.refreshList = function()
        NetworkMgr:runWhenOnline(function() refresh(true) end)
    end

    if itemnumber and itemnumber > 1 then
        menu:switchItemTable(nil, menu.item_table, math.min(itemnumber, math.max(1, #menu.item_table)))
    end
    remember(firstItemOnPage())

    UIManager:show(menu, "full")
end

function Instapaper:buildArticleMetaTitle(bookmark)
    local title = bookmark.title
    if not title or title == "" then
        title = _("Untitled")
    end

    local lines = { title }

    -- Date
    if bookmark.time and bookmark.time > 0 then
        local date_str = os.date("%Y-%m-%d", bookmark.time)
        lines[#lines + 1] = _("Date: ") .. date_str
    end

    -- Word count / reading time
    if bookmark.word_count and bookmark.word_count > 0 then
        local wc = tostring(bookmark.word_count) .. " " .. _("words")
        local mins = math.ceil(bookmark.word_count / 200)
        wc = wc .. "  (~" .. tostring(mins) .. " min)"
        lines[#lines + 1] = wc
    end

    -- Reading progress
    if bookmark.progress and bookmark.progress > 0 then
        lines[#lines + 1] = _("Progress: ") .. string.format("%d%%", bookmark.progress * 100)
    end

    -- URL (truncated)
    if bookmark.url and bookmark.url ~= "" then
        local url = bookmark.url
        if #url > 60 then
            url = url:sub(1, 57) .. "..."
        end
        lines[#lines + 1] = url
    end

    return table.concat(lines, "\n")
end

function Instapaper:showArticleActions(bookmark, parent_menu, folder_id)
    local dialog_title = self:buildArticleMetaTitle(bookmark)

    local actions_dialog
    actions_dialog = ButtonDialog:new{
        title = dialog_title,
        buttons = {
            {
                {
                    text = _("Download"),
                    callback = function()
                        UIManager:close(actions_dialog)
                        NetworkMgr:runWhenOnline(function()
                            self:downloadArticleOnly(bookmark)
                        end)
                    end,
                },
                {
                    text = _("Open"),
                    callback = function()
                        UIManager:close(actions_dialog)
                        NetworkMgr:runWhenOnline(function()
                            self:downloadAndOpenArticle(bookmark, parent_menu)
                        end)
                    end,
                },
            },
            {
                {
                    text = _("Archive"),
                    callback = function()
                        UIManager:close(actions_dialog)
                        self:archiveBookmark(
                            bookmark.bookmark_id, parent_menu, folder_id)
                    end,
                },
                {
                    text = _("Star"),
                    callback = function()
                        UIManager:close(actions_dialog)
                        self:starBookmark(bookmark.bookmark_id)
                    end,
                },
            },
            {
                {
                    text = _("Delete"),
                    callback = function()
                        UIManager:close(actions_dialog)
                        self:deleteBookmark(
                            bookmark.bookmark_id, parent_menu, folder_id)
                    end,
                },
                {
                    text = _("Cancel"),
                    callback = function()
                        UIManager:close(actions_dialog)
                    end,
                },
            },
        },
    }
    UIManager:show(actions_dialog)
end

function Instapaper:getDownloadDir()
    local dir
    if self.cache_folder and self.cache_folder ~= "" then
        dir = self.cache_folder
    else
        dir = DataStorage:getDataDir() .. "/instapaper"
    end
    lfs.mkdir(dir)
    return dir
end

function Instapaper:buildFilepath(bookmark)
    local InstapaperEpub = require("instapaper_epub")
    return InstapaperEpub.buildFilePath(self:getDownloadDir(), bookmark, "html")
end

function Instapaper:injectTitleIfMissing(html, bookmark)
    local title = bookmark.title
    if not title or title == "" then
        return html
    end
    -- Only inject if no h1/h2/h3 found near the top of the document
    local head = html:sub(1, 2000):lower()
    if head:find("<h1") or head:find("<h2") or head:find("<h3") then
        return html
    end
    local escaped = title:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")
    -- <h1>, not a smaller heading: the EPUB builder turns heading levels into
    -- chapters, and the article title has to sit at the top of that hierarchy.
    local inject = "<h1>" .. escaped .. "</h1>\n"
    -- Insert after <body> tag if present, otherwise prepend
    local result, n = html:gsub("(<body[^>]*>)", "%1\n" .. inject, 1)
    if n == 0 then
        result = inject .. html
    end
    return result
end

-- Write KOReader's own metadata sidecar (custom_metadata.lua) for a downloaded
-- article so that the title, author/origin and description show up in the file
-- manager and "Book information" dialog.
--
-- This is needed because crengine only reads <title> from plain HTML; it does
-- not extract author/description from HTML <meta> tags (EPUB gets these from the
-- OPF instead). custom_props override whatever the engine extracts.
function Instapaper:writeBookMetadata(filepath, bookmark, html)
    if not filepath then return end

    local InstapaperEpub = require("instapaper_epub")
    local title = bookmark.title
    if title == "" then title = nil end

    -- Byline (when the article markup happens to carry one) above the source
    -- site, matching how crengine reports several dc:creator entries in EPUBs.
    local site = InstapaperEpub.deriveSiteName(bookmark.url)
    local author = html and InstapaperEpub.extractAuthor(html) or nil
    local authors
    if author and site then
        authors = author .. "\n" .. site
    else
        authors = author or site
    end

    local description = bookmark.description
    if description == "" then description = nil end
    if not description and html then
        description = InstapaperEpub.buildExcerpt(html)
    end

    if not (title or authors or description) then return end

    local props = {}
    if title       then props.title       = title       end
    if authors     then props.authors     = authors     end
    if description then props.description  = description end

    -- Wrapped in pcall: writing metadata is best-effort. If a future KOReader
    -- release changes the DocSettings custom-metadata API, we must not let that
    -- break the article download itself -- worst case, metadata is just skipped.
    local ok, err = pcall(function()
        local DocSettings = require("docsettings")
        local doc_settings = DocSettings.openSettingsFile()
        -- doc_props: a backup of the "original" metadata, used as a fast fallback
        -- for display before the document has ever been opened.
        doc_settings:saveSetting("doc_props", {
            title = title, authors = authors, description = description,
        })
        -- custom_props: overrides that always win over engine-extracted metadata.
        doc_settings:saveSetting("custom_props", props)
        return doc_settings:flushCustomMetadata(filepath)
    end)
    if not ok then
        logger.warn("Instapaper: could not write metadata sidecar for", filepath, err)
    end
end

function Instapaper:fetchArticleHtml(bookmark)
    local html, err = self:apiGetArticleHtml(bookmark)
    if not html then
        return nil, err
    end
    html = self:injectTitleIfMissing(html, bookmark)
    return html, nil
end

-- Settings → After download: archive, or archive and mark as read.
function Instapaper:runAfterDownloadAction(bookmark)
    local action = self.after_download_action
    if action ~= "archive" and action ~= "read" then
        return
    end
    self:apiBookmarkAction("archive", bookmark.bookmark_id)
    if action == "read" then
        self:apiSetProgress(bookmark.bookmark_id, 1.0, os.time())
    end
end

function Instapaper:saveArticleHtml(bookmark, html)
    local filepath = self:buildFilepath(bookmark)
    local f = io.open(filepath, "w")
    if not f then
        return nil
    end
    f:write(html)
    f:close()
    return filepath
end

-- Save article in the configured output format (html or epub).
-- Returns filepath on success, nil on failure.
function Instapaper:saveArticle(bookmark, html)
    local fmt = self.output_format or "html"
    local filepath
    local is_html = true
    if fmt == "epub" then
        local InstapaperEpub = require("instapaper_epub")
        local err
        filepath, err = InstapaperEpub.createEpub(
            bookmark, html, self:getDownloadDir(), self.include_images,
            self.designed_cover)
        if filepath then
            is_html = false
        else
            logger.warn("Instapaper: EPUB creation failed, falling back to HTML", err)
            filepath = self:saveArticleHtml(bookmark, html)
        end
    else
        filepath = self:saveArticleHtml(bookmark, html)
    end
    -- Record the Instapaper bookmark id for both HTML and EPUB downloads so
    -- reader-side progress can be associated with the correct remote article.
    if filepath then
        self:writeInstapaperDocumentIdentity(filepath, bookmark)
    end

    -- EPUB carries its metadata in the OPF (read natively by crengine), so we
    -- only need the KOReader metadata sidecar for HTML output.
    if is_html then
        self:writeBookMetadata(filepath, bookmark, html)
    end
    return filepath
end

-- Fetch, save (EPUB building included) and the after-download action, all in
-- a forked child: only files are written there, which the parent reads fresh.
-- on_done(filepath) runs on the UI thread; failures are reported here.
function Instapaper:downloadArticleDetached(bookmark, on_done)
    self:runDetached(_("Downloading article..."), function(this)
        local html, err = this:fetchArticleHtml(bookmark)
        if not html then
            return nil, T(_("Download failed: %1"), tostring(err))
        end
        local filepath = this:saveArticle(bookmark, html)
        if not filepath then
            return nil, _("Could not save article file.")
        end
        this:runAfterDownloadAction(bookmark)
        return filepath
    end, function(filepath, err)
        if not filepath then
            UIManager:show(InfoMessage:new{ text = err or _("Could not save article file.") })
            return
        end
        on_done(filepath)
    end)
end

-- Download only (no open), keeps caller menu open
function Instapaper:downloadArticleOnly(bookmark)
    self:downloadArticleDetached(bookmark, function()
        local short_title = (bookmark.title or "article"):sub(1, 40)
        UIManager:show(InfoMessage:new{
            text = T(_("Saved: %1"), short_title),
            timeout = 2,
        })
    end)
end

-- list_menu: the article list it was picked from, closed once the article
-- opens. That is moving on to the article, not leaving the list for good.
function Instapaper:downloadAndOpenArticle(bookmark, list_menu)
    self:downloadArticleDetached(bookmark, function(filepath)
        if list_menu and type(list_menu.close_callback) == "function" then
            list_menu._picked = true
            list_menu.close_callback()
        end
        self:openDownloadedArticle(filepath)
    end)
end

function Instapaper:openDownloadedArticle(filepath)
    -- Open in KOReader; marked so the reader offers a way back to the list.
    ReaderReturn.markArticle(filepath)
    local ReaderUI = require("apps/reader/readerui")
    ReaderUI:showReader(filepath)
end

--------------------------------------------------------------------
-- Downloads folder
--------------------------------------------------------------------

function Instapaper:clearDownloadsCache()
    local dir = self:getDownloadDir()
    local ConfirmBox = require("ui/widget/confirmbox")

    -- Security check: if using custom folder, disable cache wipe
    local using_custom = self.cache_folder and self.cache_folder ~= ""
    if using_custom then
        UIManager:show(InfoMessage:new{
            text = _("Cache clearing is disabled when using a custom cache folder for safety reasons.\n\nTo clear the cache, please manually delete Instapaper files from your custom folder."),
        })
        return
    end

    -- Additional safety check for dangerous paths
    if self:isDangerousPath(dir) then
        UIManager:show(InfoMessage:new{
            text = _("Cannot clear cache: the cache folder path appears to be a system directory.\n\nPlease check your cache folder settings."),
        })
        return
    end

    UIManager:show(ConfirmBox:new{
        text = _("Delete Instapaper files (.html, .epub, .sdr, .tmp) from the downloads folder?"),
        ok_text = _("Delete"),
        ok_callback = function()
            self:_doClearDownloadsCache(dir)
        end,
    })
end

function Instapaper:_doClearDownloadsCache(dir)
    -- Only delete files created by Instapaper plugin
    local function isInstapaperFile(filename)
        local lower = filename:lower()
        -- Match .html, .epub files, .sdr folders, and .tmp files from failed EPUB creation
        return lower:match("%.html$") or lower:match("%.epub$") or lower:match("%.sdr$") or lower:match("%.tmp$")
    end

    local function removeInstapaperFiles(path)
        local attr = lfs.attributes(path)
        if not attr then return 0 end
        
        local removed = 0
        if attr.mode == "directory" then
            -- Recursively remove files in .sdr folders
            for entry in lfs.dir(path) do
                if entry ~= "." and entry ~= ".." then
                    removed = removed + removeInstapaperFiles(path .. "/" .. entry)
                end
            end
            -- Try to remove the directory if it's a .sdr folder and now empty
            if path:match("%.sdr$") then
                lfs.rmdir(path)
            end
        else
            -- Only remove if it's an Instapaper file
            if isInstapaperFile(path) then
                os.remove(path)
                removed = 1
            end
        end
        return removed
    end

    local count = 0
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." then
            local full_path = dir .. "/" .. entry
            count = count + removeInstapaperFiles(full_path)
        end
    end
    
    UIManager:show(InfoMessage:new{
        text = T(_("Deleted %1 Instapaper file(s) from downloads folder."), count),
        timeout = 3,
    })
end

function Instapaper:isDangerousPath(path)
    if not path or path == "" then
        return false
    end
    
    -- Normalize path
    local normalized = path:gsub("//+", "/"):gsub("/$", "")
    
    -- Dangerous paths that should never be used as cache folder
    local dangerous_paths = {
        "/",
        "/mnt",
        "/mnt/onboard",
        "/mnt/sd",
        "/mnt/us",
        "/mnt/us/documents",
        "/sdcard",
        "/storage",
        "/system",
        "/data",
        "/etc",
        "/bin",
        "/usr",
        "/lib",
        "/home",
        "/root"
    }
    
    for _, dangerous in ipairs(dangerous_paths) do
        if normalized == dangerous then
            return true
        end
    end
    
    return false
end

function Instapaper:openDownloadsFolder()
    local dir = self:getDownloadDir()
    local FileManager = require("apps/filemanager/filemanager")
    if FileManager.instance then
        FileManager.instance:reinit(dir)
    else
        FileManager:showFiles(dir)
    end
end

--------------------------------------------------------------------
-- Custom folders
--------------------------------------------------------------------

-- Returns a list of {text, value} for user-created folders, or nil on error.
function Instapaper:fetchUserFolders()
    local folders, err = self:apiListFolders()
    if not folders then
        logger.warn("Instapaper: failed to fetch folders", err)
    end
    return folders
end

function Instapaper:fetchAndShowUserFolders()
    self:runDetached(_("Fetching folders..."), function(this)
        return this:fetchUserFolders()
    end, function(folders)
        self:showUserFolders(folders)
    end)
end

function Instapaper:showUserFolders(folders)
    if not folders then
        UIManager:show(InfoMessage:new{
            text = _("Failed to fetch folders."),
        })
        return
    end
    if #folders == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No custom folders found."),
        })
        return
    end

    local folder_menu
    local menu_items = {}
    for _, folder in ipairs(folders) do
        local f = folder
        table.insert(menu_items, {
            text = f.text,
            callback = function()
                UIManager:close(folder_menu)
                NetworkMgr:runWhenOnline(function()
                    self:fetchAndShowArticles(f.value, f.text)
                end)
            end,
        })
    end

    folder_menu = Menu:new{
        title = _("Instapaper - Custom folders"),
        item_table = menu_items,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        close_callback = function()
            UIManager:close(folder_menu)
        end,
    }
    UIManager:show(folder_menu, "full")
end

--------------------------------------------------------------------
-- Bulk download
--------------------------------------------------------------------

function Instapaper:showBulkDownloadDialog()
    local builtin_folders = {
        { text = _("Unread"),  value = "unread"  },
        { text = _("Starred"), value = "starred" },
        { text = _("Archive"), value = "archive" },
    }

    -- The dialog opens without an API call: the last used folder is
    -- remembered, and custom folders are fetched only when the Folder row is
    -- tapped, so folders added in the meantime show up.
    local selected_folder = self.settings:readSetting("bulk_last_folder")
    if type(selected_folder) ~= "table" or not selected_folder.value then
        selected_folder = builtin_folders[1]
    end

    local function fetchFolderChoices(on_choices)
        local function deliver(user_folders)
            if user_folders then
                self.settings:saveSetting("bulk_folders", user_folders)
                self.settings:flush()
            else
                -- Offline, failed or cancelled: fall back to the last list we got.
                user_folders = self.settings:readSetting("bulk_folders") or {}
            end
            local choices = {}
            for _, f in ipairs(builtin_folders) do choices[#choices + 1] = f end
            for _, f in ipairs(user_folders) do choices[#choices + 1] = f end
            on_choices(choices)
        end
        self:runDetached(_("Fetching folders..."), function(this)
            return this:fetchUserFolders()
        end, deliver, function() deliver(nil) end)
    end

    -- State for the dialog. Archive and delete exclude each other, so they
    -- are one choice here; the two stored flags stay as they were.
    local days_limit = 0   -- 0 = no limit
    local after_action = "none"
    if self.settings:readSetting("bulk_archive_after") then
        after_action = "archive"
    elseif self.settings:readSetting("bulk_delete_after") then
        after_action = "delete"
    end

    local after_choices = {
        { text = _("None"),                   value = "none"    },
        { text = _("Archive"),                value = "archive" },
        { text = _("Delete from Instapaper"), value = "delete"  },
    }

    local function daysLabel()
        if days_limit == 0 then
            return _("All time")
        else
            return T(_("Last %1 days"), tostring(days_limit))
        end
    end

    local function afterLabel()
        for _, c in ipairs(after_choices) do
            if c.value == after_action then
                return c.text
            end
        end
    end

    local bulk_dialog
    local rebuildDialog

    -- One choice per row; picking one returns to the bulk dialog.
    local function showPicker(title, choices, current, on_pick)
        UIManager:close(bulk_dialog)
        local picker
        local buttons = {}
        for i, c in ipairs(choices) do
            buttons[#buttons + 1] = { {
                text = (i == current and "✓ " or "") .. c.text,
                callback = function()
                    UIManager:close(picker)
                    on_pick(i)
                    rebuildDialog()
                end,
            } }
        end
        buttons[#buttons + 1] = { {
            text = _("Back"),
            callback = function()
                UIManager:close(picker)
                rebuildDialog()
            end,
        } }
        picker = ButtonDialog:new{ title = title, buttons = buttons }
        UIManager:show(picker)
    end

    rebuildDialog = function()
        if bulk_dialog then
            UIManager:close(bulk_dialog)
        end
        bulk_dialog = ButtonDialog:new{
            title = _("Bulk download"),
            buttons = {
                {
                    {
                        text = _("Folder: ") .. selected_folder.text,
                        callback = function()
                            UIManager:close(bulk_dialog)
                            fetchFolderChoices(function(folder_choices)
                                local current
                                for i, c in ipairs(folder_choices) do
                                    if c.value == selected_folder.value then current = i end
                                end
                                showPicker(_("Folder"), folder_choices, current,
                                    function(i) selected_folder = folder_choices[i] end)
                            end)
                        end,
                    },
                },
                {
                    {
                        text = _("Period: ") .. daysLabel(),
                        callback = function()
                            UIManager:close(bulk_dialog)
                            local spin = SpinWidget:new{
                                title_text = _("Days limit (0 = all)"),
                                value = days_limit,
                                value_min = 0,
                                value_max = 365,
                                value_step = 1,
                                ok_text = _("Set"),
                                callback = function(spin_widget)
                                    days_limit = spin_widget.value
                                    rebuildDialog()
                                end,
                                cancel_callback = function()
                                    rebuildDialog()
                                end,
                            }
                            UIManager:show(spin)
                        end,
                    },
                },
                {
                    {
                        text = _("After download: ") .. afterLabel(),
                        callback = function()
                            local current
                            for i, c in ipairs(after_choices) do
                                if c.value == after_action then current = i end
                            end
                            showPicker(_("After download"), after_choices, current,
                                function(i) after_action = after_choices[i].value end)
                        end,
                    },
                },
                {
                    {
                        text = _("Cancel"),
                        callback = function()
                            UIManager:close(bulk_dialog)
                        end,
                    },
                    {
                        text = _("Start download"),
                        callback = function()
                            UIManager:close(bulk_dialog)
                            local archive_after = after_action == "archive"
                            local delete_after  = after_action == "delete"
                            -- Save preferences
                            self.settings:saveSetting("bulk_archive_after", archive_after)
                            self.settings:saveSetting("bulk_delete_after",  delete_after)
                            self.settings:saveSetting("bulk_last_folder", {
                                text = selected_folder.text,
                                value = selected_folder.value,
                            })
                            self.settings:flush()
                            self:runBulkDownload(selected_folder.value, days_limit, archive_after, delete_after)
                        end,
                    },
                },
            },
        }
        UIManager:show(bulk_dialog)
    end

    rebuildDialog()
end

-- Shorten a title for the one-line progress message (UTF-8 safe).
local function shortenForProgress(title)
    if not title or title == "" or type(title) ~= "string" then
        return _("Untitled")
    end
    local chars = util.splitToChars(title)
    if #chars <= 48 then
        return title
    end
    return table.concat(chars, "", 1, 45) .. "…"
end

function Instapaper:runBulkDownload(folder_id, days_limit, archive_after, delete_after)
    local Trapper = require("ui/trapper")
    -- The whole run happens inside a Trapper coroutine so that Trapper:info()
    -- can repaint between articles and let the user abort; without it the
    -- download loop blocks the UI event loop and the device looks frozen.
    Trapper:wrap(function()
        Trapper:info(_("Fetching article list..."))

        -- v1 caps a list at 500 articles. v2 has no cap, so page through the
        -- whole list, 500 at a time.
        local page_size = 500
        local cutoff = (days_limit and days_limit > 0)
            and (os.time() - days_limit * 86400) or nil
        local bookmarks = {}
        local offset = 0
        while true do
            local ok, page, page_count = self:apiListBookmarks(folder_id, page_size, offset)
            if not ok then
                Trapper:clear()
                UIManager:show(InfoMessage:new{
                    text = T(_("Failed to fetch articles: %1"), page),
                })
                return
            end
            for _, item in ipairs(page) do
                -- Apply days filter (client-side)
                if not cutoff or (item.time and item.time >= cutoff) then
                    table.insert(bookmarks, item)
                end
            end
            if not self:usesV2() or page_count < page_size then
                break
            end
            offset = offset + page_count
            if not Trapper:info(T(_("Fetching article list... (%1)"), tostring(offset))) then
                Trapper:clear()
                return
            end
        end

        if #bookmarks == 0 then
            Trapper:clear()
            UIManager:show(InfoMessage:new{
                text = _("No articles match the selected filters."),
            })
            return
        end

        -- Download sequentially, reporting progress between articles.
        -- setPausedText writes to Trapper's singleton state, so the exit below
        -- must reset() (not just clear()) or this text leaks into every other
        -- Trapper user for the rest of the session.
        Trapper:setPausedText(_("Bulk download paused."), _("Abort"), _("Continue"))
        local total      = #bookmarks
        local downloaded = 0
        local failed     = 0
        local aborted    = false
        local started_at = os.time()

        for i, bm in ipairs(bookmarks) do
            -- Estimate remaining time from the articles done so far.
            local eta = ""
            if i > 1 then
                local per_article = (os.time() - started_at) / (i - 1)
                local minutes_left = math.ceil(per_article * (total - i + 1) / 60)
                if minutes_left > 0 then
                    eta = "\n" .. T(_("about %1 min left"), tostring(minutes_left))
                end
            end
            -- Returns false when the user dismisses the message and confirms Abort.
            local go_on = Trapper:info(T(_("Downloading %1 / %2\n%3%4"),
                tostring(i), tostring(total), shortenForProgress(bm.title), eta))
            if not go_on then
                aborted = true
                break
            end

            local html, err = self:fetchArticleHtml(bm)
            if html then
                local saved = self:saveArticle(bm, html)
                if saved then
                    downloaded = downloaded + 1
                    -- Archive or delete after successful download
                    if archive_after then
                        self:apiBookmarkAction("archive", bm.bookmark_id)
                    elseif delete_after then
                        self:apiBookmarkAction("delete", bm.bookmark_id)
                    end
                else
                    failed = failed + 1
                end
            else
                logger.warn("Instapaper bulk: failed to download", bm.bookmark_id, err)
                failed = failed + 1
            end
        end

        Trapper:reset()

        local msg
        if aborted then
            msg = T(_("Bulk download aborted.\nDownloaded: %1  Failed: %2  Left: %3"),
                tostring(downloaded), tostring(failed),
                tostring(total - downloaded - failed))
        else
            msg = T(_("Bulk download complete.\nDownloaded: %1  Failed: %2"),
                tostring(downloaded), tostring(failed))
        end
        UIManager:show(InfoMessage:new{
            text = msg,
        })
    end)
end

--------------------------------------------------------------------
-- Bookmark actions
--------------------------------------------------------------------

function Instapaper:archiveBookmark(bookmark_id, parent_menu, folder_id)
    self:runDetached(_("Archiving..."), function(this)
        return this:apiBookmarkAction("archive", bookmark_id)
    end, function(ok, err)
        UIManager:show(InfoMessage:new{
            text = ok and _("Archived.") or T(_("Failed: %1"), err or ""),
            timeout = 2,
        })
        if ok and parent_menu then
            if parent_menu.refreshList then
                parent_menu.refreshList()
            else
                UIManager:close(parent_menu)
                self:fetchAndShowArticles(folder_id)
            end
        end
    end)
end

function Instapaper:deleteBookmark(bookmark_id, parent_menu, folder_id)
    self:runDetached(_("Deleting..."), function(this)
        return this:apiBookmarkAction("delete", bookmark_id)
    end, function(ok, err)
        UIManager:show(InfoMessage:new{
            text = ok and _("Deleted.") or T(_("Failed: %1"), err or ""),
            timeout = 2,
        })
        if ok and parent_menu then
            if parent_menu.refreshList then
                parent_menu.refreshList()
            else
                UIManager:close(parent_menu)
                self:fetchAndShowArticles(folder_id)
            end
        end
    end)
end

function Instapaper:starBookmark(bookmark_id)
    self:runDetached(_("Starring..."), function(this)
        return this:apiBookmarkAction("star", bookmark_id)
    end, function(ok, err)
        UIManager:show(InfoMessage:new{
            text = ok and _("Starred.") or T(_("Failed: %1"), err or ""),
            timeout = 2,
        })
    end)
end

--------------------------------------------------------------------
-- Stars waiting for a connection
--------------------------------------------------------------------

-- Keyed by bookmark_id, account-scoped like pending_finished. Sent by
-- backgroundSync before the archive queue.

function Instapaper:getPendingStarred()
    local pending = self.settings and self.settings:readSetting("pending_starred")
    return type(pending) == "table" and pending or {}
end

function Instapaper:savePendingStarred(pending)
    if not self.settings then
        return
    end
    self.settings:saveSetting("pending_starred", pending or {})
    self.settings:flush()
end

function Instapaper:queueStar(bookmark_id)
    local pending = self:getPendingStarred()
    pending[bookmark_id] = pending[bookmark_id] or { attempts = 0 }
    self:savePendingStarred(pending)
end

-- Takes what went through off the queue; a star that keeps failing is dropped.
function Instapaper:applyStarResults(starred, failed)
    if #(starred or {}) + #(failed or {}) == 0 then
        return
    end
    local pending = self:getPendingStarred()
    for _, bookmark_id in ipairs(starred or {}) do
        pending[tostring(bookmark_id)] = nil
    end
    for _, bookmark_id in ipairs(failed or {}) do
        local item = pending[tostring(bookmark_id)]
        if type(item) == "table" then
            item.attempts = (tonumber(item.attempts) or 0) + 1
            if item.attempts >= STAR_MAX_ATTEMPTS then
                pending[tostring(bookmark_id)] = nil
            end
        end
    end
    self:savePendingStarred(pending)
end

-- The old way, for when fork is unavailable (see syncInForeground).
function Instapaper:drainStarQueue()
    if not self:isLoggedIn() or not hasNetwork() then
        return
    end
    local starred, failed = {}, {}
    for bookmark_id in pairs(self:getPendingStarred()) do
        local call_ok, ok, err = pcall(self.apiBookmarkAction, self, "star", bookmark_id)
        if not (call_ok and ok) then
            logger.warn("Instapaper: queued star failed", bookmark_id, tostring(err or ok))
            failed[#failed + 1] = bookmark_id
            break
        end
        starred[#starred + 1] = bookmark_id
    end
    self:applyStarResults(starred, failed)
end

-- Star from the end-of-article dialog. Offline, ask whether to turn Wi-Fi on
-- now or star once the device is next online; a request that fails is queued
-- too. on_done(state) gets "starred" or "queued".
function Instapaper:starFromReader(bookmark_id, on_done)
    local Notification = require("ui/widget/notification")
    local function queue()
        self:queueStar(bookmark_id)
        UIManager:show(Notification:new{
            text = _("The article will be starred when the device is online."),
        })
        on_done("queued")
    end
    local function starNow()
        self:runDetached(_("Starring..."), function(this)
            return this:apiBookmarkAction("star", bookmark_id)
        end, function(ok, err)
            if ok then
                UIManager:show(Notification:new{ text = _("Starred.") })
                on_done("starred")
            else
                logger.warn("Instapaper: star failed, queued", bookmark_id, tostring(err))
                queue()
            end
        end)
    end

    if hasNetwork() then
        starNow()
        return
    end
    local MultiConfirmBox = require("ui/widget/multiconfirmbox")
    UIManager:show(MultiConfirmBox:new{
        text = _("Wi-Fi is off.\nTurn it on and star the article now, or star it when the device is next online?"),
        choice1_text = _("Turn on Wi-Fi"),
        choice1_callback = function()
            NetworkMgr:turnOnWifiAndWaitForConnection(starNow)
        end,
        choice2_text = _("When online"),
        choice2_callback = queue,
    })
end

--------------------------------------------------------------------
-- Pending pool for offline link saving
--------------------------------------------------------------------

function Instapaper:loadPendingPool()
    self.pending_pool = LuaSettings:open(
        DataStorage:getSettingsDir() .. "/instapaper_pending.lua")
end

function Instapaper:getPendingUrls()
    if not self.pending_pool then
        self:loadPendingPool()
    end
    return self.pending_pool:readSetting("pending_urls") or {}
end

function Instapaper:savePendingUrls(urls)
    if not self.pending_pool then
        self:loadPendingPool()
    end
    self.pending_pool:saveSetting("pending_urls", urls)
    self.pending_pool:flush()
end

function Instapaper:addToPendingPool(url, title)
    local pending = self:getPendingUrls()
    table.insert(pending, {
        url = url,
        title = title or url,
        added_at = os.time(),
    })
    self:savePendingUrls(pending)
end

function Instapaper:countPending()
    return #self:getPendingUrls()
end

function Instapaper:drainPendingQueue(opts)
    opts = opts or {}
    if self._draining then return end
    if not self:isLoggedIn() then return end
    
    local pending = self:getPendingUrls()
    if #pending == 0 or not hasNetwork() then return end

    local background = isBackground()
    self._draining = true
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        local success_count = 0
        local fail_count = 0
        local remaining = {}
        local stopped_for_network = false
        local last_err
        
        for i, item in ipairs(pending) do
            if stopped_for_network then
                table.insert(remaining, item)
            else
                -- Background drains stay quiet; an explicit drain reports progress.
                if not opts.silent then
                    Trapper:info(T(_("Sending pending URL %1 / %2"),
                        tostring(i), tostring(#pending)))
                end
                -- Trapper:info yields, so the rest of the loop can run after
                -- backgroundSync returned: mark each request on its own.
                local ok
                if background then
                    inBackground(function()
                        ok = self:addBookmark(item.url, item.title)
                    end)
                else
                    ok = self:addBookmark(item.url, item.title)
                end
                if ok then
                    success_count = success_count + 1
                else
                    fail_count = fail_count + 1
                    if background or not hasNetwork() then
                        stopped_for_network = true
                        table.insert(remaining, item)
                    else
                        table.insert(remaining, item)
                        last_err = "Failed to add bookmark"
                    end
                end
            end
        end
        
        self:savePendingUrls(remaining)
        self._draining = false
        Trapper:clear()

        if opts.silent then return end
        if success_count == 0 and fail_count == 0 then return end
        
        local parts = {}
        if success_count > 0 then
            table.insert(parts, T(_("Sent %1 pending URL(s) to Instapaper."), success_count))
        end
        if fail_count > 0 then
            table.insert(parts, T(_("Failed: %1"), fail_count))
            if last_err then
                table.insert(parts, "(" .. last_err .. ")")
            end
        end
        if #remaining > 0 then
            table.insert(parts, T(_("%1 still pending."), #remaining))
        end
        
        local Notification = require("ui/widget/notification")
        UIManager:show(Notification:new{ text = table.concat(parts, " ") })
    end)
end

function Instapaper:processPendingPool()
    if not self:isLoggedIn() then
        UIManager:show(InfoMessage:new{
            text = _("Please log in first."),
        })
        return
    end
    
    local pending = self:getPendingUrls()
    if #pending == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No pending URLs."),
            timeout = 2,
        })
        return
    end
    
    NetworkMgr:runWhenOnline(function()
        self:drainPendingQueue({ silent = false })
    end)
end

--------------------------------------------------------------------
-- Add bookmark API
--------------------------------------------------------------------

function Instapaper:addBookmark(url, title, description)
    if not url or url == "" then
        return false
    end
    
    local params = { url = url }
    -- The link popup passes the URL as the title. Leave it out instead, so
    -- Instapaper looks the real title up (and, on v2, does not overwrite the
    -- title of a bookmark the account already has).
    if title and title ~= "" and title ~= url then
        params.title = title
    end
    if description and description ~= "" then
        params.description = description
    end

    local ok, err = self:apiAddBookmark(params)

    if ok then
        logger.info("Instapaper: bookmark added", url)
        return true
    else
        logger.warn("Instapaper: failed to add bookmark", url, err)
        return false
    end
end

function Instapaper:addBookmarkFromLink(url, title)
    if not self:isLoggedIn() then
        UIManager:show(InfoMessage:new{
            text = _("Please configure and log in to Instapaper first."),
            timeout = 2,
        })
        return
    end
    
    -- Into the pool first, so the link survives a failed or never-made
    -- connection; the background sync sends it without blocking the reader
    -- and reports the result.
    self:addToPendingPool(url, title)
    if hasNetwork() then
        local Notification = require("ui/widget/notification")
        UIManager:show(Notification:new{ text = _("Sending to Instapaper…") })
        self:backgroundSync({ pending = true, silent = false })
    elseif self.auto_connect_network then
        NetworkMgr:runWhenOnline(function()
            self:backgroundSync({ pending = true, silent = false })
        end)
    else
        UIManager:show(InfoMessage:new{
            text = _("Added to pending pool."),
            timeout = 2,
        })
    end
end

--------------------------------------------------------------------
-- Link popup button
--------------------------------------------------------------------

function Instapaper:registerLinkPopupButton()
    if not self.ui or not self.ui.link then
        return
    end
    
    local Blitbuffer = require("ffi/blitbuffer")
    
    self.ui.link:addToExternalLinkDialog("45_add_to_instapaper", function(external_dialog, link_url)
        return {
            text = _("Add to Instapaper"),
            background = Blitbuffer.COLOR_WHITE,
            callback = function()
                UIManager:close(external_dialog.external_link_dialog)
                local target_url = link_url
                if type(target_url) ~= "string" or not target_url:match("^https?://") then
                    UIManager:show(InfoMessage:new{
                        text = _("Invalid URL."),
                        timeout = 2,
                    })
                    return
                end
                self:addBookmarkFromLink(target_url, target_url)
            end,
            show_in_dialog_func = function()
                return type(link_url) == "string" and link_url:match("^https?://") ~= nil
            end,
        }
    end)
end

return Instapaper
