package local.phonedrop.send;

import android.content.Context;
import android.content.res.ColorStateList;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.view.Gravity;
import android.widget.TextView;

/** The few looks both screens share. */
final class Ui {
    static final int TEXT = 0xFFF4F3F1, FAINT = 0x6BF4F3F1, FILL = 0x1AF4F3F1, CARD = 0xFF18191D, ACCENT = 0xFF2F6FE4;

    private Ui() {}

    static int dp(Context c, float v) { return Math.round(v * c.getResources().getDisplayMetrics().density); }

    static GradientDrawable round(Context c, int color, float radius) {
        GradientDrawable d = new GradientDrawable();
        d.setColor(color);
        d.setCornerRadius(dp(c, radius));
        return d;
    }

    static TextView label(Context c, String text, float size) {
        TextView t = new TextView(c);
        t.setText(text);
        t.setTextSize(size);
        t.setTextColor(TEXT);
        t.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        t.setGravity(Gravity.CENTER);
        return t;
    }

    static TextView button(Context c, String text, int color, Runnable action) {
        TextView t = label(c, text, 16);
        t.setMinHeight(dp(c, 52));
        t.setPadding(dp(c, 20), 0, dp(c, 20), 0);
        t.setBackground(new RippleDrawable(ColorStateList.valueOf(0x33FFFFFF), round(c, color, 26), null));
        t.setOnClickListener(v -> action.run());
        t.setAccessibilityDelegate(new android.view.View.AccessibilityDelegate() {
            @Override public void onInitializeAccessibilityNodeInfo(android.view.View v, android.view.accessibility.AccessibilityNodeInfo i) {
                super.onInitializeAccessibilityNodeInfo(v, i);
                i.setClassName("android.widget.Button");
            }
        });
        return t;
    }
}
