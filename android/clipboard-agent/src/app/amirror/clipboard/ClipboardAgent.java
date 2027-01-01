package app.amirror.clipboard;

import android.content.AttributionSource;
import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.ContentResolver;
import android.content.Context;
import android.content.ContextWrapper;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.net.Uri;
import android.os.Binder;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.IInterface;
import android.os.Looper;
import android.os.Parcel;
import android.os.PersistableBundle;
import android.os.Process;
import android.os.RemoteException;
import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Lightweight persistent UID-2000 (shell) clipboard bridge for Universal Clipboard Sharing.
 * Runs via app_process over a single adb-forwarded localabstract socket even when no mirror is open.
 */
public final class ClipboardAgent {
    private static final String SHELL_PACKAGE = "com.android.shell";
    private final String socketName;
    private final boolean allowImages;
    private final AtomicBoolean running = new AtomicBoolean(true);
    private final Object writeLock = new Object();
    private volatile DataOutputStream activeOut;
    private volatile String lastAppliedHash = "";
    private volatile long lastAppliedTimeMs;
    private volatile String lastForwardedHash = "";
    private Object iClipboard;
    private ClipboardManager shellClipboard;
    private Context systemContext;
    private Handler mainHandler;

    private ClipboardAgent(String socketName, boolean allowImages) {
        this.socketName = socketName;
        this.allowImages = allowImages;
    }

    public static void main(String[] args) {
        if (args.length < 1 || args[0].isEmpty()) {
            System.err.println("Usage: ClipboardAgent <socket-name> [images]");
            System.exit(2);
        }
        boolean images = args.length >= 2 && "images".equals(args[1]);
        Looper.prepareMainLooper();
        ClipboardAgent agent = new ClipboardAgent(args[0], images);
        agent.start();
    }

    private void start() {
        systemContext = obtainSystemContext();
        shellClipboard = openShellClipboard(systemContext);
        try {
            iClipboard = obtainIClipboard();
        } catch (Throwable t) {
            if (shellClipboard == null) {
                System.err.println("ClipboardAgent init failed: " + t.getMessage());
                System.exit(1);
                return;
            }
        }
        // Remember the clip already on the phone so connecting does not clobber the Mac.
        // Later changes, including ones the listener misses, are forwarded by the poll.
        rememberCurrentClip();
        boolean listening = false;
        if (shellClipboard != null) {
            try {
                shellClipboard.addPrimaryClipChangedListener(this::onPrimaryClipChanged);
                listening = true;
            } catch (Throwable ignored) {
                // Fall back to direct IClipboard listener registration below.
            }
        }
        if (!listening && iClipboard != null) {
            try {
                registerPrimaryClipListener();
                listening = true;
            } catch (Throwable t) {
                // Android 10+ rejects some listener signatures. Polling still reads as shell.
                System.err.println("Clipboard listener unavailable, polling instead: " + t.getMessage());
            }
        }

        mainHandler = new Handler(Looper.getMainLooper());
        mainHandler.postDelayed(this::pollClipboard, 750);

        Thread serverThread = new Thread(this::serveLoop, "amirror-clipboard-server");
        serverThread.setDaemon(true);
        serverThread.start();
        Looper.loop();
    }

    private void pollClipboard() {
        if (!running.get()) {
            return;
        }
        try {
            publishClip(getPrimaryClip(), false);
        } catch (Throwable ignored) {
            // A transient binder failure must not stop the bridge.
        }
        if (running.get() && mainHandler != null) {
            mainHandler.postDelayed(this::pollClipboard, 750);
        }
    }

    private void rememberCurrentClip() {
        try {
            ClipData clip = getPrimaryClip();
            String text = textOf(clip);
            if (text != null) {
                lastForwardedHash = ClipboardPrivacyFilter.sha256Hex(text.getBytes(StandardCharsets.UTF_8));
            }
        } catch (Throwable ignored) {
            // The next poll or listener event establishes the baseline.
        }
    }

