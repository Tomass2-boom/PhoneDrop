package local.phonedrop.send;

import android.app.AlarmManager;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.ServiceInfo;
import android.database.ContentObserver;
import android.net.ConnectivityManager;
import android.net.Network;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;
import android.os.SystemClock;
import android.provider.MediaStore;

/**
 * Exists only while the button is on (and up to two minutes after, to finish). It sleeps until Android
 * reports a new photo.
 *
 * This phone kills background apps when the camera needs memory. Everything that matters is therefore in
 * {@link State}: a watchdog alarm starts the service again within seconds, and it then sends whatever was
 * captured in between. JobScheduler was tried instead, but Honor holds every job back while memory or CPU
 * is busy.
 */
public class SendService extends Service {
    private static final String CHANNEL = "on";
    private static final long RETRY_MS = 30_000, FINISH_RETRY_MS = 3_000;
    /**
     * The running service keeps pushing these alarms back, so they only go off if it was killed. That matters:
     * Android allows this app about 10 alarms an hour. The later ones are for when a start was refused. With the
     * screen off they are far away, so that waking the phone doesn't use one up.
     */
    private static final long[] AWAKE_MS = {20_000, 60_000, 300_000, 1_200_000};
    private static final long[] SCREEN_OFF_MS = {600_000, 1_200_000, 1_800_000, 2_400_000};
    private static final long PUSH_BACK_MS = 10_000;

    private static SendService running;   // main thread only

    private Handler main, worker;
    private ContentObserver observer;
    private ConnectivityManager.NetworkCallback network;
    private PowerManager.WakeLock wake, soon;
    private volatile Sender sender;
    private final Runnable send = this::send;
    private final Runnable pushBack = this::pushBack;
    private final BroadcastReceiver screen = new BroadcastReceiver() {
        @Override public void onReceive(Context c, Intent i) { pushBack(); }
    };

    @Override public IBinder onBind(Intent i) { return null; }

    // MARK: Starting

    /** Starts the service if there is anything to do. Safe to call at any time. */
    static void sync(Context c) {
        if (!State.active(c)) return;
        watchdog(c, true);
        try {
            c.startForegroundService(new Intent(c, SendService.class));
        } catch (RuntimeException e) { Log.add(c, "could not start: " + e); }   // the watchdog tries again
    }

    static void ensureRunning(Context c) { if (running == null) sync(c); }

    /** Doesn't wake a sleeping phone: no photo is taken then, and it fires as soon as the phone wakes. */
    private static void watchdog(Context c, boolean set) {
        AlarmManager am = c.getSystemService(AlarmManager.class);
        long[] delays = c.getSystemService(PowerManager.class).isInteractive() ? AWAKE_MS : SCREEN_OFF_MS;
        for (int i = 0; i < delays.length; i++) {
            PendingIntent p = PendingIntent.getForegroundService(c, i, new Intent(c, SendService.class), PendingIntent.FLAG_IMMUTABLE);
            if (set) am.setExact(AlarmManager.ELAPSED_REALTIME, SystemClock.elapsedRealtime() + delays[i], p);
            else am.cancel(p);
        }
    }

    private void pushBack() {
        main.removeCallbacks(pushBack);
        if (running != this || !State.active(this)) return;
        watchdog(this, true);
        main.postDelayed(pushBack, PUSH_BACK_MS);
    }

    @Override public void onCreate() {
        running = this;
        State.checkRestart(this);
        main = new Handler(Looper.getMainLooper());
        HandlerThread t = new HandlerThread("send");
        t.start();
        worker = new Handler(t.getLooper());
        wake = getSystemService(PowerManager.class).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "phonedrop:sending");
        soon = getSystemService(PowerManager.class).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "phonedrop:soon");
        soon.setReferenceCounted(false);
        observer = new ContentObserver(worker) {
            @Override public void onChange(boolean self) {
                // The phone may be locked right after the photo: stay awake until sending starts.
                if (State.isOn(SendService.this)) soon.acquire(5_000);
                sendIn(500);
            }
        };
        getContentResolver().registerContentObserver(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, true, observer);
        getContentResolver().registerContentObserver(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, true, observer);
        network = new ConnectivityManager.NetworkCallback() {
            @Override public void onAvailable(Network n) { sendIn(1000); }   // for example, just got home
        };
        getSystemService(ConnectivityManager.class).registerDefaultNetworkCallback(network);
        IntentFilter f = new IntentFilter(Intent.ACTION_SCREEN_OFF);
        f.addAction(Intent.ACTION_SCREEN_ON);
        registerReceiver(screen, f);
        Log.add(this, "service started");
    }

    @Override public int onStartCommand(Intent intent, int flags, int startId) {
        getSystemService(NotificationManager.class).createNotificationChannel(
                new NotificationChannel(CHANNEL, "Sending to Mac", NotificationManager.IMPORTANCE_LOW));
        try {
            startForeground(1, new Notification.Builder(this, CHANNEL).setSmallIcon(R.drawable.ic)
                    .setContentTitle("Sending new photos to your Mac").build(),
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
        } catch (RuntimeException e) { Log.add(this, "no foreground: " + e); }
        if (!State.active(this)) { finish(); return START_NOT_STICKY; }
        pushBack();
        // Asleep, the retries below would stop counting and "off" would drag on.
        if (!State.isOn(this)) soon.acquire(State.FINISH_LIMIT_MS + 10_000);
        sendIn(0);
        // Not START_STICKY: Honor then schedules the restart minutes away and ignores the watchdog until then.
        return START_NOT_STICKY;
    }

    // MARK: Sending

    private void sendIn(long ms) {
        worker.removeCallbacks(send);
        worker.postDelayed(send, ms);
    }

    private void send() {
        wake.acquire(10 * 60_000L);
        boolean left = true;
        try {
            sender = new Sender(this);
            left = sender.run();
        } catch (Exception e) {
            Log.add(this, "error: " + e);
        } finally {
            if (wake.isHeld()) wake.release();
        }
        if (State.isOn(this)) {
            if (left) sendIn(RETRY_MS);
        } else if (left && !State.finishTimeOver(this)) {
            sendIn(FINISH_RETRY_MS);
        } else {
            // Decided on the main thread, where taps arrive, so turning on again can't be lost.
            main.post(() -> { if (running == this && State.clearIfOff(this)) finish(); });
        }
    }

    private void finish() {
        watchdog(this, false);
        Log.add(this, "finished, nothing running");
        stopSelf();
    }

    @Override public void onDestroy() {
        if (running == this) running = null;
        main.removeCallbacks(pushBack);
        unregisterReceiver(screen);
        if (soon.isHeld()) soon.release();
        if (sender != null) sender.stopped = true;
        getContentResolver().unregisterContentObserver(observer);
        getSystemService(ConnectivityManager.class).unregisterNetworkCallback(network);
        worker.removeCallbacksAndMessages(null);
        worker.getLooper().quitSafely();
    }
}
