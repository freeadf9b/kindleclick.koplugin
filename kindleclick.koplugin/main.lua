--[[--
Kindle Click / Bluetooth control for KOReader on Kindle.

This plugin never opens or grabs input devices. Kindle's native input pipeline
handles Click; the plugin only adds PageUp/PageDown mappings missing on
KOReader's touch-only Kindle models.
--]]

local Device = require("device")
if not Device:isKindle() then
    return { disabled = true }
end

local Bluetooth = require("kindleclick_bluetooth")
local Backend = require("kindleclick_backend")
local Platform = require("kindleclick_platform")
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local Icons = require("kindleclick_icons")
local ZenOS = require("kindleclick_zenos")
local InfoMessage = require("ui/widget/infomessage")
local Log = require("kindleclick_log")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("kindleclick_gettext")

local IDLE_REFRESH_INTERVAL = 30 -- only while the menu/footer is already being drawn
local SLEEP_GAP_SECONDS = 600 -- a longer gap means the device was suspended
local WAKE_STATUS_DELAY = 15
-- Talking to btfd right after a deep wake blocks the UI for up to ten seconds:
-- the native stack is still initialising, every property read falls back to a
-- two-second lipc-get-prop timeout. Read once the stack has settled instead.
local WAKE_RECOVERY_DELAY = 3
local WAKE_ENABLE_DELAY = 45
-- Read-only checks after a failed recovery: the native stack often returns by
-- itself, but only after several minutes. No further Bluetooth commands are
-- sent during this window.
local PASSIVE_WATCH_GAPS = { 60, 120, 180, 240, 300, 300, 300, 300 }
local KEY_PAGEUP = 104
local KEY_PAGEDOWN = 109

-- Directory this plugin was loaded from, used to find fonts/kindleclick-icons.kfont.
local plugin_dir = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$")

-- Version is read from _meta.lua so the menu label and the plugin metadata
-- can never drift apart.
local function read_plugin_version()
    if not plugin_dir then return nil end
    local file = io.open(plugin_dir .. "/_meta.lua", "r")
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    return text and text:match('version%s*=%s*"([^"]+)"')
end

local function yes() return true end

local KindleClick = WidgetContainer:extend{
    name = "kindleclick",
    is_doc_only = false,
}

-- Amazon's input_manager has already applied its own orientation swap. Prevent
-- KOReader from swapping the pass-through events a second time. The fd only
-- exists once KOReader has opened the device, so hotplug re-applies this.
function KindleClick:_ignoreRotationForPassthrough()
    local passthrough = Bluetooth.getPassThroughDevice()
    if not passthrough or not passthrough.path then return end
    local Input = require("device/input")
    local fd = Input.opened_devices and Input.opened_devices[passthrough.path]
    if not fd then return end
    local input = Device.input
    if not input then return end
    input.rotation_ignored_fds = input.rotation_ignored_fds or {}
    input.rotation_ignored_fds[fd] = true
end

-- Touch-only Kindles do not map PageUp/PageDown by default. Add only those two
-- mappings; do not open devices, grab EVIOCGRAB, or enable keyboard text input.
function KindleClick:_installInputSupport()
    local input = Device.input
    if not input then return end
    input.event_map = input.event_map or {}
    if input.event_map[KEY_PAGEUP] == nil then
        input.event_map[KEY_PAGEUP] = "LPgBack"
    end
    if input.event_map[KEY_PAGEDOWN] == nil then
        input.event_map[KEY_PAGEDOWN] = "LPgFwd"
    end
    -- Only the "device has keys" flag is set; keyboard text input stays off.
    if not Device:hasKeys() then Device.hasKeys = yes end

    self:_ignoreRotationForPassthrough()

    -- A book may already be open when plugins initialize, so refresh its key
    -- registrations now. Books opened later inherit Device.hasKeys themselves.
    for _, name in ipairs({ "paging", "rolling" }) do
        local module = self.ui[name]
        if module and module.registerKeyEvents then
            module:registerKeyEvents()
        end
    end
end

