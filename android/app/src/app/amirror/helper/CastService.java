package app.amirror.helper;

import android.app.Activity;
import android.app.KeyguardManager;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.ServiceInfo;
import android.media.projection.MediaProjection;
import android.media.projection.MediaProjectionManager;
import android.net.Uri;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.IBinder;
import android.os.Looper;
import android.os.PersistableBundle;
import android.os.PowerManager;
import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.util.Arrays;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.TrustManager;

public final class CastService extends Service {
    static final String CONSENT = "consent";
    static final String PAIRING = "pairing";
    static final String CONTROLS = "controls";
    private static final String STOP = "app.amirror.helper.STOP";
    static final String SEND_CLIPBOARD = "app.amirror.helper.SEND_CLIPBOARD";
    private static final String CHANNEL = "screen-sharing";
    private static final int NOTIFICATION_ID = 1;
    private static final long HEARTBEAT_INTERVAL_MS = 5_000;
    private static int currentStatus;
    private static boolean running;
    private static volatile boolean currentControlsActive;
    private static volatile String currentVideoCodec = "jpeg";
    private final Handler main = new Handler(Looper.getMainLooper());
    private final BroadcastReceiver screenState = new BroadcastReceiver() {
        @Override public void onReceive(Context context, Intent intent) {
            if (session == null || intent == null) {
                return;
            }
            String action = intent.getAction();
            if (Intent.ACTION_SCREEN_OFF.equals(action)) {
                session.setLocked(true);
            } else if (Intent.ACTION_USER_PRESENT.equals(action)
                    || (Intent.ACTION_SCREEN_ON.equals(action) && canShare(context))) {
                session.setLocked(false);
            }
        }
    };
    private Session session;

    static int status() { return currentStatus; }
    static boolean isRunning() { return running; }
    static boolean isControlsActive() { return running && currentControlsActive; }
    static String activeVideoCodec() { return currentVideoCodec; }

    static void clearResult() {
        if (!running) {
            currentStatus = 0;
        }
    }

    static boolean canShare(Context context) {
        PowerManager power = context.getSystemService(PowerManager.class);
        KeyguardManager lock = context.getSystemService(KeyguardManager.class);
        return power != null && power.isInteractive() && lock != null
                && !lock.isDeviceLocked() && !lock.isKeyguardLocked();
    }

    @Override public IBinder onBind(Intent intent) { return null; }

    @Override public void onCreate() {
        super.onCreate();
        NotificationManager manager = getSystemService(NotificationManager.class);
        manager.createNotificationChannel(new NotificationChannel(
                CHANNEL, getString(R.string.notification_channel), NotificationManager.IMPORTANCE_LOW));
        IntentFilter filter = new IntentFilter();
        filter.addAction(Intent.ACTION_SCREEN_OFF);
        filter.addAction(Intent.ACTION_SCREEN_ON);
        filter.addAction(Intent.ACTION_USER_PRESENT);
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(screenState, filter, Context.RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(screenState, filter);
        }
    }

