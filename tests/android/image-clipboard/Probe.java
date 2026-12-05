package mirror.clipboard.recipient;

import android.app.Activity;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.database.Cursor;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.net.Uri;
import android.provider.OpenableColumns;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.io.FileOutputStream;
import java.io.FileNotFoundException;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;

public final class Probe extends Activity {
    private boolean tested;

    @Override public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        if (!focused || tested) return;
        tested = true;
        String result;
        try {
            runProbe();
            result = "PASS";
        } catch (Exception | AssertionError failure) {
            result = "FAIL: " + failure;
        }
        try (FileOutputStream output = openFileOutput("result", MODE_PRIVATE)) {
            output.write(result.getBytes(StandardCharsets.UTF_8));
        } catch (IOException failure) {
            throw new AssertionError(failure);
        }
        finish();
    }

    private void runProbe() throws Exception {
        Uri expected = imageUri(getIntent().getStringExtra("token"));
        String replaced = getIntent().getStringExtra("replaced");
        if (replaced != null) expectDenied(imageUri(replaced));
        if (getIntent().getBooleanExtra("ungranted", false)) expectDenied(expected);
        try {
            getContentResolver().call(Uri.parse("content://mirror.clipboard.image.upload"),
                    "protocol", null, null);
            throw new AssertionError("Ordinary app accessed the upload provider");
        } catch (SecurityException denied) {
            // The package is visible but this UID cannot call the upload provider.
        }

        ClipData clip = getSystemService(ClipboardManager.class).getPrimaryClip();
        require(clip != null && clip.getItemCount() == 1, "Expected one clipboard item");
        require(clip.getDescription().hasMimeType("image/png"), "Clipboard MIME");
        require(expected.equals(clip.getItemAt(0).getUri()), "Expected the selected content URI");
        require("image/png".equals(getContentResolver().getType(expected)), "Provider MIME");
        try (Cursor cursor = getContentResolver().query(expected, null, null, null, null)) {
            require(cursor != null && cursor.moveToFirst(), "Missing file metadata");
            require(cursor.getString(cursor.getColumnIndexOrThrow(OpenableColumns.DISPLAY_NAME))
                    .endsWith(".png"), "Wrong display name");
            require(cursor.getLong(cursor.getColumnIndexOrThrow(OpenableColumns.SIZE)) > 0, "Empty file");
        }
        byte[] imageBytes;
        try (InputStream input = getContentResolver().openInputStream(expected)) {
            ByteArrayOutputStream bytes = new ByteArrayOutputStream();
            byte[] buffer = new byte[4096];
            int count;
            while ((count = input.read(buffer)) != -1) bytes.write(buffer, 0, count);
            imageBytes = bytes.toByteArray();
        }
        byte[] fingerprint = MessageDigest.getInstance("SHA-256").digest(imageBytes);
        StringBuilder actual = new StringBuilder();
        for (byte item : fingerprint) actual.append(String.format("%02x", item & 255));
        require(actual.toString().equals(getIntent().getStringExtra("sha")), "Image bytes differ");
        Bitmap bitmap = BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.length);
        require(bitmap != null && bitmap.getWidth() == 37 && bitmap.getHeight() == 13, "PNG decode");
        require((bitmap.getPixel(0, 0) >>> 24) == 0, "Transparency was lost");
        try {
            getContentResolver().openOutputStream(expected, "w").close();
            throw new AssertionError("Image URI allowed writes");
        } catch (SecurityException denied) {
            // A clipboard grant is read-only.
        }
    }

    private void expectDenied(Uri uri) throws IOException {
        try (InputStream ignored = getContentResolver().openInputStream(uri)) {
            throw new AssertionError("Image was readable without a clipboard grant");
        } catch (SecurityException | FileNotFoundException denied) {
            // Expected: the nonexported provider requires a grant for this exact URI.
        }
    }

    private static Uri imageUri(String token) {
        return Uri.parse("content://mirror.clipboard.image.content/" + token + ".png");
    }

    private static void require(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }
}