function KindleClick:init()
    self.state = {
        enabled = false,
        device_name = nil,
        native_click = false,
        known = false,
    }
    self._checks = {}
    self._last_refresh = os.time()
    self._refresh_pending = false
    self._wake_recovery_running = false
    self._passive_watch = false
    self.show_in_footer = G_reader_settings:nilOrTrue("kindleclick_show_in_footer")
    self.auto_connect = G_reader_settings:nilOrTrue("kindleclick_auto_connect")
    self.version = read_plugin_version()
    local icon_font_state = Icons.ensureFont(plugin_dir)

    self._status_content_func = function()
        -- Activity-driven refresh: no timer runs while the reader is idle.
        self:_requestStatusRefresh()
        return self:_statusText()
    end

    self:_installInputSupport()
    self.ui.menu:registerToMainMenu(self)
    ZenOS.attach(self)
    self:onDispatcherRegisterActions()
    self:_addFooterSymbol()

    UIManager:nextTick(function()
        if self._closed then return end
        self:_refreshStatus(true)
        if self.auto_connect and not Bluetooth.isKindleClick(self.state.device_name) then
            self:_connectClick(false)
        end
        if icon_font_state == "needs_restart" then
            self:_showMessage(
                _("The bundled icon font is installed. Restart KOReader to use it."), 8)
        end
    end)
end

-- ZenOS broadcasts this when it finishes loading after our plugin.
function KindleClick:onZenOSReady()
    ZenOS.attach(self)
    return true
end

function KindleClick:onDispatcherRegisterActions()
    Dispatcher:registerAction("kindleclick_toggle_bluetooth", {
        category = "none",
        event = "KindleClickToggleBluetooth",
        title = _("Kindle Click: Toggle Bluetooth"),
        device = true,
    })
    Dispatcher:registerAction("kindleclick_connect", {
        category = "none",
        event = "KindleClickConnect",
        title = _("Kindle Click: Connect"),
        device = true,
    })
end

function KindleClick:onKindleClickToggleBluetooth()
    self:onToggleBluetooth()
    return true
end

function KindleClick:onKindleClickConnect()
    self:_connectClick(true)
    return true
end

function KindleClick:_statusText()
    -- "?" means the state could not be read; never show a confident OFF icon.
    if not self.state.known then return "?" end
    local icon_state = "off"
    if self.state.enabled then
        icon_state = Bluetooth.isKindleClick(self.state.device_name) and "click" or "on"
    end
    return Icons.getGlyph(icon_state)
end

function KindleClick:_updateFooter()
    -- Bookends listens to the same event even when KOReader's own bar is hidden.
    UIManager:broadcastEvent(Event:new("RefreshAdditionalContent"))
    -- KOReader's own footer has no handler for that event: it only repaints
    -- through UpdateFooter, so without this the icon keeps the state from the
    -- last page turn and appears to be mapped to the wrong symbol.
    local footer = self.ui.view and self.ui.view.footer
    if footer and footer.onUpdateFooter and footer.view and footer.view.footer_visible then
        -- Repaint only the footer strip. full_repaint=true would dirty the whole
        -- ReaderUI stack and force a full-screen refresh on every state change.
        footer:onUpdateFooter(true, false)
    end
end

function KindleClick:_addFooterSymbol()
    if not self.show_in_footer or self._footer_added then return end
    local footer = self.ui.view and self.ui.view.footer
    if not footer then return end
    footer:addAdditionalFooterContent(self._status_content_func)
    self._footer_added = true
    self:_updateFooter()
    self:_logIconFace()
end

