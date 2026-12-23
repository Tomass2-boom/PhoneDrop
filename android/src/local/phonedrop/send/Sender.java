package local.phonedrop.send;

import android.content.ContentResolver;
import android.content.ContentUris;
import android.content.Context;
import android.database.Cursor;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.Uri;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.os.Bundle;
import android.provider.MediaStore;
import android.provider.MediaStore.Files.FileColumns;
import android.provider.MediaStore.MediaColumns;

import java.io.BufferedOutputStream;
import java.io.DataOutputStream;
import java.io.InputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.function.LongConsumer;

import javax.crypto.Cipher;
import javax.crypto.Mac;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/** Sends what was added to the camera and screenshot folders during the on-periods in {@link State}. */
final class Sender {
    private static final long SETTLE_MS = 2000;

    private final Context c;
    volatile boolean stopped;
    private List<InetAddress> hosts = List.of();
    private int port;
    private byte[] key;

    Sender(Context c) { this.c = c; }

    private static final class Item { long id, size, changed; String name; boolean video; }

    /** Returns whether something is still waiting to be sent. */
    boolean run() throws Exception {
        Map<Long, Long> seen = new HashMap<>();
        while (!stopped) {
            List<Item> items = pending();
            if (items.isEmpty()) return !State.isOn(c) && hasUnfinished();
            if (State.finishTimeOver(c)) return true;
            // The camera can rewrite a photo just after saving it, so send only what has stopped changing.
            boolean settling = false;
            for (Item i : items) {
                if (stopped) return true;
                Long before = seen.put(i.id, i.changed);
                if (before == null || before != i.changed) { settling = true; continue; }
                if (hosts.isEmpty() && !findMac()) {
                    Log.add(c, "Mac not found, " + items.size() + " waiting");
                    State.setMacMissing(c, true);
                    return true;
                }
                if (!deliver(i)) return true;
                State.markSent(c, i.id);
                State.setMacMissing(c, false);
            }
            if (settling) Thread.sleep(SETTLE_MS);
        }
        return true;
    }

    // MARK: What to send

