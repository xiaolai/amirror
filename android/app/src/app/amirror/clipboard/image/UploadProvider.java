package app.amirror.clipboard.image;

import android.graphics.BitmapFactory;
import android.net.Uri;
import android.os.Binder;
import android.os.Bundle;
import android.os.ParcelFileDescriptor;
import android.os.SystemClock;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;
import java.io.ByteArrayOutputStream;
import java.io.FileNotFoundException;
import java.io.IOException;
import java.io.InputStream;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Semaphore;
import java.util.regex.Pattern;

public final class UploadProvider extends ReadOnlyProvider {
    private static final Pattern SHA = Pattern.compile("[0-9a-f]{64}");
    private static final ExecutorService WORKER = Executors.newSingleThreadExecutor();
    private static final Semaphore STREAM = new Semaphore(1);
    private static final String PROTOCOL = "adbmirror-image-v1";
    private static volatile String publishedToken;

    static void didPublish(String token) { publishedToken = token; }

    private static void requireShell() {
        int uid = Binder.getCallingUid();
        if (uid != 2000 && uid != 0) throw new SecurityException("ADB shell required");
    }

    @Override public Bundle call(String method, String token, Bundle extras) {
        requireShell();
        Bundle result = new Bundle();
        if ("protocol".equals(method)) {
            result.putString("mirrorStatus", PROTOCOL);
        } else if ("status".equals(method) && ClipboardStore.validToken(token)) {
            String state = "pending";
            try {
                ClipboardStore.existing(getContext(), token, ".png");
                if (token.equals(publishedToken)) state = "published";
            } catch (FileNotFoundException unavailable) {
                try {
                    ClipboardStore.existing(getContext(), token, ".ready");
                    state = "ready";
                } catch (FileNotFoundException incomplete) {
                    // No complete upload.
                }
            }
            result.putString("mirrorStatus", state);
        }
        return result;
    }

    @Override public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        requireShell();
        List<String> segments = uri.getPathSegments();
        if (!"w".equals(mode) || segments.size() != 2 || !ClipboardStore.validToken(segments.get(0))
                || !SHA.matcher(segments.get(1)).matches() || !STREAM.tryAcquire()) {
            throw new FileNotFoundException();
        }
        try {
            ParcelFileDescriptor[] pipe = ParcelFileDescriptor.createPipe();
            WORKER.execute(() -> receive(pipe[0], segments.get(0), segments.get(1)));
            return pipe[1];
        } catch (IOException failure) {
            STREAM.release();
            throw new FileNotFoundException();
        }
    }

    private void receive(ParcelFileDescriptor descriptor, String token, String expectedHash) {
        try (InputStream input = new ParcelFileDescriptor.AutoCloseInputStream(descriptor)) {
            MessageDigest digest = MessageDigest.getInstance("SHA-256");
            ByteArrayOutputStream bytes = new ByteArrayOutputStream();
            byte[] buffer = new byte[32 * 1024];
            StructPollfd event = new StructPollfd();
            event.fd = descriptor.getFileDescriptor();
            event.events = (short) OsConstants.POLLIN;
            StructPollfd[] events = { event };
            long deadline = SystemClock.elapsedRealtime() + 20_000;
            while (true) {
                long remaining = deadline - SystemClock.elapsedRealtime();
                if (remaining <= 0 || Os.poll(events, (int) remaining) == 0) return;
                int count = input.read(buffer);
                if (count == -1) break;
                if (count > ClipboardStore.MAX_BYTES - bytes.size()) return;
                digest.update(buffer, 0, count);
                bytes.write(buffer, 0, count);
            }
            StringBuilder hash = new StringBuilder(64);
            for (byte value : digest.digest()) {
                hash.append(Character.forDigit((value >>> 4) & 15, 16));
                hash.append(Character.forDigit(value & 15, 16));
            }
            if (!expectedHash.contentEquals(hash)) return;

            byte[] data = bytes.toByteArray();
            BitmapFactory.Options bounds = new BitmapFactory.Options();
            bounds.inJustDecodeBounds = true;
            BitmapFactory.decodeByteArray(data, 0, data.length, bounds);
            if (!ClipboardStore.MIME.equals(bounds.outMimeType)
                    || bounds.outWidth < 1 || bounds.outHeight < 1
                    || bounds.outWidth > 4096 || bounds.outHeight > 4096
                    || (long) bounds.outWidth * bounds.outHeight > 12_000_000) return;
            ClipboardStore.stage(getContext(), token, data);
        } catch (IOException | NoSuchAlgorithmException | ErrnoException failure) {
            // Incomplete transfers never reach the system clipboard.
        } finally {
            STREAM.release();
        }
    }
}