-- Record which font actually serves the connected-state codepoint for the
-- footer's own face. This distinguishes a missing glyph from a shadowing
-- fallback without needing to guess from a screenshot.
function KindleClick:_logIconFace()
    if self._icon_face_logged then return end
    pcall(function()
        local footer = self.ui.view and self.ui.view.footer
        if not footer or not footer.settings then return end
        local Font = require("ui/font")
        local settings = footer.settings
        local face = Font:getFace(settings.text_font_face,
            settings.text_font_size or 14, settings.text_font_face_index)
        if not face then return end
        local target = Icons.CUSTOM.click
        local parts = {
            string.format("footer_face=%s@%s", tostring(face.realname), tostring(face.orig_size)),
            Icons.describeRuntimeFallback(),
        }
        local base_has = face.ftsize and face.ftsize:hasGlyph(target)
        parts[#parts + 1] = "base_glyph=" .. (base_has and "yes" or "no")
        if not base_has and face.getFallbackFont then
            for i = 1, 15 do
                local fb = face.getFallbackFont(i)
                if not fb then break end
                local has = fb.ftsize and fb.ftsize:hasGlyph(target)
                parts[#parts + 1] = string.format("fb%d=%s%s",
                    i, tostring(fb.realname), has and " +glyph" or "")
                if has then break end
            end
        end
        self._icon_face_logged = true
        Log.write("icons", table.concat(parts, " | "))
    end)
end

function KindleClick:_removeFooterSymbol()
    if not self._footer_added then return end
    local footer = self.ui.view and self.ui.view.footer
    if footer then
        footer:removeAdditionalFooterContent(self._status_content_func)
    end
    self._footer_added = false
    -- During teardown the reader modules are already half gone; repainting the
    -- footer there raises "attempt to index field 'document' (a nil value)".
    if self._closed then return end
    self:_updateFooter()
    UIManager:broadcastEvent(Event:new("UpdateFooter", true))
end

function KindleClick:_refreshStatus(force, skip_wake_recovery)
    if self._closed or self._sleeping then return end
    self._refresh_pending = false

    local was_enabled = self.state.known and self.state.enabled
    local gap = os.time() - (self._last_refresh or 0)

    local status = Backend.getStatus()
    local changed = not self.state.known
        or self.state.enabled ~= status.enabled
        or self.state.device_name ~= status.device_name

    self.state.enabled = status.enabled
    self.state.device_name = status.device_name
    self.state.native_click = status.native_click
    self.state.known = status.known
    self._last_refresh = os.time()

    if changed then
        -- Log transitions only. A wake can flip between "unknown" and a real
        -- state several times in a few seconds, and repeating the same line
        -- makes the log hard to read. Wireless state remains in diagnostics.
        local key = string.format("%s|%s|%s", tostring(status.known),
            tostring(status.enabled), tostring(status.device_name))
        if key ~= self._last_status_key or gap >= 5 then
            self._last_status_key = key
            Log.write("status", string.format("enabled=%s device=%s known=%s gap=%ss",
                tostring(status.enabled), tostring(status.device_name),
                tostring(status.known), tostring(gap)))
        end
        self:_updateFooter()
        ZenOS.refresh()
        if self._connect_notice_pending and Bluetooth.isKindleClick(status.device_name) then
            self._connect_notice_pending = false
            self:_showMessage(_("Kindle Click connected"), 3)
        end
    end
    if Bluetooth.isKindleClick(status.device_name) then
        self:_cancelChecks()
    end

    -- A long gap means the device was suspended. If Bluetooth was on before
    -- and reads as off now, the controller did not come back by itself; the
    -- Resume event is not guaranteed when the system, not KOReader, suspended.
    if was_enabled and status.known and not status.enabled and gap >= SLEEP_GAP_SECONDS
        and self.auto_connect and not self._wake_recovery_running and not skip_wake_recovery then
        Log.write("wake", "long idle gap (" .. gap .. "s), Bluetooth came back off")
        self:_startWakeRecovery("gap")
    end
end

function KindleClick:_cancelWakeRecovery()
    if not self._wake_recovery_running then return end
    self._wake_recovery_running = false
    self._wake_started = nil
    Log.write("wake", "recovery cancelled")
end

function KindleClick:_cancelUserOverrides()
    -- A pending post-resume check must not override an explicit user action.
    self._wake_seq = (self._wake_seq or 0) + 1
    self:_cancelWakeRecovery()
    self:_stopPassiveWatch()
end

-- Give the native stack a moment to finish waking up, then ask once. The
-- backend confirms the request and reports back here; it never retries.
function KindleClick:_wakeRecoveryAttempt()
    if self._closed then
        self._wake_recovery_running = false
        return
    end
    Log.write("wake", "attempt: " .. Bluetooth.quickDescribe())
    self:_refreshStatus(true)
    if self.state.enabled then
        self._wake_recovery_running = false
        Log.write("wake", "Bluetooth is back on")
        if not Bluetooth.isKindleClick(self.state.device_name) then
            self:_connectClick(false)
        end
        return
    end
    self:_setEnabled(true, true)
end

function KindleClick:_startWakeRecovery(reason)
    if self._closed then return end
    -- A stuck request must not block recovery forever.
    if self._wake_recovery_running
        and os.time() - (self._wake_started or 0) < 120 then
        return
    end
    self._wake_recovery_running = true
    self._wake_started = os.time()
    self._rebuild_prompted = false
    -- After a resume, give the native stack an extra settle window: every
    -- request sent while it is still initialising is accepted and ignored, and
    -- the stack then needs much longer to come up by itself.
    local delay = WAKE_RECOVERY_DELAY
    if reason == "resume" then delay = WAKE_ENABLE_DELAY end
    Log.write("wake", "recovery scheduled (" .. reason .. " in " .. delay .. "s): "
        .. Bluetooth.quickDescribe())
    UIManager:scheduleIn(delay, function()
        if not self._closed and self._wake_recovery_running then
            self:_wakeRecoveryAttempt()
        end
    end)
end

-- Called by _setEnabled once a wake-triggered power request has finished.
-- Recovery is one attempt only: repeated requests can delay the native stack's
-- own start-up, so after a failure the plugin only watches read-only.
function KindleClick:_noteWakeRecoveryResult(ok)
    if not self._wake_recovery_running then return end
    self._wake_recovery_running = false
    if ok then
        Log.write("wake", "Bluetooth is back on")
        return
    end
    Log.write("wake", "one enable not confirmed: " .. Bluetooth.quickDescribe())
    local refcount = Bluetooth.wmtRefcount()
    Log.write("wake", "WMT refcount after failed enable: " .. tostring(refcount))
    if refcount == 0 and not self._rebuild_prompted then
        -- The daemons are alive but nobody holds /dev/stpbt, so another enable
        -- cannot reach the controller. Offer the transport rebuild instead of
        -- silently waiting for a cold boot.
        self._rebuild_prompted = true
        Log.write("wake", "offering transport rebuild (refcnt=0)")
        self:_startPassiveWatch("wake failed")
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new{
            text = _("The Bluetooth transport appears disconnected (WMT reference count is 0); waiting may not help.\n"
                .. "Rebuilding stops and restarts Bluetooth services and takes about 40–60 seconds. Wi-Fi may briefly disconnect.\n"
                .. "Rebuild it now?"),
            ok_text = _("Rebuild"),
            cancel_text = _("Later"),
            ok_callback = function()
                if not self._closed then self:_rebuildTransport() end
            end,
        })
        return
    end
    self:_showMessage(
        _("Bluetooth is still starting. The plugin will not retry automatically; it will keep watching and you can toggle it later."), 6)
    self:_startPassiveWatch("wake failed")
