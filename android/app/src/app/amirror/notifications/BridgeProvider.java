package app.amirror.notifications;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.database.Cursor;
import android.net.Uri;
import android.os.Binder;
import android.os.Build;
import android.os.ParcelFileDescriptor;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;
import android.os.SystemClock;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.FileNotFoundException;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.TreeMap;
import java.util.UUID;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

public final class BridgeProvider extends ContentProvider {
    private static final int SHELL_UID = 2000;
    private static final int REPLY_BYTES = 4096;
    private static final int REPLY_TIMEOUT_MS = 3000;
    private static final String UUID_PATTERN = "[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}";
    private static final String PACKAGE_PATTERN = "[A-Za-z0-9_]+(\\.[A-Za-z0-9_]+)*";
    private String instance;
    private final ThreadPoolExecutor replies = new ThreadPoolExecutor(1, 1, 10, TimeUnit.SECONDS,
            new ArrayBlockingQueue<>(2));

    @Override public boolean onCreate() {
        var preferences = getContext().getSharedPreferences("bridge", Context.MODE_PRIVATE);
        instance = preferences.getString("instance", "");
        if (!validID(instance)) {
            instance = UUID.randomUUID().toString();
            if (!preferences.edit().putString("instance", instance).commit()) return false;
        }
        replies.allowCoreThreadTimeOut(true);
        return true;
    }

    @Override public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        if (Build.VERSION.SDK_INT < 31) throw unavailable();
        if (Binder.getCallingUid() != SHELL_UID) throw new SecurityException("ADB shell required");
        List<String> path = uri.getPathSegments();
        if (path.isEmpty() || !path.get(0).equals("v2")) throw unavailable();

        // All system queries below run as the companion, after authenticating the caller.
        boolean catalog = path.size() == 2 && path.get(1).equals("catalog");
        if (!catalog) {
            if (path.size() < 3 || !instance.equals(path.get(1))) throw unavailable();
            path = path.subList(1, path.size());
        }
        long identity = Binder.clearCallingIdentity();
        try {
            if ("w".equals(mode) && path.size() == 4 && path.get(1).equals("reply")
                    && validID(path.get(2)) && validID(path.get(3))) {
                return replyPipe(path.get(2), path.get(3));
            }
            if (!"r".equals(mode)) throw unavailable();
            byte[] payload = read(path).toString().getBytes(StandardCharsets.UTF_8);
            return openPipeHelper(uri, "application/json", null, payload, (fd, u, mime, opts, bytes) -> {
                try (var output = new ParcelFileDescriptor.AutoCloseOutputStream(fd)) {
                    output.write(bytes);
                } catch (IOException ignored) {
                    // The host disconnected.
                }
            });
        } catch (IOException | JSONException | RejectedExecutionException e) {
            throw unavailable();
        } finally {
            Binder.restoreCallingIdentity(identity);
        }
    }

    private JSONObject read(List<String> path) throws IOException, JSONException {
        Context context = getContext();
        if (path.size() == 2 && path.get(1).equals("catalog")) {
            return MirrorListener.accessStatus(context).put("instance", instance).put("apps", apps(context));
        }
        if (path.size() >= 3 && validID(path.get(2))) {
            String id = path.get(2);
            if (path.size() == 3 && path.get(1).equals("pause")) {
                MirrorListener.pause(id);
                return new JSONObject();
            }
            if (path.size() == 4 && path.get(1).equals("recipient") && validID(path.get(3))) {
                return MirrorListener.recipient(context, id, path.get(3));
            }
            if (path.size() == 4 && path.get(1).equals("result") && validID(path.get(3))) {
                return new JSONObject().put("status", MirrorListener.result(context, id, path.get(3)));
            }
            if (path.size() == 5 && path.get(1).equals("poll")
                    && (path.get(3).equals("0") || path.get(3).equals("1"))) {
                String allowed = path.get(4);
                Set<String> packages = allowed.equals("-") ? java.util.Collections.emptySet()
                        : new HashSet<>(Arrays.asList(allowed.split(",", -1)));
                if (allowed.length() > 24000 || packages.size() > 128
                        || packages.stream().anyMatch(name -> !name.matches(PACKAGE_PATTERN))) throw unavailable();
                return MirrorListener.poll(context, id, packages, path.get(3).equals("1"));
            }
        }
        throw unavailable();
    }

    private JSONArray apps(Context context) throws JSONException {
        var intent = new Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER);
        PackageManager manager = context.getPackageManager();
        var labels = new TreeMap<String, String>();
        for (ResolveInfo match : manager.queryIntentActivities(intent, 0)) {
            String name = match.activityInfo.packageName;
            if (name.equals(context.getPackageName())) continue;
            var label = match.activityInfo.applicationInfo.loadLabel(manager).toString();
            labels.put(name, label.substring(0, Math.min(label.length(), 120)));
        }
        var result = new JSONArray();
        for (var app : labels.entrySet()) {
            result.put(new JSONObject().put("id", app.getKey()).put("name", app.getValue()));
        }
        return result;
    }

    private ParcelFileDescriptor replyPipe(String session, String token) throws IOException {
        ParcelFileDescriptor[] pipe = ParcelFileDescriptor.createPipe();
        try {
            replies.execute(() -> readReply(pipe[0], session, token));
            return pipe[1];
        } catch (RejectedExecutionException e) {
            pipe[0].close();
            pipe[1].close();
            throw e;
        }
    }

    private void readReply(ParcelFileDescriptor fd, String session, String token) {
        try (fd) {
            var bytes = new ByteArrayOutputStream();
            var poll = new StructPollfd();
            poll.fd = fd.getFileDescriptor();
            poll.events = (short) (OsConstants.POLLIN | OsConstants.POLLHUP);
            byte[] chunk = new byte[1024];
            long deadline = SystemClock.elapsedRealtime() + REPLY_TIMEOUT_MS;
            while (bytes.size() <= REPLY_BYTES) {
                int remaining = (int) (deadline - SystemClock.elapsedRealtime());
                if (remaining <= 0 || Os.poll(new StructPollfd[]{poll}, remaining) == 0) return;
                int count = Os.read(poll.fd, chunk, 0, chunk.length);
                if (count == 0) {
                    if (bytes.size() == 0) return;
                    String text = StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(bytes.toByteArray())).toString();
                    if (!text.trim().isEmpty()) MirrorListener.reply(getContext(), session, token, text);
                    return;
                }
                bytes.write(chunk, 0, count);
            }
        } catch (IOException | ErrnoException ignored) {
            // An incomplete reply is discarded.
        }
    }

    private static boolean validID(String id) { return id.matches(UUID_PATTERN); }
    private static FileNotFoundException unavailable() { return new FileNotFoundException("Bridge unavailable"); }

    @Override public String getType(Uri uri) { return null; }
    @Override public Cursor query(Uri uri, String[] p, String s, String[] args, String sort) { throw unsupported(); }
    @Override public Uri insert(Uri uri, ContentValues values) { throw unsupported(); }
    @Override public int update(Uri uri, ContentValues values, String s, String[] args) { throw unsupported(); }
    @Override public int delete(Uri uri, String s, String[] args) { throw unsupported(); }
    private static UnsupportedOperationException unsupported() { return new UnsupportedOperationException(); }
}
