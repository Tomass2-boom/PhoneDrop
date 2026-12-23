package local.phonedrop.send;

import android.content.ContentResolver;
import android.content.Context;
import android.database.Cursor;
import android.net.Uri;
import android.provider.OpenableColumns;
import android.webkit.MimeTypeMap;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.time.LocalDateTime;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/**
 * What was shared and hasn't reached the Mac yet, as private copies: outbox/&lt;order&gt;/&lt;name&gt;. Copies, because
 * the other app's permission to read a file ends soon, and the size must be known before sending.
 * Used only from {@link ShareService}'s worker thread.
 */
final class Outbox {
    private static final String UNFINISHED = ".part";
    private static int counter;

    private Outbox() {}

    private static File root(Context c) { return new File(c.getFilesDir(), "outbox"); }

    /** Oldest first. Also clears what a kill left half-copied. */
    static List<File> waiting(Context c) {
        List<File> out = new ArrayList<>();
        File[] dirs = root(c).listFiles();
        if (dirs == null) return out;
        Arrays.sort(dirs);
        for (File d : dirs) {
            File[] files = d.listFiles();
            if (d.getName().endsWith(UNFINISHED) || files == null || files.length == 0) remove(d);
            else out.add(files[0]);
        }
        return out;
    }

    static void sent(File f) { remove(f.getParentFile()); }

    private static void remove(File dir) {
        File[] files = dir.listFiles();
        if (files != null) for (File f : files) f.delete();
        dir.delete();
    }

    static void addText(Context c, String text) throws IOException {
        // Named once, here: a retry then has the same name, and the Mac recognises it.
        String name = "Text " + LocalDateTime.now().format(DateTimeFormatter.ofPattern("yyyy-MM-dd HH.mm.ss.SSS")) + ".txt";
        add(c, name, new java.io.ByteArrayInputStream(text.getBytes(StandardCharsets.UTF_8)));
    }

    static void addFile(Context c, Uri uri) throws IOException {
        // Only what another app hands over, never a path into this app's own storage.
        if (!ContentResolver.SCHEME_CONTENT.equals(uri.getScheme())) throw new IOException("not a content link");
        String name = nameOf(c, uri);
        try (InputStream in = c.getContentResolver().openInputStream(uri)) {
            if (in == null) throw new IOException("nothing to read");
            add(c, name, in);
        }
    }

    private static void add(Context c, String name, InputStream in) throws IOException {
        String order = String.format(java.util.Locale.ROOT, "%d-%06d", System.currentTimeMillis(), counter++);
        File part = new File(root(c), order + UNFINISHED);
        if (!part.mkdirs()) throw new IOException("no space");
        try {
            File f = new File(part, name);
            try (OutputStream out = new FileOutputStream(f)) { in.transferTo(out); }
            if (f.length() == 0) throw new IOException("empty");
            if (!part.renameTo(new File(root(c), order))) throw new IOException("could not keep it");
        } catch (IOException | RuntimeException e) { remove(part); throw e; }
    }

    private static String nameOf(Context c, Uri uri) {
        String name = null;
        try (Cursor q = c.getContentResolver().query(uri, new String[]{OpenableColumns.DISPLAY_NAME}, null, null, null)) {
            if (q != null && q.moveToFirst()) name = q.getString(0);
        } catch (RuntimeException ignored) {}   // some apps don't answer this
        if (name == null) name = "";
        name = name.replaceAll("[/\\\\:\\p{Cntrl}]", " ").replaceAll("^[. ]+", "").trim();
        if (name.isEmpty()) name = "File " + LocalDateTime.now().format(DateTimeFormatter.ofPattern("yyyy-MM-dd HH.mm.ss"));
        int dot = name.lastIndexOf('.');
        String base = dot > 0 ? name.substring(0, dot) : name, ext = dot > 0 ? name.substring(dot) : "";
        if (ext.isEmpty() || ext.length() > 12) {
            base = name;
            String e = MimeTypeMap.getSingleton().getExtensionFromMimeType(c.getContentResolver().getType(uri));
            ext = e == null ? "" : "." + e;
        }
        while (base.getBytes(StandardCharsets.UTF_8).length > 180) base = base.substring(0, base.offsetByCodePoints(base.length(), -1));
        return base + ext;
    }
}