end

-- The native stack can come back on its own several minutes after a failed
-- wake (the framework appears to retry on its own schedule). Keep looking
-- without sending any more Bluetooth commands, and update the UI if it does
-- come back.
function KindleClick:_startPassiveWatch(reason)
    if self._closed or self._passive_watch then return end
    self._passive_watch = true
    Log.write("watch", "passive watch started (" .. reason .. "): " .. Bluetooth.quickDescribe())
    local index = 0

    local function check()
        if self._closed or not self._passive_watch then return end
        self:_refreshStatus(true)
        if self.state.enabled then
            self._passive_watch = false
            Log.write("watch", "Bluetooth returned during passive watch")
            if not Bluetooth.isKindleClick(self.state.device_name) then
                self:_connectClick(false)
            end
            return
        end
        index = index + 1
        local gap = PASSIVE_WATCH_GAPS[index]
        if not gap then
            self._passive_watch = false
            Log.write("watch", "passive watch ended, Bluetooth still off")
            return
        end
        UIManager:scheduleIn(gap, check)
    end

    UIManager:scheduleIn(PASSIVE_WATCH_GAPS[1], check)
end

function KindleClick:_stopPassiveWatch()
    if not self._passive_watch then return end
    self._passive_watch = false
    Log.write("watch", "passive watch cancelled")
end

function KindleClick:_requestStatusRefresh()
    if self._closed or self._refresh_pending or self._sleeping then return end
    if os.time() - self._last_refresh < IDLE_REFRESH_INTERVAL then return end
    self._refresh_pending = true
    UIManager:nextTick(function()
        -- A forced refresh may already have consumed this queued request.
        if self._closed or not self._refresh_pending then return end
        self:_refreshStatus(false)
    end)
end

function KindleClick:_cancelChecks()
    for _, callback in ipairs(self._checks) do
        UIManager:unschedule(callback)
    end
    self._checks = {}
end

function KindleClick:_scheduleCheck(delay)
    local callback
    callback = function()
        for i, item in ipairs(self._checks) do
            if item == callback then
                table.remove(self._checks, i)
                break
            end
        end
        if not self._closed then self:_refreshStatus(true) end
    end
    table.insert(self._checks, callback)
    UIManager:scheduleIn(delay, callback)
end

-- A bounded connection window: most Click reconnects finish within a few
-- seconds, but the native stack can take much longer after a wake, so keep
-- checking for 40 seconds before reporting a failure.
function KindleClick:_scheduleConnectionChecks()
    self:_cancelChecks()
    for _, delay in ipairs({ 2, 5, 10, 20, 30, 40 }) do
        self:_scheduleCheck(delay)
    end