    @Override public int onStartCommand(Intent intent, int flags, int start) {
        if (intent != null && SEND_CLIPBOARD.equals(intent.getAction())) {
            if (session != null) {
                enqueueCurrentClipboard(session);
            }
            return START_NOT_STICKY;
        }
        if (intent != null && STOP.equals(intent.getAction())) {
            if (session != null) {
                finish(session, R.string.connection_ended);
            } else {
                stopSelf();
            }
            return START_NOT_STICKY;
        }
        if (session != null) {
            return START_NOT_STICKY;
        }
        Pairing pairing = intent == null ? null : Pairing.parse(intent.getStringExtra(PAIRING));
        Intent consent = intent == null ? null : (Build.VERSION.SDK_INT >= 33
                ? intent.getParcelableExtra(CONSENT, Intent.class) : intent.getParcelableExtra(CONSENT));
        if (pairing == null || consent == null || !canShare(this)) {
            currentStatus = R.string.screen_error;
            stopSelf();
            return START_NOT_STICKY;
        }
        try {
            startForeground(NOTIFICATION_ID, notification(R.string.connecting),
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION);
            MediaProjectionManager manager = getSystemService(MediaProjectionManager.class);
            MediaProjection projection = manager.getMediaProjection(Activity.RESULT_OK, consent);
            if (projection == null) {
                throw new IllegalStateException("Invalid projection consent");
            }
            boolean controlsRequested = intent.getBooleanExtra(CONTROLS, false);
            // H.264 hardware streaming is view-only; when remote controls are requested, use
            // pixel-verified 25fps JPEG so ControlService inspects genuine rendered pixels.
            boolean preferH264 = DeviceIdentity.preferH264(this) && !controlsRequested;
            Object controlGrant = controlsRequested ? ControlService.grant() : null;
            Session next = new Session(pairing, projection, controlsRequested, preferH264, controlGrant,
                    DeviceIdentity.deviceId(this), DeviceIdentity.deviceName());
            session = next;
            running = true;
            currentControlsActive = controlsRequested && controlGrant != null && ControlService.isAvailable();
            currentVideoCodec = preferH264 ? "h264" : "jpeg";
            currentStatus = R.string.connecting;
            new Thread(next::run, "amirror casting connection").start();
        } catch (RuntimeException e) {
            currentStatus = R.string.screen_error;
            stopSelf();
        }
        return START_NOT_STICKY;
    }

    private Notification notification(int status) {
        int flags = PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE;
        PendingIntent open = PendingIntent.getActivity(this, 0,
                new Intent(this, MainActivity.class), flags);
        PendingIntent stop = PendingIntent.getService(this, 1,
                new Intent(this, CastService.class).setAction(STOP), flags);
        PendingIntent sendClip = PendingIntent.getService(this, 2,
                new Intent(this, CastService.class).setAction(SEND_CLIPBOARD), flags);
        return new Notification.Builder(this, CHANNEL)
                .setSmallIcon(R.drawable.helper_mark)
                .setContentTitle(getString(R.string.app_name))
                .setContentText(getString(status))
                .setContentIntent(open)
                .setCategory(Notification.CATEGORY_SERVICE)
                .setOnlyAlertOnce(true)
                .setOngoing(true)
                .addAction(new Notification.Action.Builder(
                        (android.graphics.drawable.Icon) null, getString(R.string.send_clipboard), sendClip).build())
                .addAction(new Notification.Action.Builder(
                        (android.graphics.drawable.Icon) null, getString(R.string.stop), stop).build())
                .build();
    }

    private void enqueueCurrentClipboard(Session activeSession) {
        try {
            ClipboardManager clipboard = getSystemService(ClipboardManager.class);
            if (clipboard == null || !clipboard.hasPrimaryClip()) {
                return;
            }
            ClipData clip = clipboard.getPrimaryClip();
            if (clip == null || clip.getItemCount() == 0) {
                return;
            }
            ClipDescription desc = clip.getDescription();
            PersistableBundle extras = desc == null ? null : desc.getExtras();
            boolean isSensitive = extras != null
                    && extras.getBoolean(ClipboardPacket.EXTRA_IS_SENSITIVE, false);
            if (isSensitive) {
                return;
            }
            ClipData.Item item = clip.getItemAt(0);
            CharSequence text = item.getText();
            if (text != null && text.length() > 0) {
                ClipboardPacket packet = ClipboardPacket.forText(text.toString(), false);
                if (packet != null) {
                    activeSession.queueClipboard(packet);
                }
                return;
            }
            Uri uri = item.getUri();
            if (uri != null && "content".equals(uri.getScheme())) {
                String mime = getContentResolver().getType(uri);
                if (mime != null && mime.toLowerCase().startsWith("image/")) {
                    try (InputStream in = getContentResolver().openInputStream(uri)) {
                        if (in == null) {
                            return;
                        }
                        ByteArrayOutputStream buf = new ByteArrayOutputStream(32 * 1024);
                        byte[] chunk = new byte[16 * 1024];
                        int total = 0;
                        int n;
                        while ((n = in.read(chunk)) > 0) {
                            total += n;
                            if (total > ClipboardPacket.MAX_IMAGE_BYTES) {
                                return;
                            }
                            buf.write(chunk, 0, n);
                        }
                        ClipboardPacket packet = ClipboardPacket.forImage(buf.toByteArray(), false);
                        if (packet != null) {
                            activeSession.queueClipboard(packet);
                        }
                    }
                }
            }
        } catch (IOException | RuntimeException ignored) {
            // Skip unreadable or background-restricted clipboard reads cleanly.
        }
    }

