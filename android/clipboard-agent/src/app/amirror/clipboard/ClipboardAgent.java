package app.amirror.clipboard;

import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ContentResolver;
import android.content.Context;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.net.Uri;
import android.os.Binder;
import android.os.Build;
import android.os.IBinder;
import android.os.IInterface;
import android.os.Looper;
import android.os.Parcel;
import android.os.PersistableBundle;
import android.os.RemoteException;
import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.nio.charset.StandardCharsets;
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
    private Object iClipboard;
    private Context systemContext;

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
        try {
            iClipboard = obtainIClipboard();
            systemContext = obtainSystemContext();
            registerPrimaryClipListener();
        } catch (Throwable t) {
            System.err.println("ClipboardAgent init failed: " + t.getMessage());
            System.exit(1);
            return;
        }

        Thread serverThread = new Thread(this::serveLoop, "amirror-clipboard-server");
        serverThread.setDaemon(true);
        serverThread.start();
        Looper.loop();
    }

    private void serveLoop() {
        try (LocalServerSocket server = new LocalServerSocket(socketName)) {
            try (LocalSocket client = server.accept()) {
                DataInputStream in = new DataInputStream(new BufferedInputStream(client.getInputStream()));
                DataOutputStream out = new DataOutputStream(new BufferedOutputStream(client.getOutputStream()));
                activeOut = out;
                while (running.get()) {
                    ClipboardWireCodec.Frame frame = ClipboardWireCodec.read(in);
                    handleIncomingFrame(frame, out);
                }
            }
        } catch (IOException ignored) {
            // Host disconnected or closed tunnel; exit cleanly.
        } finally {
            running.set(false);
            activeOut = null;
            System.exit(0);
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
        DataOutputStream out = activeOut;
        if (out == null || !running.get()) {
            return;
        }
        try {
            ClipData clip = getPrimaryClip();
            if (clip == null || clip.getItemCount() == 0) {
                return;
            }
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
                if (isSelfEcho(hash)) {
                    return;
                }
                synchronized (writeLock) {
                    ClipboardWireCodec.write(out, ClipboardWireCodec.TYPE_TEXT, utf8);
                }
                return;
            }

            Uri uri = item.getUri();
            if (allowImages && uri != null && "content".equals(uri.getScheme())) {
                if ("mirror.clipboard.image.provider".equals(uri.getAuthority())) {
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
                if (isSelfEcho(hash)) {
                    return;
                }
                synchronized (writeLock) {
                    ClipboardWireCodec.writeImage(out, imageBytes);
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

    private boolean setPrimaryText(String text) {
        try {
            byte[] utf8 = text.getBytes(StandardCharsets.UTF_8);
            lastAppliedHash = ClipboardPrivacyFilter.sha256Hex(utf8);
            lastAppliedTimeMs = System.currentTimeMillis();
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
        for (Method m : iClipboard.getClass().getMethods()) {
            if (!"addPrimaryClipChangedListener".equals(m.getName())) {
                continue;
            }
            Class<?>[] params = m.getParameterTypes();
            try {
                if (params.length == 2) {
                    m.invoke(iClipboard, proxy, SHELL_PACKAGE);
                    return;
                } else if (params.length == 3 && params[2] == int.class) {
                    m.invoke(iClipboard, proxy, SHELL_PACKAGE, 0);
                    return;
                } else if (params.length == 4 && params[2] == String.class) {
                    m.invoke(iClipboard, proxy, SHELL_PACKAGE, null, 0);
                    return;
                } else if (params.length == 5 && params[2] == String.class) {
                    m.invoke(iClipboard, proxy, SHELL_PACKAGE, null, 0, 0);
                    return;
                }
            } catch (Throwable ignored) {
                // Try next overloaded signature across Android 10-16.
            }
        }
        throw new IllegalStateException("Could not register IOnPrimaryClipChangedListener on API " + Build.VERSION.SDK_INT);
    }

    private ClipData getPrimaryClip() {
        for (Method m : iClipboard.getClass().getMethods()) {
            if (!"getPrimaryClip".equals(m.getName())) {
                continue;
            }
            Class<?>[] params = m.getParameterTypes();
            try {
                if (params.length == 1) {
                    return (ClipData) m.invoke(iClipboard, SHELL_PACKAGE);
                } else if (params.length == 2 && params[1] == int.class) {
                    return (ClipData) m.invoke(iClipboard, SHELL_PACKAGE, 0);
                } else if (params.length == 3 && params[1] == String.class) {
                    return (ClipData) m.invoke(iClipboard, SHELL_PACKAGE, null, 0);
                } else if (params.length == 4 && params[1] == String.class) {
                    return (ClipData) m.invoke(iClipboard, SHELL_PACKAGE, null, 0, 0);
                }
            } catch (Throwable ignored) {
            }
        }
        return null;
    }

    private boolean invokeSetPrimaryClip(ClipData clip) {
        for (Method m : iClipboard.getClass().getMethods()) {
            if (!"setPrimaryClip".equals(m.getName())) {
                continue;
            }
            Class<?>[] params = m.getParameterTypes();
            try {
                if (params.length == 2) {
                    m.invoke(iClipboard, clip, SHELL_PACKAGE);
                    return true;
                } else if (params.length == 3 && params[2] == int.class) {
                    m.invoke(iClipboard, clip, SHELL_PACKAGE, 0);
                    return true;
                } else if (params.length == 4 && params[2] == String.class) {
                    m.invoke(iClipboard, clip, SHELL_PACKAGE, null, 0);
                    return true;
                } else if (params.length == 5 && params[2] == String.class) {
                    m.invoke(iClipboard, clip, SHELL_PACKAGE, null, 0, 0);
                    return true;
                }
            } catch (Throwable ignored) {
            }
        }
        return false;
    }
}