end

function KindleClick:_showMessage(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout or 3 })
end

-- Self-update ---------------------------------------------------------------

function KindleClick:_checkUpdates()
    if self._checking_updates then
        self:_showMessage(_("Checking for updates..."), 3)
        return
    end
    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isOnline() then
        self:_showMessage(_("There is no network connection. Connect to Wi-Fi before checking for updates."), 5)
        return
    end

    local Update = require("kindleclick_update")
    self._checking_updates = true
    self:_showMessage(_("Checking for updates..."), 30)
    -- The HTTP fetches are blocking (LuaSocket), so let the message paint first.
    UIManager:nextTick(function()
        Update.check(self.version, function(ok, remote, err)
        self._checking_updates = false
        if self._closed then return end
        if not ok then
            Log.write("update", "check failed: " .. tostring(err))
            self:_showMessage(_("Update check failed: ") .. tostring(err), 5)
            return
        end
        Log.write("update", string.format("check: local=%s remote=%s",
            tostring(self.version), tostring(remote)))
        if not Update.isNewer(remote, self.version) then
            self:_showMessage(_("Already up to date (v") .. tostring(self.version) .. ")", 4)
            return
        end
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new{
            text = string.format(
                _("Version v%s is available (current version: v%s).\nDownload and install it now? Restart KOReader after the update."),
                tostring(remote), tostring(self.version)),
            ok_text = _("Update"),
            cancel_text = _("Later"),
            ok_callback = function() self:_installUpdate(remote) end,
        })
    end)
    end)
end

function KindleClick:_installUpdate(remote)
    if self._installing_update then return end
    local Update = require("kindleclick_update")
    self._installing_update = true
    self:_showMessage(_("Downloading the update. Keep the network connected..."), 60)
    UIManager:nextTick(function()
    Update.install(plugin_dir, function(ok, failed)
        self._installing_update = false
        if self._closed then return end
        if not ok then
            Log.write("update", "install failed at " .. tostring(failed))
            self:_showMessage(_("Update failed (") .. tostring(failed or "") .. _("). Check the network and try again."), 6)
            return
        end
        Log.write("update", "installed v" .. tostring(remote))
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new{
            text = string.format(_("Updated to v%s.\nRestart KOReader to apply the update."), tostring(remote)),
            ok_text = _("Restart now"),
            cancel_text = _("Later"),
            ok_callback = function() UIManager:quit(85) end,
        })
    end, remote)
    end)
end


function KindleClick:_setEnabled(enabled, quiet, on_complete)
    self:_cancelChecks()
    self._power_request = (self._power_request or 0) + 1
    local request = self._power_request
    if not quiet then
        self:_showMessage(enabled and _("Turning Bluetooth on...") or _("Turning Bluetooth off..."), 2)
    end

    Backend.setEnabled(enabled, function(ok, err)
        if self._closed or request ~= self._power_request then return end
        self:_refreshStatus(true)
        if on_complete then on_complete() end
        if ok and enabled then
            local device = Backend.findPairedKindleClick()
            if device then
                Backend.connect(device, function()
                    if not self._closed then self:_refreshStatus(true) end
                end)
            end
            self:_scheduleConnectionChecks()
        end

        self:_noteWakeRecoveryResult(ok and enabled)
        if not ok and enabled and not self._wake_recovery_running then
            self:_startPassiveWatch("enable failed")
        end

        if not quiet then
            local message
            if not ok then
                message = enabled and _("Failed to turn Bluetooth on") or _("Failed to turn Bluetooth off")
                if err then message = message .. "\n" .. err end
            else
                message = enabled and _("Bluetooth is on. Connecting to Kindle Click...")
                                    or  _("Bluetooth is off")
            end
            self:_showMessage(message, ok and 3 or 5)
        end
    end)
    return true
end