    private static final String WANTED = FileColumns.MEDIA_TYPE + " IN (" + FileColumns.MEDIA_TYPE_IMAGE + ","
            + FileColumns.MEDIA_TYPE_VIDEO + ") AND (" + MediaColumns.RELATIVE_PATH + " LIKE 'DCIM/Camera/%' OR "
            + MediaColumns.RELATIVE_PATH + " LIKE 'Pictures/Screenshots/%' OR "
            + MediaColumns.RELATIVE_PATH + " LIKE 'DCIM/Screenshots/%' OR "
            + MediaColumns.RELATIVE_PATH + " LIKE '%ScreenRecord%')";
    private static final Uri FILES = MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY);

    private static String during(long[] w) {
        return " AND " + MediaColumns.GENERATION_ADDED + " > " + w[0] + " AND " + MediaColumns.GENERATION_ADDED + " <= " + w[1];
    }

    private List<Item> pending() {
        List<Item> out = new ArrayList<>();
        Set<String> sent = State.sent(c);
        String[] cols = {MediaColumns._ID, MediaColumns.DISPLAY_NAME, MediaColumns.SIZE, FileColumns.MEDIA_TYPE,
                MediaColumns.GENERATION_MODIFIED};
        for (long[] w : State.windows(c)) {
            try (Cursor q = c.getContentResolver().query(FILES, cols, WANTED + during(w), null, MediaColumns.GENERATION_ADDED)) {
                while (q != null && q.moveToNext()) {
                    if (sent.contains(q.getString(0)) || q.getLong(2) <= 0) continue;
                    Item i = new Item();
                    i.id = q.getLong(0); i.name = q.getString(1); i.size = q.getLong(2);
                    i.video = q.getInt(3) == FileColumns.MEDIA_TYPE_VIDEO;
                    i.changed = q.getLong(4);
                    out.add(i);
                }
            }
        }
        out.sort(java.util.Comparator.comparingLong(i -> i.size));   // a photo doesn't wait for a long video
        return out;
    }

    /** A video that is still being recorded or saved. While on, its completion is reported by itself. */
    private boolean hasUnfinished() {
        for (long[] w : State.windows(c)) {
            Bundle b = new Bundle();
            b.putString(ContentResolver.QUERY_ARG_SQL_SELECTION, WANTED + " AND is_pending = 1" + during(w));
            b.putInt(MediaStore.QUERY_ARG_MATCH_PENDING, MediaStore.MATCH_ONLY);
            try (Cursor q = c.getContentResolver().query(FILES, new String[]{MediaColumns._ID}, b, null)) {
                if (q != null && q.getCount() > 0) return true;
            }
        }
        return false;
    }

    // MARK: Finding the Mac

    private Network wifi() {
        ConnectivityManager cm = c.getSystemService(ConnectivityManager.class);
        Network n = cm.getActiveNetwork();
        NetworkCapabilities caps = cm.getNetworkCapabilities(n);
        return caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ? n : null;
    }

    boolean onWifi() { return wifi() != null; }

    boolean findMac() throws InterruptedException {
        if (wifi() == null) return false;
        NsdManager nsd = c.getSystemService(NsdManager.class);
        CountDownLatch done = new CountDownLatch(1);
        NsdManager.DiscoveryListener l = new NsdManager.DiscoveryListener() {
            public void onServiceFound(NsdServiceInfo s) {
                nsd.resolveService(s, new NsdManager.ResolveListener() {
                    public void onResolveFailed(NsdServiceInfo i, int e) { Log.add(c, "resolve failed " + e); }
                    public void onServiceResolved(NsdServiceInfo i) {
                        synchronized (Sender.this) { hosts = new ArrayList<>(i.getHostAddresses()); port = i.getPort(); }
                        done.countDown();
                    }
                });
            }
            public void onServiceLost(NsdServiceInfo s) {}
            public void onDiscoveryStarted(String t) {}
            public void onDiscoveryStopped(String t) {}
            public void onStartDiscoveryFailed(String t, int e) { Log.add(c, "discovery failed " + e); done.countDown(); }
            public void onStopDiscoveryFailed(String t, int e) {}
        };
        nsd.discoverServices("_phonedrop._tcp", NsdManager.PROTOCOL_DNS_SD, l);
        try { done.await(10, TimeUnit.SECONDS); }
        finally { try { nsd.stopServiceDiscovery(l); } catch (IllegalArgumentException ignored) {} }
        synchronized (this) { return !hosts.isEmpty(); }
    }

    // MARK: Sending

    private byte[] key() throws Exception {
        if (key == null) {
            try (InputStream in = c.getAssets().open("key")) {
                key = java.util.HexFormat.of().parseHex(new String(in.readAllBytes()).trim());
            }
        }
        return key;
    }

    private Socket connect() throws Exception {
        Exception last = null;
        for (InetAddress h : hosts) {
            Socket s = new Socket();
            try {
                s.connect(new InetSocketAddress(h, port), 4000);
                return s;
            } catch (Exception e) { last = e; s.close(); }
        }
        throw last != null ? last : new java.io.IOException("no address");
    }

    /**
     * Wire format: "PDR1", 8 random bytes, then sealed chunks (4-byte length + AES-GCM data).
     * Chunk 0 is "size\nname". Each nonce is the random bytes + the chunk number. The Mac answers with
     * HMAC(key, random bytes) once the whole file is saved.
     */
    private boolean deliver(Item it) {
        Uri uri = ContentUris.withAppendedId(it.video ? MediaStore.Video.Media.EXTERNAL_CONTENT_URI
                : MediaStore.Images.Media.EXTERNAL_CONTENT_URI, it.id);
        boolean ok = deliver(() -> c.getContentResolver().openInputStream(uri), it.size, it.name, sent -> {});
        if (!ok && !connected) State.setMacMissing(c, true);
        return ok;
    }

    interface Source { InputStream open() throws Exception; }

    private boolean connected;   // whether the last delivery reached the Mac at all

    boolean deliver(Source source, long size, String name, LongConsumer progress) {
        connected = false;
        try (InputStream in = source.open(); Socket s = connect()) {
            connected = true;
            s.setSoTimeout(30_000);
            byte[] salt = new byte[8];
            new SecureRandom().nextBytes(salt);
            DataOutputStream out = new DataOutputStream(new BufferedOutputStream(s.getOutputStream(), 1 << 16));
            out.write("PDR1".getBytes());
            out.write(salt);
            SecretKeySpec k = new SecretKeySpec(key(), "AES");
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            int n = 0;
            byte[] head = (size + "\n" + name).getBytes("UTF-8");
            chunk(out, cipher, k, salt, n++, head, head.length);
            byte[] buf = new byte[1 << 20];
            long total = 0;
            int len;
            while ((len = in.readNBytes(buf, 0, buf.length)) > 0) {
                if (stopped) return false;
                chunk(out, cipher, k, salt, n++, buf, len);
                total += len;
                progress.accept(total);
            }
            if (total != size) { Log.add(c, name + " still changing"); return false; }
            out.flush();
            Mac mac = Mac.getInstance("HmacSHA256");
            mac.init(new SecretKeySpec(key(), "HmacSHA256"));
            byte[] expected = mac.doFinal(salt);
            boolean ok = MessageDigest.isEqual(expected, s.getInputStream().readNBytes(expected.length));
            Log.add(c, (ok ? "sent " : "not confirmed: ") + name);
            return ok;
        } catch (Exception e) {
            Log.add(c, "send failed: " + name + ": " + e);
            return false;
        }
    }

    private static void chunk(DataOutputStream out, Cipher c, SecretKeySpec k, byte[] salt, int n, byte[] data, int len)
            throws Exception {
        byte[] nonce = ByteBuffer.allocate(12).put(salt).putInt(n).array();
        c.init(Cipher.ENCRYPT_MODE, k, new GCMParameterSpec(128, nonce));
        byte[] sealed = c.doFinal(data, 0, len);
        out.writeInt(sealed.length);
        out.write(sealed);
    }
}
