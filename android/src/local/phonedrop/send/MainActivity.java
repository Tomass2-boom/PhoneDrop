package local.phonedrop.send;

import android.app.Activity;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;
import android.text.Editable;
import android.text.InputType;
import android.text.TextWatcher;
import android.view.Gravity;
import android.view.View;
import android.view.WindowInsets;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;

import java.util.ArrayList;
import java.util.List;

/** The app itself: paste or type something, or choose files, and it goes to the Mac. */
public class MainActivity extends Activity {
    private static final int FILES = 1;

    private EditText box;
    private TextView send, status;
    private boolean sendingBox;   // the text in the box is on its way: empty it once it's safely sent
    private final Runnable update = this::update;
    private final Runnable clear = () -> status.setText("");

    @Override protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        LinearLayout page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        int side = Ui.dp(this, 20);
        page.setOnApplyWindowInsetsListener((v, in) -> {
            android.graphics.Insets i = in.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.ime()
                    | WindowInsets.Type.displayCutout());
            v.setPadding(i.left + side, i.top + side, i.right + side, i.bottom + side);
            return WindowInsets.CONSUMED;
        });

        box = new EditText(this);
        box.setId(1);   // so Android keeps the text when the phone is turned
        box.setBackground(Ui.round(this, Ui.CARD, 24));
        box.setPadding(side, side, side, side);
        box.setGravity(Gravity.TOP | Gravity.START);
        box.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE | InputType.TYPE_TEXT_FLAG_CAP_SENTENCES);
        box.setHint("Text or link");
        box.setTextSize(18);
        box.setTextColor(Ui.TEXT);
        box.setHintTextColor(Ui.FAINT);
        box.addTextChangedListener(new TextWatcher() {
            public void beforeTextChanged(CharSequence s, int a, int b, int c) {}
            public void onTextChanged(CharSequence s, int a, int b, int c) { sendingBox = false; }
            public void afterTextChanged(Editable s) { nameButton(); }
        });
        page.addView(box, new LinearLayout.LayoutParams(-1, 0, 1));

        status = Ui.label(this, "", 15);
        status.setMinHeight(Ui.dp(this, 52));
        status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        status.setOnClickListener(v -> { if (ShareService.canRetry) ShareService.retry(this); });
        page.addView(status, new LinearLayout.LayoutParams(-1, -2));

        send = Ui.button(this, "", Ui.ACCENT, this::send);
        page.addView(send, new LinearLayout.LayoutParams(-1, -2));
        LinearLayout.LayoutParams l = new LinearLayout.LayoutParams(-1, -2);
        l.topMargin = Ui.dp(this, 12);
        page.addView(Ui.button(this, "Choose files", Ui.FILL, this::choose), l);
        setContentView(page);
        nameButton();
        if (saved == null && ShareService.phase != ShareService.Phase.SENDING && ShareService.hasWaiting(this)) ShareService.retry(this);
    }

    private void nameButton() { send.setText(box.getText().toString().isBlank() ? "Paste and send" : "Send"); }

    private void send() {
        String typed = box.getText().toString();
        if (!typed.isBlank()) {
            ShareService.share(this, typed, List.of());
            sendingBox = true;
            return;
        }
        ClipData clip = getSystemService(ClipboardManager.class).getPrimaryClip();
        List<Uri> files = new ArrayList<>();
        StringBuilder text = new StringBuilder();
        for (int n = 0; clip != null && n < clip.getItemCount(); n++) {
            ClipData.Item i = clip.getItemAt(n);
            if (i.getUri() != null && "content".equals(i.getUri().getScheme())) files.add(i.getUri());
            else {
                CharSequence t = i.coerceToText(this);
                if (t != null && t.length() > 0) text.append(text.length() > 0 ? "\n" : "").append(t);
            }
        }
        if (files.isEmpty() && text.toString().isBlank()) { say("Nothing copied yet"); return; }
        ShareService.share(this, text.toString(), files);
    }

    private void choose() {
        startActivityForResult(new Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*")
                .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true), FILES);
    }

    @Override protected void onActivityResult(int request, int result, Intent data) {
        if (request != FILES || result != RESULT_OK || data == null) return;
        List<Uri> files = new ArrayList<>();
        ClipData many = data.getClipData();
        for (int n = 0; many != null && n < many.getItemCount(); n++) files.add(many.getItemAt(n).getUri());
        if (files.isEmpty() && data.getData() != null) files.add(data.getData());
        if (!files.isEmpty()) ShareService.share(this, null, files);
    }

    @Override protected void onStart() {
        super.onStart();
        ShareService.listener = update;
        if (ShareService.phase == ShareService.Phase.SENDING || ShareService.canRetry) update(); else status.setText("");
    }

    @Override protected void onStop() {
        super.onStop();
        if (ShareService.listener == update) ShareService.listener = null;
    }

    private void update() {
        status.removeCallbacks(clear);
        status.setText(ShareService.canRetry ? ShareService.message + ". Tap to try again" : ShareService.message);
        if (ShareService.phase == ShareService.Phase.SENT) {
            if (sendingBox) box.setText("");
            status.postDelayed(clear, 2500);
        }
    }

    private void say(String text) {
        status.removeCallbacks(clear);
        status.setText(text);
        status.postDelayed(clear, 2500);
    }
}
