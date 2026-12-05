package mirror.clipboard.image;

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
    @Override protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        new Handler(Looper.getMainLooper()).postDelayed(this::finish, 4000);
    }

    @Override public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        if (!focused || isFinishing()) return;
        try {
            String token = getIntent().getStringExtra("token");
            if (getSystemService(KeyguardManager.class).isDeviceLocked()) return;
            ClipboardStore.publish(this, token);
            Uri uri = ClipboardStore.uri(token);
            ClipData clip = ClipData.newUri(getContentResolver(), "amirror Image", uri);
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