    private void finish(Session closing, int status) {
        if (closing != session) {
            return;
        }
        closing.close();
        session = null;
        running = false;
        currentControlsActive = false;
        currentStatus = status;
        stopForeground(STOP_FOREGROUND_REMOVE);
        stopSelf();
    }

    @Override public void onDestroy() {
        unregisterReceiver(screenState);
        if (session != null) {
            session.close();
            session = null;
            running = false;
            currentStatus = R.string.connection_ended;
        }
        super.onDestroy();
    }

    private final class Session {
        private final Pairing pairing;
        private final MediaProjection projection;
        private final boolean controlsRequested;
        private final boolean preferH264;
        private final Object grant;
        private final String deviceId;
        private final String deviceName;
        private final HandlerThread captureThread;
        private final Handler captureHandler;
        private final FrameSource jpegSource;
        private final H264StreamSource h264Source;
        private final AtomicBoolean usingH264;
        private final Socket transport = new Socket();
        private final AtomicBoolean alive = new AtomicBoolean(true);
        private final AtomicBoolean pendingInput = new AtomicBoolean();
        private final AtomicBoolean pausedForLock = new AtomicBoolean(false);
        private final AtomicBoolean statusDirty = new AtomicBoolean(true);
        private final AtomicLong frameSeq = new AtomicLong(0);
        // Bounded queue with capacity 8 for H.264 config+IDR bursts; drops stale JPEG frames cleanly.
        private final ArrayBlockingQueue<FrameSource.Frame> queue = new ArrayBlockingQueue<>(8);
        private final ArrayBlockingQueue<ClipboardPacket> clipboardQueue = new ArrayBlockingQueue<>(4);
        private volatile FrameSource.Frame presented;

        Session(Pairing pairing, MediaProjection projection, boolean controlsRequested,
                boolean preferH264, Object grant, String deviceId, String deviceName) {
            this.pairing = pairing;
            this.projection = projection;
            this.controlsRequested = controlsRequested;
            this.preferH264 = preferH264;
            this.grant = grant;
            this.deviceId = deviceId;
            this.deviceName = deviceName;
            this.usingH264 = new AtomicBoolean(preferH264);
            captureThread = new HandlerThread("amirror screen projection");
            captureThread.start();
            captureHandler = new Handler(captureThread.getLooper());
            Runnable onStop = () -> main.post(() -> finish(this, R.string.connection_ended));
            jpegSource = new FrameSource(CastService.this, projection, captureHandler, this::offer, onStop);
            h264Source = preferH264
                    ? new H264StreamSource(CastService.this, projection, captureHandler,
                            this::offer, this::fallbackToJpeg, onStop)
                    : null;
        }

        private void fallbackToJpeg(android.hardware.display.VirtualDisplay existingDisplay) {
            if (!alive.get() || !usingH264.compareAndSet(true, false)) {
                if (existingDisplay != null) {
                    existingDisplay.release();
                }
                return;
            }
            queue.clear();
            currentVideoCodec = "jpeg";
            statusDirty.set(true);
            jpegSource.startWithExistingDisplay(existingDisplay);
        }

        void queueClipboard(ClipboardPacket packet) {
            if (alive.get() && packet != null) {
                clipboardQueue.offer(packet);
            }
        }

        void setLocked(boolean locked) {
            if (pausedForLock.getAndSet(locked) != locked) {
                if (locked) {
                    presented = null;
                    queue.clear();
                } else {
                    captureHandler.post(() -> {
                        if (alive.get() && usingH264.get() && h264Source != null) {
                            h264Source.requestSyncFrame();
                        }
                    });
                }
                statusDirty.set(true);
            }
        }

