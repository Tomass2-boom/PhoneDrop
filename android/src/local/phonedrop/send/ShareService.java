package local.phonedrop.send;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.ClipData;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.net.Uri;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;

import java.io.File;
import java.io.FileInputStream;
import java.util.List;

/**
 * Sends what the user shared or pasted. Independent of the quick-settings button and {@link SendService}:
 * sharing is a choice in itself. Runs only until everything is sent or the Mac couldn't be reached.
 */
public class ShareService extends Service {
    enum Phase { IDLE, SENDING, SENT, FAILED }

    private static final String CHANNEL = "share", PROBLEMS = "problems";
    private static final int WORKING = 2, PROBLEM = 3;
    private static final int TRIES = 3;

    // What the screens show. Main thread only.
    static Phase phase = Phase.IDLE;
    static String message = "";
    static boolean canRetry;
    static Runnable listener;
    private static int jobs;

    private final Handler main = new Handler(Looper.getMainLooper());
    private HandlerThread thread;
    private Handler worker;
    private PowerManager.WakeLock wake;

    // MARK: Starting. Main thread, with one of the app's screens open.

    static void share(Context c, String text, List<Uri> files) {
        Intent i = new Intent(c, ShareService.class);
        if (text != null && !text.isBlank()) i.putExtra(Intent.EXTRA_TEXT, text);
        if (!files.isEmpty()) {
            ClipData clip = ClipData.newRawUri(null, files.get(0));
            for (Uri u : files.subList(1, files.size())) clip.addItem(new ClipData.Item(u));
            i.setClipData(clip);   // passes the permission to read them on to the service
            i.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        }
        start(c, i);
    }

    static void retry(Context c) { start(c, new Intent(c, ShareService.class)); }

    static boolean hasWaiting(Context c) {
        String[] left = new File(c.getFilesDir(), "outbox").list();
        return left != null && left.length > 0;
    }

    private static void start(Context c, Intent i) {
        show(Phase.SENDING, "Sending to your Mac", false);
        try {
            c.startForegroundService(i);
        } catch (RuntimeException e) {
            Log.add(c, "share could not start: " + e);
            show(Phase.FAILED, "Couldn't read that", false);
        }
    }

    private static void show(Phase p, String text, boolean retry) {
        phase = p; message = text; canRetry = retry;
        if (listener != null) listener.run();
    }

    private void say(String text) { main.post(() -> { if (phase == Phase.SENDING) show(Phase.SENDING, text, false); }); }

    // MARK: Service

    @Override public IBinder onBind(Intent i) { return null; }

    @Override public void onCreate() {
        jobs = 0;
        thread = new HandlerThread("share");
        thread.start();
        worker = new Handler(thread.getLooper());
        wake = getSystemService(PowerManager.class).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "phonedrop:share");
        NotificationManager nm = getSystemService(NotificationManager.class);
        nm.createNotificationChannel(new NotificationChannel(CHANNEL, "Sharing to Mac", NotificationManager.IMPORTANCE_LOW));
        nm.createNotificationChannel(new NotificationChannel(PROBLEMS, "Couldn't send", NotificationManager.IMPORTANCE_DEFAULT));
    }

    @Override public int onStartCommand(Intent intent, int flags, int startId) {
        try {
            startForeground(WORKING, new Notification.Builder(this, CHANNEL).setSmallIcon(R.drawable.ic)
                    .setContentTitle("Sending to your Mac").build(), ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
        } catch (RuntimeException e) { Log.add(this, "share: no foreground: " + e); }
        getSystemService(NotificationManager.class).cancel(PROBLEM);
        jobs++;
        worker.post(() -> {
            wake.acquire(30 * 60_000L);
            String problem;
            boolean unreadable = false;
            try {
                unreadable = !keep(intent);
                problem = sendAll();
            } catch (Exception e) {
                Log.add(this, "share error: " + e);
                problem = "Something went wrong";
            } finally {
                if (wake.isHeld()) wake.release();
            }
            String p = problem;
            boolean bad = unreadable;
            main.post(() -> done(startId, p, bad));
        });
        return START_NOT_STICKY;   // after a kill, what's left goes out with the next share or when the app is opened
    }

    private void done(int startId, String problem, boolean unreadable) {
        if (--jobs > 0) return;   // a newer share is still on its way and will report for all
        if (problem != null) {
            show(Phase.FAILED, problem, true);
            PendingIntent again = PendingIntent.getForegroundService(this, 0, new Intent(this, ShareService.class),
                    PendingIntent.FLAG_IMMUTABLE);
            getSystemService(NotificationManager.class).notify(PROBLEM, new Notification.Builder(this, PROBLEMS)
                    .setSmallIcon(R.drawable.ic).setContentTitle(problem).setContentText("Tap to try again")
                    .setContentIntent(again).setAutoCancel(true).build());
        } else if (unreadable) {
            show(Phase.FAILED, "Couldn't read that", false);
        } else {
            show(Phase.SENT, "Sent", false);
        }
        stopForeground(STOP_FOREGROUND_REMOVE);
        stopSelf(startId);
    }

    @Override public void onDestroy() { thread.quitSafely(); }

    // MARK: Work. Worker thread.

    /** Copies what was shared into the outbox. False if some of it couldn't be read. */
    private boolean keep(Intent i) {
        boolean ok = true;
        ClipData clip = i.getClipData();
        for (int n = 0; clip != null && n < clip.getItemCount(); n++) {
            Uri u = clip.getItemAt(n).getUri();
            try { if (u != null) Outbox.addFile(this, u); }
            catch (Exception e) { Log.add(this, "could not read a shared file: " + e); ok = false; }
        }
        String text = i.getStringExtra(Intent.EXTRA_TEXT);
        try { if (text != null) Outbox.addText(this, text); }
        catch (Exception e) { Log.add(this, "could not keep text: " + e); ok = false; }
        return ok;
    }

    /** Null when everything has arrived, otherwise what to tell the user. */
    private String sendAll() throws Exception {
        for (int attempt = 1; ; attempt++) {
            List<File> files = Outbox.waiting(this);
            if (files.isEmpty()) return null;
            Sender sender = new Sender(this);   // new each time: the Mac's address may have changed
            if (!sender.onWifi()) return "Connect to Wi-Fi first";
            boolean found = sender.findMac();
            if (found) {
                boolean all = true;
                for (int n = 0; n < files.size() && all; n++) all = send(sender, files.get(n), n + 1, files.size());
                if (all) continue;   // the next look finds the outbox empty
            }
            if (attempt >= TRIES) return found ? "Couldn't send to your Mac" : "Can't find your Mac";
            say("Looking for your Mac");
            Thread.sleep(2000);
        }
    }

    private boolean send(Sender sender, File f, int number, int count) {
        long size = f.length();
        int[] shown = {-1};
        boolean ok = sender.deliver(() -> new FileInputStream(f), size, f.getName(), total -> {
            int percent = (int) (total * 100 / size);
            if (size < 5_000_000 || percent == shown[0]) return;
            shown[0] = percent;
            say("Sending " + (count > 1 ? number + " of " + count + ", " : "") + percent + "%");
        });
        if (ok) Outbox.sent(f);
        return ok;
    }
}
