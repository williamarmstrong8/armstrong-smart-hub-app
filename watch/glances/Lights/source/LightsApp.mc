import Toybox.Application;
import Toybox.Background;
import Toybox.Communications;
import Toybox.Graphics;
import Toybox.Lang;
import Toybox.System;
import Toybox.Time;
import Toybox.WatchUi;

// Lights: which of the house's lights are on, and a list to switch them.
//
// Everything goes through Connect IQ web requests to a made-up host that the phone
// answers itself (WatchLights.swift); nothing reaches the internet.
//   /state            -> the lights as a flat map: n, at, and iN / mN / oN per light
//   /light {id, on}   -> switches one light ("all" for every light), answers with /state
// The full app asks on open and after each switch. A background task asks every
// 5 minutes (the shortest Connect IQ allows), so the glance stays current; the last
// answer is kept in Application.Storage. (Settings writes from the phone were tried
// first, but the FR965 answers them with FAILED_TO_SAVE.)
(:background, :glance)
class LightsApp extends Application.AppBase {
    function initialize() { AppBase.initialize(); }

    function onStart(state as Dictionary?) as Void {
        // Registered from the app and the glance; harmless to repeat.
        try {
            if (Background.getTemporalEventRegisteredTime() == null) {
                Background.registerForTemporalEvent(new Time.Duration(5 * 60));
            }
        } catch (e) {}
    }

    function getInitialView() as [WatchUi.Views] or [WatchUi.Views, WatchUi.InputDelegates] {
        var menu = new LightsMenu();
        LightsUi.refresh();
        return [menu, new LightsMenuDelegate(menu)];
    }

    (:glance)
    function getGlanceView() as [WatchUi.GlanceView] or [WatchUi.GlanceView, WatchUi.GlanceViewDelegate] or Null {
        return [new LightsGlance()];
    }

    function getServiceDelegate() as [System.ServiceDelegate] {
        return [new LightsService()];
    }

    // The background task's answer: keep it and redraw.
    function onBackgroundData(data as Application.PersistableType) as Void {
        if (data instanceof Dictionary) { Lights.save(data); }
        WatchUi.requestUpdate();
    }
}

// Asks the phone for the lights every 5 minutes, without the app open.
(:background)
class LightsService extends System.ServiceDelegate {
    function initialize() { ServiceDelegate.initialize(); }

    function onTemporalEvent() as Void {
        Communications.makeWebRequest("https://watch.armstrong/state", {},
            { :method => Communications.HTTP_REQUEST_METHOD_GET,
              :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON },
            method(:onAnswer));
    }

    function onAnswer(code as Number, data as Dictionary or String or Null) as Void {
        Background.exit(code == 200 && data instanceof Dictionary ? data : null);
    }
}

(:background, :glance)
module Lights {
    // The host the phone answers itself; nothing goes to the internet.
    const HOST = "https://watch.armstrong";

    // The phone's last answer (n, at, iN, mN, oN), from Storage.
    var state as Dictionary? = null;
    // Entity id -> Boolean, for switches the phone hasn't confirmed yet.
    var pending as Dictionary<String, Boolean> = {};

    function save(data as Dictionary) as Void {
        state = data;
        pending = {};
        try { Application.Storage.setValue("state", data as Dictionary<Application.PropertyKeyType, Application.PropertyValueType>); } catch (e) {}
    }

    function load() as Dictionary? {
        if (state == null) {
            try {
                var stored = Application.Storage.getValue("state");
                if (stored instanceof Dictionary) { state = stored; }
            } catch (e) {}
        }
        return state;
    }

    function value(key as String) as Object? {
        var data = load();
        return data == null ? null : data.get(key);
    }

    function count() as Number {
        var n = value("n");
        if (!(n instanceof Number)) { return 0; }
        return n > 8 ? 8 : (n < 0 ? 0 : n);
    }

    function id(i as Number) as String? {
        var v = value("i" + i);
        return v instanceof String && v.length() > 0 ? v : null;
    }