        private void offer(FrameSource.Frame frame) {
            if (frame == null || !alive.get() || pausedForLock.get()) {
                queue.clear();
                presented = null;
                return;
            }
            if (!usingH264.get()) {
                // JPEG frames are independent; always keep only the freshest frame.
                queue.clear();
                queue.offer(frame);
                return;
            }
            // For H.264, never drop SPS/PPS config packets; keep buffer bounded.
            if (!queue.offer(frame)) {
                FrameSource.Frame head = queue.peek();
                VideoPacket.Decoded decoded = head == null ? null : VideoPacket.INSTANCE.decode(head.jpeg);
                if (decoded == null || !decoded.isConfig()) {
                    queue.poll();
                    queue.offer(frame);
                }
            }
        }

        private boolean isFrameCurrent(FrameSource.Frame frame, boolean controls) {
            if (usingH264.get() && h264Source != null) {
                return h264Source.current(frame, controls);
            }
            return jpegSource.current(frame, controls);
        }

        private boolean controlsActiveNow() {
            return !pausedForLock.get() && grant != null && ControlService.isAvailable();
        }

        private String blockedReasonNow() {
            if (pausedForLock.get() || !canShare(CastService.this)) {
                return "locked";
            }
            if (!controlsRequested) {
                return "view_only";
            }
            if (grant == null || !ControlService.isAvailable()) {
                return "accessibility_disabled";
            }
            return "";
        }

        private void sendStatus(DataOutputStream out) throws IOException {
            boolean controlsNow = controlsActiveNow();
            String codecNow = usingH264.get() ? "h264" : "jpeg";
            currentControlsActive = controlsNow;
            currentVideoCodec = codecNow;
            StatusPacket status = new StatusPacket(
                    controlsNow,
                    blockedReasonNow(),
                    deviceId,
                    deviceName,
                    frameSeq.get(),
                    pausedForLock.get() || !canShare(CastService.this),
                    codecNow);
            byte[] encoded = status.encode();
            out.writeInt(encoded.length);
            out.write(encoded);
            out.flush();
            statusDirty.set(false);
        }

        void run() {
            int finalStatus = R.string.connection_error;
            try {
                SSLContext tls = SSLContext.getInstance("TLS");
                tls.init(null, new TrustManager[] {pairing.trustManager()}, null);
                transport.connect(pairing.endpoint, 8_000);
                transport.setSoTimeout(8_000);
                transport.setTcpNoDelay(true);
                String address = pairing.endpoint.getAddress().getHostAddress();
                try (SSLSocket socket = (SSLSocket) tls.getSocketFactory().createSocket(
                        transport, address, pairing.endpoint.getPort(), true)) {
                    String[] protocols = Arrays.stream(socket.getSupportedProtocols())
                            .filter(protocol -> protocol.equals("TLSv1.2") || protocol.equals("TLSv1.3"))
                            .toArray(String[]::new);
                    socket.setEnabledProtocols(protocols);
                    socket.startHandshake();
                    DataOutputStream out = new DataOutputStream(new BufferedOutputStream(socket.getOutputStream()));
                    DataInputStream in = new DataInputStream(new BufferedInputStream(socket.getInputStream()));
                    out.write(pairing.token);
                    out.flush();
                    if (in.read() != 1 || !alive.get()) {
                        finalStatus = R.string.pairing_rejected;
                        return;
                    }
                    finalStatus = R.string.connection_ended;
                    socket.setSoTimeout(0);
                    main.post(() -> {
                        if (session == this) {
                            currentStatus = controlsActiveNow() ? R.string.connected_control : R.string.connected_view;
                            getSystemService(NotificationManager.class).notify(
                                    NOTIFICATION_ID, notification(currentStatus));
                        }
                    });
                    // Announce device identity and exact control capabilities before streaming frames.
                    sendStatus(out);
                    captureHandler.post(() -> {
                        if (alive.get()) {
                            if (usingH264.get() && h264Source != null) {
                                h264Source.start();
                            } else {
                                jpegSource.start();
                            }
                        }
                    });
                    new Thread(() -> readInput(in), "amirror controls receiver").start();
                    shareFrames(out);
                }
            } catch (IOException | GeneralSecurityException | InterruptedException | RuntimeException e) {
                // Connection failures are shown to the phone user without logging credentials.
            } finally {
                Arrays.fill(pairing.token, (byte) 0);
                int status = finalStatus;
                main.post(() -> finish(this, status));
            }
        }