    private void serveLoop() {
        // One dropped Mac connection must not kill the process. The host
        // reconnects to this same local socket; exiting here used to leave
        // the Mac holding a dead bridge until the device list changed.
        LocalServerSocket server = null;
        try {
            server = new LocalServerSocket(socketName);
            while (running.get()) {
                try (LocalSocket client = server.accept()) {
                    int uid = client.getPeerCredentials().getUid();
                    if (uid != Process.SHELL_UID && uid != 0) {
                        try { client.close(); } catch (IOException ignored) {}
                        continue;
                    }
                    DataInputStream in = new DataInputStream(new BufferedInputStream(client.getInputStream()));
                    DataOutputStream out = new DataOutputStream(new BufferedOutputStream(client.getOutputStream()));
                    activeOut = out;
                    while (running.get()) {
                        ClipboardWireCodec.Frame frame = ClipboardWireCodec.read(in);
                        handleIncomingFrame(frame, out);
                    }
                } catch (IOException ignored) {
                    activeOut = null;
                    if (!running.get()) {
                        break;
                    }
                    try {
                        Thread.sleep(50);
                    } catch (InterruptedException interrupted) {
                        break;
                    }
                }
            }
        } catch (IOException ignored) {
            // The abstract socket name is already taken, or the host stopped us.
        } finally {
            running.set(false);
            activeOut = null;
            if (server != null) {
                try {
                    server.close();
                } catch (IOException ignored) {
                    // Closing a failed server socket is best-effort.
                }
            }
        }
    }

    private void handleIncomingFrame(ClipboardWireCodec.Frame frame, DataOutputStream out) throws IOException {
        switch (frame.type) {
            case ClipboardWireCodec.TYPE_TEXT: {
                String text = frame.text();
                boolean ok = setPrimaryText(text);
                synchronized (writeLock) {
                    ClipboardWireCodec.writeAck(out, ok);
                }
                break;
            }
            case ClipboardWireCodec.TYPE_URI_CLIP: {
                String uriString = frame.text();
                boolean ok = setPrimaryUri(uriString);
                synchronized (writeLock) {
                    ClipboardWireCodec.writeAck(out, ok);
                }
                break;
            }
            case ClipboardWireCodec.TYPE_PING: {
                synchronized (writeLock) {
                    ClipboardWireCodec.write(out, ClipboardWireCodec.TYPE_PING, null);
                }
                break;
            }
            default:
                break;
        }
    }

    private void onPrimaryClipChanged() {
        publishClip(getPrimaryClip(), true);
    }

    private void publishClip(ClipData clip, boolean includeImages) {
        if (activeOut == null || !running.get() || clip == null || clip.getItemCount() == 0) {
            return;
        }
        try {
            ClipDescription desc = clip.getDescription();
            if (desc == null) {
                return;
            }
            PersistableBundle extras = desc.getExtras();
            boolean isSensitive = extras != null
                    && extras.getBoolean(ClipboardPrivacyFilter.EXTRA_IS_SENSITIVE, false);
            if (isSensitive) {
                return;
            }

            ClipData.Item item = clip.getItemAt(0);
            CharSequence text = item.getText();
            if (text != null && text.length() > 0) {
                byte[] utf8 = text.toString().getBytes(StandardCharsets.UTF_8);
                if (!ClipboardPrivacyFilter.shouldForwardText(false, utf8)) {
                    return;
                }
                String hash = ClipboardPrivacyFilter.sha256Hex(utf8);
                if (isSelfEcho(hash) || hash.equals(lastForwardedHash)) {
                    return;
                }
                synchronized (writeLock) {
                    if (hash.equals(lastForwardedHash) || activeOut == null) {
                        return;
                    }
                    ClipboardWireCodec.write(activeOut, ClipboardWireCodec.TYPE_TEXT, utf8);
                    lastForwardedHash = hash;
                }
                return;
            }
            if (!includeImages) {
                return;
            }

            Uri uri = item.getUri();
            if (allowImages && uri != null && "content".equals(uri.getScheme())) {
                String authority = uri.getAuthority();
                if ("app.amirror.clipboard.content".equals(authority)
                        || "mirror.clipboard.image.content".equals(authority)
                        || "mirror.clipboard.image.provider".equals(authority)) {
                    return;
                }
                String mime = firstImageMime(desc);
                if (mime == null && systemContext != null) {
                    mime = systemContext.getContentResolver().getType(uri);
                }
                byte[] imageBytes = readBoundedUri(uri);
                if (imageBytes == null
                        || !ClipboardPrivacyFilter.shouldForwardImage(false, mime, imageBytes.length, true)) {
                    return;
                }
                String hash = ClipboardPrivacyFilter.sha256Hex(imageBytes);
                if (isSelfEcho(hash) || hash.equals(lastForwardedHash)) {
                    return;
                }
                synchronized (writeLock) {
                    if (hash.equals(lastForwardedHash) || activeOut == null) {
                        return;
                    }
                    ClipboardWireCodec.writeImage(activeOut, imageBytes);
                    lastForwardedHash = hash;
                }
            }
        } catch (Throwable ignored) {
            // Never crash agent on transient binder or content-provider errors.
        }
    }