function KindleClick:_connectClick(manual)
    if manual then self:_cancelUserOverrides() end
    self:_refreshStatus(true)
    if Bluetooth.isKindleClick(self.state.device_name) then
        if manual then self:_showMessage(_("Kindle Click connected"), 2) end
        return true
    end

    if not self.state.known then
        -- Unreadable state: never toggle blindly; a manual tap may still ask
        -- for an enable, an automatic one just schedules the wake recovery.
        if manual then return self:_setEnabled(true, false) end
        self:_startWakeRecovery("status unknown")
        return false
    end

    if not self.state.enabled then
        return self:_setEnabled(true, not manual)
    end

    local device = Backend.findPairedKindleClick()
    if not device then
        if manual then
            self:_showMessage(_("No paired Kindle Click found. Pair it in the Kindle system settings first."), 5)
        end
        self:_scheduleConnectionChecks()
        return false
    end

    self._connect_notice_pending = true
    Backend.connect(device, function(ok, err)
        if self._closed then return end
        self:_refreshStatus(true)
        if ok or Bluetooth.isKindleClick(self.state.device_name) then return end
        -- The first native Connect request is sometimes ignored; a single
        -- delayed retry is enough and avoids a request loop.
        if self.state.enabled and not self._connect_retry_pending then
            self._connect_retry_pending = true
            Log.write("connect", "not connected yet, retrying once in 10 s")
            UIManager:scheduleIn(10, function()
                self._connect_retry_pending = false
                if self._closed or not self.state.enabled then return end
                if Bluetooth.isKindleClick(self.state.device_name) then return end
                Backend.connect(device, function(ok2, err2)
                    if self._closed then return end
                    self:_refreshStatus(true)
                    if manual and not ok2
                        and not Bluetooth.isKindleClick(self.state.device_name) then
                        self._connect_notice_pending = false
                        self:_showMessage(err2 or _("Failed to connect to Kindle Click"), 4)
                    end
                end)
            end)
            return
        end
        if manual and err then
            self._connect_notice_pending = false
            self:_showMessage(err, 4)
        end
    end)
    self:_scheduleConnectionChecks()
    if manual then self:_showMessage(_("Connecting to Kindle Click... If it takes too long, press a button on the Click."), 3) end
    return true
end

function KindleClick:onToggleBluetooth(on_complete)
    self:_cancelUserOverrides()
    self:_refreshStatus(true)
    if not self.state.known then
        self:_showMessage(_("Cannot read Bluetooth status. Check the diagnostics first."), 5)
        if on_complete then on_complete() end
        return
    end
    self:_setEnabled(not self.state.enabled, false, on_complete)
end

function KindleClick:_connectedDeviceText()
    self:_requestStatusRefresh()
    if not self.state.known then return _("Connected device: Bluetooth status unknown") end
    if not self.state.enabled then return _("Connected device: Bluetooth is off") end
    return _("Connected device: ") .. (self.state.device_name or _("None"))
end

function KindleClick:_showDiagnostics()
    local Diagnostics = require("kindleclick_diagnostics")
    local TextViewer = require("ui/widget/textviewer")
    local text = Diagnostics.collect()
    UIManager:show(TextViewer:new{
        title = _("Kindle Click Diagnostics"),
        text = text,
        text_type = "code",
        justified = false,
    })
end

function KindleClick:_rebuildTransportPrompt()
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = _("This stops acsbtfd, btmanagerd, and wmt_service, then starts them in reverse order to reinitialize the Bluetooth transport.\n"
            .. "Wi-Fi may briefly disconnect. If wmt does not start, the device may need to be restarted.\n"
            .. "Use only when Bluetooth cannot be enabled."),
        ok_text = _("Continue"),
        ok_callback = function() self:_rebuildTransport() end,
    })
end

function KindleClick:_rebuildTransport()
    if self._transport_rebuild_running then
        self:_showMessage(_("The transport is already being rebuilt. Please wait."), 3)
        return
    end
    self._transport_rebuild_running = true
    self:_cancelUserOverrides()
    self:_stopPassiveWatch()
    self._power_request = (self._power_request or 0) + 1
    local request = self._power_request
    self:_showMessage(_("Rebuilding the Bluetooth transport (about 40–60 seconds)..."), 3)
    Backend.rebuildTransport(function(ok, err)
        if self._closed or request ~= self._power_request then return end
        self._transport_rebuild_running = false
        self:_refreshStatus(true)
        if ok then
            self:_showMessage(_("Bluetooth is back on. Connecting to Kindle Click..."), 4)
            local device = Backend.findPairedKindleClick()
            if device then
                Backend.connect(device, function()
                    if not self._closed then self:_refreshStatus(true) end
                end)
            end
            self:_scheduleConnectionChecks()
            return
        end
        if err == "superseded" or err == "timed out" then err = nil end
        self:_showMessage((err or _("The Bluetooth transport is still unavailable"))
            .. "\n" .. _("Restart the device, or let it sleep for at least one minute and try again."), 8)
        self:_startPassiveWatch("transport rebuild failed")
    end)
end

