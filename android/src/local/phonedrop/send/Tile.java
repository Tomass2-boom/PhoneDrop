package local.phonedrop.send;

import android.os.Handler;
import android.os.Looper;
import android.service.quicksettings.TileService;

/** The quick-settings button. Two states, kept on disk by {@link State}: on and off. */
public class Tile extends TileService {
    /** The tile while the panel is open, so changes from elsewhere show at once. Main thread only. */
    private static Tile visible;

    @Override public void onStartListening() {
        visible = this;
        State.checkRestart(this);
        SendService.ensureRunning(this);
        show(State.isOn(this));
    }

    @Override public void onStopListening() { if (visible == this) visible = null; }
    @Override public void onDestroy() { if (visible == this) visible = null; super.onDestroy(); }

    @Override public void onClick() {
        State.checkRestart(this);
        boolean on = !State.isOn(this);
        show(on);   // first, so a tap always answers immediately
        if (on) State.turnOn(this); else State.turnOff(this);
        SendService.sync(this);
    }

    private void show(boolean on) {
        android.service.quicksettings.Tile t = getQsTile();
        if (t == null) return;
        t.setState(on ? android.service.quicksettings.Tile.STATE_ACTIVE
                      : android.service.quicksettings.Tile.STATE_INACTIVE);
        t.setLabel("PhoneDrop");
        t.setSubtitle(!on ? "Off" : State.macMissing(this) ? "No Mac" : "On");
        t.updateTile();
    }

    /** Redraws the tile if the panel is open. Otherwise it is redrawn the next time it opens. */
    static void refresh() {
        new Handler(Looper.getMainLooper()).post(() -> {
            if (visible != null) visible.show(State.isOn(visible));
        });
    }
}