    private boolean isSelfEcho(String hash) {
        return hash.equals(lastAppliedHash) && (System.currentTimeMillis() - lastAppliedTimeMs) < 2500;
    }

    private static String firstImageMime(ClipDescription desc) {
        for (int i = 0; i < desc.getMimeTypeCount(); i++) {
            String mime = desc.getMimeType(i);
            if (mime != null && mime.toLowerCase().startsWith("image/")) {
                return mime;
            }
        }
        return null;
    }

    private byte[] readBoundedUri(Uri uri) {
        if (systemContext == null) {
            return null;
        }
        ContentResolver resolver = systemContext.getContentResolver();
        try (InputStream in = resolver.openInputStream(uri)) {
            if (in == null) {
                return null;
            }
            ByteArrayOutputStream out = new ByteArrayOutputStream(32 * 1024);
            byte[] buf = new byte[16 * 1024];
            int total = 0;
            int read;
            while ((read = in.read(buf)) > 0) {
                total += read;
                if (total > ClipboardWireCodec.MAX_IMAGE_BYTES) {
                    return null;
                }
                out.write(buf, 0, read);
            }
            return out.toByteArray();
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static String textOf(ClipData clip) {
        if (clip == null || clip.getItemCount() == 0) {
            return null;
        }
        CharSequence text = clip.getItemAt(0).getText();
        if (text == null || text.length() == 0) {
            return null;
        }
        return text.toString();
    }

    private boolean setPrimaryText(String text) {
        try {
            byte[] utf8 = text.getBytes(StandardCharsets.UTF_8);
            String hash = ClipboardPrivacyFilter.sha256Hex(utf8);
            lastAppliedHash = hash;
            lastAppliedTimeMs = System.currentTimeMillis();
            // This clip came from the Mac. Do not stream it straight back.
            lastForwardedHash = hash;
            ClipData clip = ClipData.newPlainText("amirror", text);
            return invokeSetPrimaryClip(clip);
        } catch (Throwable ignored) {
            return false;
        }
    }

    private boolean setPrimaryUri(String uriString) {
        try {
            Uri uri = Uri.parse(uriString);
            if (!"content".equals(uri.getScheme())) {
                return false;
            }
            ClipData clip = new ClipData("amirror image", new String[] {"image/png"}, new ClipData.Item(uri));
            lastAppliedTimeMs = System.currentTimeMillis();
            return invokeSetPrimaryClip(clip);
        } catch (Throwable ignored) {
            return false;
        }
    }

    private static Object obtainIClipboard() throws Exception {
        Class<?> serviceManager = Class.forName("android.os.ServiceManager");
        IBinder binder = (IBinder) serviceManager.getMethod("getService", String.class).invoke(null, "clipboard");
        if (binder == null) {
            throw new IllegalStateException("Clipboard service unavailable");
        }
        Class<?> stub = Class.forName("android.content.IClipboard$Stub");
        return stub.getMethod("asInterface", IBinder.class).invoke(null, binder);
    }

    private static Context obtainSystemContext() {
        try {
            Class<?> activityThread = Class.forName("android.app.ActivityThread");
            Object thread = activityThread.getMethod("systemMain").invoke(null);
            return (Context) activityThread.getMethod("getSystemContext").invoke(thread);
        } catch (Throwable ignored) {
            return null;
        }
    }

    private ClipboardManager openShellClipboard(Context base) {
        if (base == null) {
            return null;
        }
        try {
            // AttributionSource exists only on Android 12+. Loading that subclass on older
            // devices would fail verification, so it is touched only when the API is present.
            Context shell = Build.VERSION.SDK_INT >= 31
                    ? new ShellAttributionContext(base) : new ShellPackageContext(base);
            Object service = shell.getSystemService(Context.CLIPBOARD_SERVICE);
            if (service instanceof ClipboardManager) {
                return (ClipboardManager) service;
            }
        } catch (Throwable ignored) {
            // Fall back to the IClipboard binder below.
        }
        return null;
    }

    private void registerPrimaryClipListener() throws Exception {
        final String descriptor = "android.content.IOnPrimaryClipChangedListener";
        Class<?> listenerInterface = Class.forName(descriptor);
        final Binder listenerBinder = new Binder() {
            @Override
            protected boolean onTransact(int code, Parcel data, Parcel reply, int flags) throws RemoteException {
                if (code == INTERFACE_TRANSACTION) {
                    if (reply != null) {
                        reply.writeString(descriptor);
                    }
                    return true;
                }
                if (code == FIRST_CALL_TRANSACTION) {
                    data.enforceInterface(descriptor);
                    onPrimaryClipChanged();
                    if (reply != null && (flags & FLAG_ONEWAY) == 0) {
                        reply.writeNoException();
                    }
                    return true;
                }
                return super.onTransact(code, data, reply, flags);
            }
        };
        Object proxy = Proxy.newProxyInstance(
                listenerInterface.getClassLoader(),
                new Class<?>[] {listenerInterface},
                (p, method, args) -> {
                    String name = method.getName();
                    if ("dispatchPrimaryClipChanged".equals(name)) {
                        onPrimaryClipChanged();
                        return null;
                    }
                    if ("asBinder".equals(name)) {
                        return listenerBinder;
                    }
                    return null;
                });
        if (proxy instanceof IInterface) {
            listenerBinder.attachInterface((IInterface) proxy, descriptor);
        }
        invokeClipboard(ClipboardBinderPlan.Operation.LISTEN, "addPrimaryClipChangedListener", proxy, null);
    }

    private ClipData getPrimaryClip() {
        // Android 17 has no `cmd clipboard` shell command. ClipboardManager on a
        // shell context can pass DEVICE_ID_INVALID and skip the keyguard check,
        // so API 37 reads go through IClipboard with device id 0 first.
        if (Build.VERSION.SDK_INT >= 37 && iClipboard != null) {
            try {
                return (ClipData) invokeClipboard(ClipboardBinderPlan.Operation.GET, "getPrimaryClip", null, null);
            } catch (Throwable ignored) {
                // Fall through to ClipboardManager when the binder call itself fails.
            }
        }
        if (shellClipboard != null) {
            try {
                return shellClipboard.getPrimaryClip();
            } catch (Throwable ignored) {
                // Fall back to direct IClipboard binder when shell context cannot read.
            }
        }
        if (Build.VERSION.SDK_INT >= 37 || iClipboard == null) {
            return null;
        }
        try {
            return (ClipData) invokeClipboard(ClipboardBinderPlan.Operation.GET, "getPrimaryClip", null, null);
        } catch (Throwable ignored) {
            return null;
        }
    }

    private boolean invokeSetPrimaryClip(ClipData clip) {
        if (Build.VERSION.SDK_INT >= 37 && iClipboard != null) {
            try {
                invokeClipboard(ClipboardBinderPlan.Operation.SET, "setPrimaryClip", null, clip);
                return true;
            } catch (Throwable ignored) {
                // ClipboardManager is the fallback when the binder write fails.
            }
        }
        if (shellClipboard != null) {
            try {
                shellClipboard.setPrimaryClip(clip);
                return true;
            } catch (Throwable ignored) {
                // Fall back to direct IClipboard binder when shell context cannot write.
            }
        }
        if (iClipboard == null) {
            return false;
        }
        try {
            invokeClipboard(ClipboardBinderPlan.Operation.SET, "setPrimaryClip", null, clip);
            return true;
        } catch (Throwable ignored) {
            return false;
        }
    }

    private Object invokeClipboard(ClipboardBinderPlan.Operation operation, String name,
                                   Object listener, ClipData clip) throws Exception {
        List<Method> methods = new ArrayList<>();
        for (Method method : iClipboard.getClass().getMethods()) {
            if (name.equals(method.getName()) && ClipboardBinderPlan.score(operation, typeNames(method)) > 0) {
                methods.add(method);
            }
        }
        methods.sort(Comparator.comparingInt((Method method) -> ClipboardBinderPlan.score(operation, typeNames(method))).reversed());
        Throwable last = null;
        for (Method method : methods) {
            String[] roles = ClipboardBinderPlan.argumentRoles(operation, typeNames(method));
            if (roles.length != method.getParameterCount()) {
                continue;
            }
            Object[] args = new Object[roles.length];
            for (int i = 0; i < roles.length; i++) {
                switch (roles[i]) {
                    case "clip":
                        args[i] = clip;
                        break;
                    case "listener":
                        args[i] = listener;
                        break;
                    case "package":
                        args[i] = SHELL_PACKAGE;
                        break;
                    case "attribution":
                        args[i] = null;
                        break;
                    case "user":
                        args[i] = 0;
                        break;
                    case "device":
                        args[i] = ClipboardBinderPlan.DEFAULT_DEVICE_ID;
                        break;
                    default:
                        throw new IllegalArgumentException(roles[i]);
                }
            }
            try {
                return method.invoke(iClipboard, args);
            } catch (Throwable error) {
                last = error;
            }
        }
        if (last instanceof Exception) {
            throw (Exception) last;
        }
        throw new IllegalStateException("No usable " + name + " overload");
    }

    private static String[] typeNames(Method method) {
        Class<?>[] params = method.getParameterTypes();
        String[] names = new String[params.length];
        for (int i = 0; i < params.length; i++) {
            Class<?> type = params[i];
            if (type == int.class) {
                names[i] = "int";
            } else if (type == String.class) {
                names[i] = "String";
            } else if (ClipData.class.isAssignableFrom(type)) {
                names[i] = "ClipData";
            } else if (type.isInterface()) {
                names[i] = "IOnPrimaryClipChangedListener";
            } else {
                names[i] = type.getSimpleName();
            }
        }
        return names;
    }

    /** Package name shell sees, without Android 12 attribution types. */
    private static class ShellPackageContext extends ContextWrapper {
        ShellPackageContext(Context base) {
            super(base);
        }

        @Override public String getPackageName() { return SHELL_PACKAGE; }
        @Override public String getOpPackageName() { return SHELL_PACKAGE; }
        @Override public Context getApplicationContext() { return this; }

        @Override public Object getSystemService(String name) {
            Object service = super.getSystemService(name);
            if (service != null && Context.CLIPBOARD_SERVICE.equals(name)) {
                try {
                    Field field = service.getClass().getDeclaredField("mContext");
                    field.setAccessible(true);
                    field.set(service, this);
                } catch (Throwable ignored) {
                    // The service still uses the system context's package name.
                }
            }
            return service;
        }
    }

    /** Loaded only on API 31+ so older devices never resolve AttributionSource. */
    private static final class ShellAttributionContext extends ShellPackageContext {
        ShellAttributionContext(Context base) {
            super(base);
        }

        @Override public AttributionSource getAttributionSource() {
            return new AttributionSource.Builder(Process.SHELL_UID).setPackageName(SHELL_PACKAGE).build();
        }
    }
}
