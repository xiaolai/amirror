package app.amirror.clipboard.image;

import app.amirror.helper.R;

import android.app.Activity;
import android.app.KeyguardManager;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.PersistableBundle;
import java.io.IOException;

public final class PublishActivity extends Activity {
    // The Mac waits six seconds for launch, focus and clipboard readback.
    private static final long WINDOW_FOCUS_TIMEOUT_MS = 4_000;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Runnable finishWithoutFocus = this::finish;

    @Override protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        main.postDelayed(finishWithoutFocus, WINDOW_FOCUS_TIMEOUT_MS);
    }

    @Override protected void onDestroy() {
        main.removeCallbacks(finishWithoutFocus);
        super.onDestroy();
    }

    @Override public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        if (!focused || isFinishing()) return;
        try {
            String token = getIntent().getStringExtra("token");
            if (getSystemService(KeyguardManager.class).isDeviceLocked()) return;
            ClipboardStore.publish(this, token);
            Uri uri = ClipboardStore.uri(token);
            ClipData clip = ClipData.newUri(getContentResolver(), getString(R.string.clip_label), uri);
            PersistableBundle extras = new PersistableBundle();
            extras.putBoolean("android.content.extra.IS_SENSITIVE", true);
            clip.getDescription().setExtras(extras);
            ClipboardManager clipboard = getSystemService(ClipboardManager.class);
            clipboard.setPrimaryClip(clip);
            ClipData readBack = clipboard.getPrimaryClip();
            if (readBack != null && readBack.getItemCount() == 1
                    && readBack.getDescription().hasMimeType(ClipboardStore.MIME)
                    && uri.equals(readBack.getItemAt(0).getUri())) {
                ClipboardStore.discardReplacedImages(this, token);
                UploadProvider.didPublish(token);
            }
        } catch (IOException | SecurityException failure) {
            // The Mac only acknowledges the URI after successful readback.
        } finally {
            finish();
        }
    }
}
