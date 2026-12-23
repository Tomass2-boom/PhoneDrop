package local.phonedrop.send;

import android.app.Activity;
import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;
import android.view.Gravity;
import android.view.View;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.TextView;

import java.util.ArrayList;
import java.util.List;

/** "PhoneDrop" in any app's Share menu: sends at once and shows a small card. Closing it doesn't stop the sending. */
public class ShareActivity extends Activity {
    private TextView text, again;
    private final Runnable update = this::update;
    private final Runnable close = this::finish;

    @Override protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setBackground(Ui.round(this, Ui.CARD, 24));
        card.setClickable(true);
        int p = Ui.dp(this, 24);
        card.setPadding(p, p, p, p);
        text = Ui.label(this, "", 17);
        text.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        card.addView(text, new LinearLayout.LayoutParams(-1, -2));
        again = Ui.button(this, "Try again", Ui.ACCENT, () -> ShareService.retry(this));
        LinearLayout.LayoutParams l = new LinearLayout.LayoutParams(-1, -2);
        l.topMargin = Ui.dp(this, 20);
        card.addView(again, l);
        FrameLayout root = new FrameLayout(this);
        root.setOnClickListener(v -> finish());
        root.addView(card, new FrameLayout.LayoutParams(Ui.dp(this, 280), -2, Gravity.CENTER));
        setContentView(root);

        // Turning the phone rebuilds this screen: that must not send everything twice.
        if (saved == null) send(getIntent());
        else if (ShareService.phase == ShareService.Phase.IDLE) finish();
    }

    private void send(Intent i) {
        List<Uri> files = new ArrayList<>();
        try {
            if (Intent.ACTION_SEND_MULTIPLE.equals(i.getAction())) {
                List<Uri> many = i.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri.class);
                if (many != null) for (Uri u : many) if (u != null) files.add(u);
            } else {
                Uri one = i.getParcelableExtra(Intent.EXTRA_STREAM, Uri.class);
                if (one != null) files.add(one);
            }
        } catch (RuntimeException e) { Log.add(this, "odd share: " + e); }
        CharSequence t = i.getCharSequenceExtra(Intent.EXTRA_TEXT);
        if (files.isEmpty() && (t == null || t.toString().isBlank())) {
            text.setText("Nothing to send");
            again.setVisibility(View.GONE);
            text.postDelayed(close, 1500);
            return;
        }
        ShareService.share(this, t == null ? null : t.toString(), files);
    }

    @Override protected void onStart() {
        super.onStart();
        ShareService.listener = update;
        if (ShareService.phase != ShareService.Phase.IDLE && text.length() == 0) update();
    }

    @Override protected void onStop() {
        super.onStop();
        if (ShareService.listener == update) ShareService.listener = null;
        // Left while it was sending: a problem shows up as a notification, so don't come back to this card.
        if (!isChangingConfigurations()) finish();
    }

    private void update() {
        text.setText(ShareService.message);
        again.setVisibility(ShareService.canRetry ? View.VISIBLE : View.GONE);
        text.removeCallbacks(close);
        if (ShareService.phase == ShareService.Phase.SENT) text.postDelayed(close, 900);
    }
}
