import Toybox.Application;
import Toybox.Communications;
import Toybox.Graphics;
import Toybox.Lang;
import Toybox.WatchUi;

// Lights: which of the house's lights are on, and a list to switch them.
//
// The phone writes the lights into this app's settings (WatchSettings.swift,
// from the Pi's /api/home). Switching one sends a web request through the
// phone to a made-up host the phone answers itself (WatchLights.swift): the
// phone turns the light on or off with the Pi, then writes the new states back.
// The request is the command, so a light still switches if the watch can't
// read the phone's answer; the toggle stays where you left it until the next
// push from the phone says otherwise.
class LightsApp extends Application.AppBase {
    function initialize() { AppBase.initialize(); }

    function getInitialView() as [WatchUi.Views] or [WatchUi.Views, WatchUi.InputDelegates] {
        var menu = new LightsMenu();
        return [menu, new LightsMenuDelegate(menu)];
    }

    (:glance)
    function getGlanceView() as [WatchUi.GlanceView] or [WatchUi.GlanceView, WatchUi.GlanceViewDelegate] or Null {
        return [new LightsGlance()];
    }

    // The phone wrote new states: drop what we guessed and redraw.
    function onSettingsChanged() as Void {
        Lights.pending = {};
        WatchUi.requestUpdate();
        if (LightsUi.menu != null) { LightsUi.menu.reload(); }
    }
}

(:glance)
module Lights {
    // The host the phone answers itself; nothing goes to the internet.
    const HOST = "https://watch.armstrong";

    // Entity id -> Boolean, for switches the phone hasn't confirmed yet.
    var pending as Dictionary<String, Boolean> = {};

    function count() as Number {
        var n = Pushed.number("n");
        return n == null ? 0 : (n > 8 ? 8 : n);
    }

    function id(i as Number) as String? { return Pushed.text("i" + i); }

    function name(i as Number) as String {
        var name = Pushed.text("m" + i);
        return name == null ? "Light" : name;
    }

    // True on, false off, null unavailable.
    function isOn(i as Number) as Boolean? {
        var entity = id(i);
        if (entity != null && pending.hasKey(entity)) { return pending[entity]; }
        var state = Pushed.number("o" + i);
        if (state == null) { return null; }
        return state == 1;
    }

    function onCount() as Number {
        var on = 0;
        for (var i = 0; i < count(); i++) {
            if (isOn(i) == true) { on++; }
        }
        return on;
    }
}

// The full app only (web requests and the menu aren't in the glance).
module LightsUi {
    var menu as LightsMenu? = null;

    // Asks the phone to switch one light (or "all"); the answer doesn't matter.
    function send(entity as String, on as Boolean) as Void {
        Communications.makeWebRequest(Lights.HOST + "/light", { "id" => entity, "on" => on ? 1 : 0 },
            { :method => Communications.HTTP_REQUEST_METHOD_GET,
              :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON },
            new Lang.Method(LightsUi, :onAnswer));
    }

    function onAnswer(code as Number, data as Dictionary or String or Null) as Void {}
}

(:glance)
class LightsGlance extends WatchUi.GlanceView {
    function initialize() { GlanceView.initialize(); }

    function onUpdate(dc as Dc) as Void {
        var total = Lights.count();
        if (total == 0) {
            Card.glance(dc, "LIGHTS", "--", "", "Open the app on the phone", Draw.GRAY);
            return;
        }
        var on = Lights.onCount();
        var names = "";
        for (var i = 0; i < total; i++) {
            if (Lights.isOn(i) == true) {
                names += (names.length() > 0 ? ", " : "") + Lights.name(i);
            }
        }
        Card.glance(dc, "LIGHTS", on.format("%d"), "of " + total.format("%d") + " on",
            on == 0 ? "All off" : names, on == 0 ? Draw.GRAY : Draw.ORANGE);
    }
}

// One toggle per light, then "All off".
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
        addItem(new WatchUi.MenuItem("All off", total == 0 ? "No lights from the phone yet" : null, "all", null));
    }

    // New states from the phone: set each toggle in place.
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
        if (entity.equals("all")) {
            LightsUi.send("all", false);
            for (var i = 0; i < Lights.count(); i++) {
                var id = Lights.id(i);
                if (id != null) { Lights.pending[id] = false; }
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