    function name(i as Number) as String {
        var v = value("m" + i);
        return v instanceof String && v.length() > 0 ? v : "Light";
    }

    // True on, false off, null unavailable.
    function isOn(i as Number) as Boolean? {
        var entity = id(i);
        if (entity != null && pending.hasKey(entity)) { return pending[entity]; }
        var v = value("o" + i);
        if (!(v instanceof Number) || v < 0) { return null; }
        return v == 1;
    }

    function onCount() as Number {
        var on = 0;
        for (var i = 0; i < count(); i++) {
            if (isOn(i) == true) { on++; }
        }
        return on;
    }
}

// The full app only (the menu, and requests it waits on).
module LightsUi {
    var menu as LightsMenu? = null;

    function refresh() as Void {
        Communications.makeWebRequest(Lights.HOST + "/state", {},
            { :method => Communications.HTTP_REQUEST_METHOD_GET,
              :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON },
            new Lang.Method(LightsUi, :onAnswer));
    }

    // Asks the phone to switch one light (or "all"); it answers with the new states.
    function send(entity as String, on as Boolean) as Void {
        Communications.makeWebRequest(Lights.HOST + "/light", { "id" => entity, "on" => on ? 1 : 0 },
            { :method => Communications.HTTP_REQUEST_METHOD_GET,
              :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON },
            new Lang.Method(LightsUi, :onAnswer));
    }

    function onAnswer(code as Number, data as Dictionary or String or Null) as Void {
        if (code == 200 && data instanceof Dictionary && data.hasKey("n")) {
            Lights.save(data);
            if (menu != null) { menu.rebuild(); }
        }
        WatchUi.requestUpdate();
    }
}

(:glance)
class LightsGlance extends WatchUi.GlanceView {
    function initialize() { GlanceView.initialize(); }