        private void shareFrames(DataOutputStream out) throws IOException, InterruptedException {
            boolean lastControls = controlsActiveNow();
            boolean lastLocked = pausedForLock.get();
            long lastHeartbeat = System.currentTimeMillis();
            while (alive.get()) {
                ClipboardPacket clipPacket = clipboardQueue.poll();
                while (clipPacket != null) {
                    byte[] encoded = clipPacket.encode();
                    out.writeInt(encoded.length);
                    out.write(encoded);
                    out.flush();
                    clipPacket = clipboardQueue.poll();
                }
                FrameSource.Frame frame = queue.poll(250, TimeUnit.MILLISECONDS);
                boolean locked = pausedForLock.get() || !canShare(CastService.this);
                boolean controls = controlsActiveNow();
                long now = System.currentTimeMillis();
                if (locked != lastLocked || controls != lastControls
                        || statusDirty.get() || (now - lastHeartbeat) >= HEARTBEAT_INTERVAL_MS) {
                    lastLocked = locked;
                    lastControls = controls;
                    lastHeartbeat = now;
                    sendStatus(out);
                }
                if (locked || frame == null || !isFrameCurrent(frame, false)) {
                    // Never resend stale frames as fake keepalives.
                    continue;
                }
                frameSeq.incrementAndGet();
                out.writeInt(frame.jpeg.length);
                out.write(frame.jpeg);
                out.flush();
                presented = frame;
            }
        }

        private void readInput(DataInputStream in) {
            try {
                while (alive.get()) {
                    int action = in.readUnsignedByte();
                    if (action == 6) {
                        int length = in.readInt();
                        if (length <= 0 || length > ClipboardPacket.MAX_TEXT_BYTES) {
                            return;
                        }
                        byte[] bytes = new byte[length];
                        in.readFully(bytes);
                        String text = new String(bytes, StandardCharsets.UTF_8);
                        main.post(() -> {
                            try {
                                ClipboardManager clipboard = getSystemService(ClipboardManager.class);
                                if (clipboard != null) {
                                    clipboard.setPrimaryClip(ClipData.newPlainText("amirror", text));
                                }
                            } catch (RuntimeException ignored) { }
                        });
                        continue;
                    }
                    int x0 = in.readInt();
                    int y0 = in.readInt();
                    int x1 = in.readInt();
                    int y1 = in.readInt();
                    if (action < 1 || action > 5 || !coordinate(x0) || !coordinate(y0)
                            || !coordinate(x1) || !coordinate(y1)
                            || (action >= 3 && (x0 != 0 || y0 != 0 || x1 != 0 || y1 != 0))) {
                        return;
                    }
                    if (grant != null && pendingInput.compareAndSet(false, true)) {
                        main.post(() -> {
                            try {
                                FrameSource.Frame frame = presented;
                                if (session == this && frame != null && alive.get() && !pausedForLock.get()
                                        && isFrameCurrent(frame, true) && canShare(CastService.this)) {
                                    ControlService.submit(grant, frame, action, x0, y0, x1, y1);
                                }
                            } finally {
                                pendingInput.set(false);
                            }
                        });
                    }
                }
            } catch (IOException e) {
                // EOF also closes the projection.
            } finally {
                main.post(() -> finish(this, R.string.connection_ended));
            }
        }

        private boolean coordinate(int value) {
            return value >= 0 && value <= 10_000;
        }

        void close() {
            if (!alive.getAndSet(false)) {
                return;
            }
            presented = null;
            queue.clear();
            try {
                transport.close();
            } catch (IOException ignored) { }
            captureHandler.post(() -> {
                if (usingH264.get() && h264Source != null) {
                    h264Source.close(true);
                } else {
                    if (h264Source != null) {
                        h264Source.close(false);
                    }
                    jpegSource.close();
                }
                captureThread.quitSafely();
            });
        }
    }
}