-- Compact menu used by the ZenOS home widget (tap on the status line).
function KindleClick:_showQuickMenu()
    local ButtonDialog = require("ui/widget/buttondialog")
    local dialog
    local function close_and(fn)
        return function()
            UIManager:close(dialog)
            fn()
        end
    end
    local toggle_text = _("Toggle Bluetooth")
    if self.state and self.state.known then
        toggle_text = self.state.enabled and _("Turn Bluetooth off") or _("Turn Bluetooth on")
    end
    local buttons = {
        { { text = toggle_text, callback = close_and(function() self:onToggleBluetooth() end) } },
        { { text = _("Connect Kindle Click"), callback = close_and(function() self:_connectClick(true) end) } },
    }
    if Platform.canRebuildTransport() then
        table.insert(buttons, { {
            text = _("Rebuild Bluetooth transport (experimental)..."),
            callback = close_and(function() self:_rebuildTransportPrompt() end),
        } })
    end
    table.insert(buttons, { {
        text = string.format(_("Check for updates (v%s)"), self.version or "?"),
        callback = close_and(function() self:_checkUpdates() end),
    } })
    table.insert(buttons, { { text = _("Diagnostics"), callback = close_and(function() self:_showDiagnostics() end) } })
    table.insert(buttons, { { text = _("Cancel"), callback = function() UIManager:close(dialog) end } })
    dialog = ButtonDialog:new{ buttons = buttons }
    UIManager:show(dialog)
end

function KindleClick:addToMainMenu(menu_items)
    menu_items.kindleclick = {
        text_func = function()
            self:_requestStatusRefresh()
            if not self.state.known then
                return _("Kindle Click (Bluetooth status unknown)")
            end
            if Bluetooth.isKindleClick(self.state.device_name) then
                return _("Kindle Click (connected)")
            elseif self.state.enabled then
                return _("Kindle Click (Bluetooth on)")
            end
            return _("Kindle Click (Bluetooth off)")
        end,
        -- Settings → Network → Kindle Click, next to the other network entries.
        sorting_hint = "network",
        -- No checked_func on the category entry: a checkmark would show a stale
        -- value until the async status refresh lands, and it hits the eye again
        -- every time the menu is opened. The text above already carries the state.
        -- Long-press the parent entry for a one-touch switch.
        hold_callback = function(touchmenu)
            self:onToggleBluetooth(function()
                if touchmenu then touchmenu:updateItems() end
            end)
        end,
        sub_item_table_func = function()
            self:_refreshStatus(true)
            local items = {
                {
                    -- Text instead of a checkbox: the checkmark was drawn from a
                    -- cached state and could stay ticked after the toggle, and it
                    -- was refreshed asynchronously after the tap.
                    text_func = function()
                        if not self.state.known then
                            return _("Bluetooth") .. " · " .. _("Status unknown")
                        end
                        if self.state.enabled then
                            return _("Turn Bluetooth off")
                        end
                        return _("Turn Bluetooth on")
                    end,
                    callback = function(touchmenu)
                        self:onToggleBluetooth(function()
                            if touchmenu then touchmenu:updateItems() end
                        end)
                    end,
                },
                {
                    text_func = function() return self:_connectedDeviceText() end,
                    enabled = false,
                    separator = true,
                },
                {
                    text = _("Connect Kindle Click"),
                    keep_menu_open = true,
                    callback = function() self:_connectClick(true) end,
                },
                {
                    text = _("Refresh connection status"),
                    keep_menu_open = true,
                    callback = function(touchmenu)
                        self:_refreshStatus(true)
                        if touchmenu then touchmenu:updateItems() end
                    end,
                    separator = true,
                },
                {
                    text = _("Connect automatically when KOReader starts"),
                    checked_func = function() return self.auto_connect end,
                    callback = function()
                        self.auto_connect = not self.auto_connect
                        G_reader_settings:flipNilOrTrue("kindleclick_auto_connect")
                    end,
                },
                {
                    text = _("Status icons (three states)"),
                    sub_item_table_func = function() return Icons.getMenu(self) end,
                },
                {
                    text = _("Show three-state icon in the status bar (including Bookends)"),
                    checked_func = function() return self.show_in_footer end,
                    callback = function()
                        self.show_in_footer = not self.show_in_footer
                        G_reader_settings:flipNilOrTrue("kindleclick_show_in_footer")
                        if self.show_in_footer then
                            self:_addFooterSymbol()
                        else
                            self:_removeFooterSymbol()
                        end
                    end,
                    separator = true,
                },
                {
                    text = _("Diagnostics"),
                    keep_menu_open = true,
                    callback = function() self:_showDiagnostics() end,
                    separator = true,
                },
                {
                    text_func = function()
                        if self.version then
                            return _("Check for updates") .. " (v" .. self.version .. ")"
                        end
                        return _("Check for updates")
                    end,
                    keep_menu_open = true,
                    callback = function() self:_checkUpdates() end,
                    separator = true,
                },
            }
            -- The rebuild path depends on upstart jobs and /dev/stpbt; hide it on
            -- models/firmware that do not expose them instead of failing halfway.
            if Platform.canRebuildTransport() then
                table.insert(items, 8, {
                    text = _("Rebuild Bluetooth transport (experimental)..."),
                    keep_menu_open = true,
                    callback = function() self:_rebuildTransportPrompt() end,
                    separator = true,
                })
            end
            return items
        end,
    }
