package local.phonedrop.send;

import android.content.Context;

import java.io.File;
import java.io.FileWriter;
import java.time.LocalDateTime;

/** A small log file, because this phone's logcat is encrypted. Read it with:
 *  adb shell cat /sdcard/Android/data/local.phonedrop.send/files/log.txt */
final class Log {
    private Log() {}

    static synchronized void add(Context c, String line) {
        try {
            File f = new File(c.getExternalFilesDir(null), "log.txt");
            if (f.length() > 100_000) f.delete();
            try (FileWriter w = new FileWriter(f, true)) { w.write(LocalDateTime.now().withNano(0) + " " + line + "\n"); }
        } catch (Exception ignored) {}
    }
}
