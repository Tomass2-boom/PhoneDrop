package local.phonedrop.send;

import android.content.Context;
import android.content.SharedPreferences;
import android.provider.MediaStore;
import android.provider.Settings;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Set;

/**
 * What must survive the phone killing this app: whether the button is on, the on-periods still being
 * sent, and what has been sent.
 *
 * On-periods are {after, upTo} values of MediaStore's generation counter, so clock changes or old file
 * dates can't slip older files in. A restart of the phone means off, with everything forgotten.
 */
final class State {
    static final long FINISH_LIMIT_MS = 120_000;

    private State() {}

    private static SharedPreferences prefs(Context c) { return c.getSharedPreferences("state", Context.MODE_PRIVATE); }

    /** Changes when the phone restarts or MediaStore rebuilds its database (old counters are then meaningless). */
    private static String era(Context c) {
        return Settings.Global.getInt(c.getContentResolver(), Settings.Global.BOOT_COUNT, 0) + "/"
                + MediaStore.getVersion(c, MediaStore.VOLUME_EXTERNAL_PRIMARY);
    }

    static synchronized void checkRestart(Context c) {
        String saved = prefs(c).getString("era", null);
        if (saved != null && !saved.equals(era(c))) { Log.add(c, "phone restarted: off"); clear(c); }
    }

    static synchronized boolean isOn(Context c) { return prefs(c).getBoolean("on", false); }

    /** On, or off but still finishing. */
    static synchronized boolean active(Context c) { return !prefs(c).getString("windows", "").isEmpty(); }

    static synchronized boolean macMissing(Context c) { return prefs(c).getBoolean("macMissing", false); }

    static void setMacMissing(Context c, boolean m) {
        synchronized (State.class) {
            if (macMissing(c) == m) return;
            prefs(c).edit().putBoolean("macMissing", m).commit();
        }
        Tile.refresh();
    }

    private static long generation(Context c) { return MediaStore.getGeneration(c, MediaStore.VOLUME_EXTERNAL_PRIMARY); }

    static synchronized void turnOn(Context c) {
        if (isOn(c)) return;
        List<long[]> w = windows(c);
        w.add(new long[]{generation(c), Long.MAX_VALUE});
        prefs(c).edit().putBoolean("on", true).putString("era", era(c)).putString("windows", join(w))
                .remove("finishBy").commit();
        Log.add(c, "on");
    }

    /** Closes the on-period. What was captured during it still gets up to two minutes to be sent. */
    static synchronized void turnOff(Context c) {
        if (!isOn(c)) return;
        List<long[]> w = windows(c);
        w.get(w.size() - 1)[1] = generation(c);
        prefs(c).edit().putBoolean("on", false).putString("windows", join(w))
                .putLong("finishBy", System.currentTimeMillis() + FINISH_LIMIT_MS).commit();
        Log.add(c, "off");
    }

    static synchronized boolean finishTimeOver(Context c) {
        return !isOn(c) && System.currentTimeMillis() > prefs(c).getLong("finishBy", 0);
    }

    /** Forgets everything once off and finished. Does nothing if the button was turned on again meanwhile. */
    static synchronized boolean clearIfOff(Context c) {
        if (isOn(c)) return false;
        clear(c);
        return true;
    }

    private static void clear(Context c) { prefs(c).edit().clear().commit(); }

    static synchronized List<long[]> windows(Context c) {
        List<long[]> out = new ArrayList<>();
        for (String s : prefs(c).getString("windows", "").split(",")) {
            if (s.isEmpty()) continue;
            String[] p = s.split(":");
            out.add(new long[]{Long.parseLong(p[0]), Long.parseLong(p[1])});
        }
        return out;
    }

    private static String join(List<long[]> windows) {
        StringBuilder b = new StringBuilder();
        for (long[] w : windows) b.append(b.length() > 0 ? "," : "").append(w[0]).append(':').append(w[1]);
        return b.toString();
    }

    static synchronized Set<String> sent(Context c) { return new HashSet<>(prefs(c).getStringSet("sent", Set.of())); }

    static synchronized void markSent(Context c, long id) {
        Set<String> s = sent(c);
        s.add(Long.toString(id));
        prefs(c).edit().putStringSet("sent", s).commit();
    }
}