    // Two tight rows, centered: "LIGHTS  2 ON", then a pill per light with a short
    // name, filled orange when on, outlined gray when off, faint when unreachable.
    function onUpdate(dc as Dc) as Void {
        var w = dc.getWidth();
        var labelFont = Graphics.FONT_GLANCE;
        var pillFont = Graphics.FONT_XTINY;
        // Rows are spaced by the letters (ascent), not the font's full line height, which
        // carries its own padding and left a gap between them.
        var labelH = Graphics.getFontAscent(labelFont) + 4;
        var pillH = Graphics.getFontAscent(pillFont) + 6;
        var lead = dc.getFontHeight(labelFont) - Graphics.getFontAscent(labelFont) - Graphics.getFontDescent(labelFont);
        var top = (dc.getHeight() - (labelH + pillH)) / 2 - lead;
        if (top < -lead) { top = -lead; }

        var total = Lights.count();
        var on = Lights.onCount();
        dc.setColor(Draw.GRAY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(0, top, labelFont, "LIGHTS", Graphics.TEXT_JUSTIFY_LEFT);
        if (total > 0) {
            var x = dc.getTextWidthInPixels("LIGHTS  ", labelFont);
            dc.setColor(on > 0 ? Draw.ORANGE : Draw.GRAY, Graphics.COLOR_TRANSPARENT);
            dc.drawText(x, top, labelFont, on > 0 ? on.format("%d") + " ON" : "ALL OFF", Graphics.TEXT_JUSTIFY_LEFT);
        }

        var y = top + lead + labelH;
        if (total == 0) {
            dc.setColor(Draw.GRAY, Graphics.COLOR_TRANSPARENT);
            dc.drawText(0, y, pillFont, Lights.load() == null ? "Open to load" : "None", Graphics.TEXT_JUSTIFY_LEFT);
            return;
        }

        // Short names; initials when they don't fit on one line.
        var gap = 4;
        var pad = 5;
        var names = new [total] as Array<String>;
        var width = 0;
        for (var i = 0; i < total; i++) {
            names[i] = short(Lights.name(i), 6);
            width += dc.getTextWidthInPixels(names[i], pillFont) + 2 * pad + gap;
        }
        if (width > w) {
            for (var i = 0; i < total; i++) { names[i] = short(Lights.name(i), 1); }
        }

        var x = 0;
        dc.setPenWidth(1);
        for (var i = 0; i < total && x < w; i++) {
            var tw = dc.getTextWidthInPixels(names[i], pillFont);
            var pw = tw + 2 * pad;
            var state = Lights.isOn(i);
            if (state == true) {
                dc.setColor(Draw.ORANGE, Graphics.COLOR_TRANSPARENT);
                dc.fillRoundedRectangle(x, y, pw, pillH, pillH / 2);
                dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
            } else {
                var color = state == null ? Draw.FAINT : Draw.GRAY;
                dc.setColor(color, Graphics.COLOR_TRANSPARENT);
                dc.drawRoundedRectangle(x, y, pw, pillH, pillH / 2);
            }
            dc.drawText(x + pw / 2, y + pillH / 2, pillFont, names[i], Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
            x += pw + gap;
        }
    }

    // The first word, at most `max` characters, uppercase.
    private function short(name as String, max as Number) as String {
        var space = name.find(" ");
        var word = space != null && space > 0 ? name.substring(0, space) : name;
        if (word == null) { word = name; }
        if (word.length() > max) { word = word.substring(0, max); }
        return word == null ? "" : word.toUpper();
    }
}

// One toggle per light, then All on and All off.
class LightsMenu extends WatchUi.Menu2 {
    function initialize() {
        Menu2.initialize({ :title => "Lights" });
        LightsUi.menu = self;
        build();
    }

    function build() as Void {
        var total = Lights.count();
        for (var i = 0; i < total; i++) {
            var entity = Lights.id(i);
            if (entity == null) { continue; }
            var on = Lights.isOn(i);
            addItem(new WatchUi.ToggleMenuItem(Lights.name(i), on == null ? "Unavailable" : null, entity, on == true, null));
        }
        addItem(new WatchUi.MenuItem("All on", total == 0 ? "Loading lights…" : null, "all-on", null));
        addItem(new WatchUi.MenuItem("All off", null, "all-off", null));
    }

    // New states from the phone: the list may have changed, so build it again.
    function rebuild() as Void {
        while (getItem(0) != null) { deleteItem(0); }
        build();
        WatchUi.requestUpdate();
    }

    // Set each toggle in place (after a guess, before the phone answers).
    function reload() as Void {
        for (var i = 0; i < Lights.count(); i++) {
            var entity = Lights.id(i);
            if (entity == null) { continue; }
            var index = findItemById(entity);
            if (index < 0) { continue; }
            var item = getItem(index);
            if (item instanceof WatchUi.ToggleMenuItem) { item.setEnabled(Lights.isOn(i) == true); }
        }
        WatchUi.requestUpdate();
    }
}

class LightsMenuDelegate extends WatchUi.Menu2InputDelegate {
    private var _menu as LightsMenu;

    function initialize(menu as LightsMenu) {
        Menu2InputDelegate.initialize();
        _menu = menu;
    }

    function onSelect(item as WatchUi.MenuItem) as Void {
        var entity = item.getId() as String;
        if (entity.equals("all-on") || entity.equals("all-off")) {
            var on = entity.equals("all-on");
            LightsUi.send("all", on);
            for (var i = 0; i < Lights.count(); i++) {
                var id = Lights.id(i);
                if (id != null && Lights.isOn(i) != null) { Lights.pending[id] = on; }
            }
            _menu.reload();
            return;
        }
        if (item instanceof WatchUi.ToggleMenuItem) {
            var on = item.isEnabled();
            Lights.pending[entity] = on;
            LightsUi.send(entity, on);
        }
    }

    function onBack() as Void {
        LightsUi.menu = null;
        WatchUi.popView(WatchUi.SLIDE_RIGHT);
    }
}
