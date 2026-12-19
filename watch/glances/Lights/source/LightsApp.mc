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
    const YELLOW = 0xFFD60A;

    function initialize() { GlanceView.initialize(); }

    // Two rows: LIGHTS, then each light's short name, yellow when on, gray when off,
    // faint when Home Assistant can't reach it.
    function onUpdate(dc as Dc) as Void {
        var w = dc.getWidth();
        var font = Graphics.FONT_GLANCE;
        var rowH = Graphics.getFontAscent(font) + 6;
        var lead = dc.getFontHeight(font) - Graphics.getFontAscent(font) - Graphics.getFontDescent(font);
        var top = (dc.getHeight() - 2 * rowH) / 2 - lead;
        if (top < -lead) { top = -lead; }

        dc.setColor(Draw.GRAY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(0, top, font, "LIGHTS", Graphics.TEXT_JUSTIFY_LEFT);

        var y = top + rowH;
        var total = Lights.count();
        if (total == 0) {
            dc.drawText(0, y, font, Lights.load() == null ? "Open to load" : "None", Graphics.TEXT_JUSTIFY_LEFT);
            return;
        }
        var space = dc.getTextWidthInPixels("  ", font);
        var x = 0;
        for (var i = 0; i < total; i++) {
            var name = short(Lights.name(i));
            var tw = dc.getTextWidthInPixels(name, font);
            if (x + tw > w) { break; }
            var state = Lights.isOn(i);
            dc.setColor(state == true ? YELLOW : (state == null ? Draw.FAINT : Draw.GRAY), Graphics.COLOR_TRANSPARENT);
            dc.drawText(x, y, font, name, Graphics.TEXT_JUSTIFY_LEFT);
            x += tw + space;
        }
    }

    // The first word, at most 5 characters: "Living Room" -> "Livin".
    private function short(name as String) as String {
        var space = name.find(" ");
        var word = space != null && space > 0 ? name.substring(0, space) : name;
        if (word == null) { word = name; }
        if (word.length() > 5) { word = word.substring(0, 5); }
        return word == null ? name : word;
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