end

function KindleClick:onEvdevInputInsert()
    self:_ignoreRotationForPassthrough()
    self:_cancelChecks()
    self:_scheduleCheck(0.75)
end

function KindleClick:onEvdevInputRemove()
    self:_cancelChecks()
    self:_scheduleCheck(0.75)
end


function KindleClick:onSuspend()
    self._sleeping = true
    self:_cancelChecks()
    self._power_request = (self._power_request or 0) + 1
    self._wake_seq = (self._wake_seq or 0) + 1
    -- Anything still scheduled belongs to the previous awake period: never
    -- send a Bluetooth command during the suspend transition.
    self:_cancelWakeRecovery()
    self:_stopPassiveWatch()
    -- Never talk to btfd here: a stalled property read delays the suspend
    -- transition by seconds. Reuse the last activity-driven status instead.
    self._pre_sleep_enabled = self.state.known and self.state.enabled or nil
    Log.write("lifecycle", "suspend, pre_sleep_enabled=" .. tostring(self._pre_sleep_enabled)
        .. ", " .. Bluetooth.quickDescribe())

    -- Match Moon: snapshot only and leave the native Bluetooth stack alone.
    -- Disconnecting during the suspend transition can itself disturb btfd.
end

function KindleClick:onResume()
    self._sleeping = false
    -- Consume the snapshot so duplicate Resume events cannot repeat recovery.
    local restore = self._pre_sleep_enabled
    self._pre_sleep_enabled = nil
    self._wake_seq = (self._wake_seq or 0) + 1
    local seq = self._wake_seq
    Log.write("lifecycle", "resume, restore=" .. tostring(restore))
    -- A watch left over from before the sleep is stale: the native stack has
    -- just resumed, so this path is the only one that decides what happens.
    self:_stopPassiveWatch()
    -- Repaint with the cached state right away. Reading btfd here blocks the
    -- UI for up to ten seconds while the native stack is still initialising.
    -- Pretend the state was just refreshed so the footer generator cannot
    -- schedule a background LIPC read during the resume transition either.
    self._last_refresh = os.time()
    self:_updateFooter()
    UIManager:scheduleIn(WAKE_STATUS_DELAY, function()
        if self._closed or seq ~= self._wake_seq then return end
        self:_afterWakeStatus(restore)
    end)
end

-- Runs once the native stack has had time to initialise after a resume.
-- Read a single property first: a full describe() is five LIPC calls and would
-- block again if the stack is still not ready.
function KindleClick:_afterWakeStatus(restore)
    local enabled = Bluetooth.isEnabled()
    Log.write("wake", "settled, BTstate=" .. tostring(enabled))
    if not enabled and self.auto_connect and restore then
        self:_startWakeRecovery("resume")
        return
    end
    self:_refreshStatus(true, true)
    if not (self.auto_connect and restore) then return end
    if not self.state.enabled then
        self:_startWakeRecovery("resume")
        return
    end
    -- The native stack brought the radio up during resume; do not let an older
    -- scheduled attempt connect a second time.
    self:_cancelWakeRecovery()
    if not Bluetooth.isKindleClick(self.state.device_name) then
        self:_connectClick(false)
    end
end

function KindleClick:onCloseWidget()
    self._closed = true
    self._power_request = (self._power_request or 0) + 1
    self._wake_recovery_running = false
    self:_cancelChecks()
    self:_removeFooterSymbol()
    ZenOS.detach()
end

function KindleClick:deletePluginSettings()
    G_reader_settings:delSetting("kindleclick_auto_connect")
    G_reader_settings:delSetting("kindleclick_show_in_footer")
    Icons.deleteSettings()
end

return KindleClick
