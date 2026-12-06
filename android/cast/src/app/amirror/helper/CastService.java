package app.amirror.helper;

import android.app.Activity;
import android.app.KeyguardManager;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.ServiceInfo;
import android.media.projection.MediaProjection;
import android.media.projection.MediaProjectionManager;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;
import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.net.Socket;
import java.security.GeneralSecurityException;
import java.util.Arrays;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.TrustManager;

public final class CastService extends Service {
    static final String CONSENT = "consent";
    static final String PAIRING = "pairing";
    static final String CONTROLS = "controls";
    private static final String STOP = "app.amirror.helper.STOP";
    private static final String CHANNEL = "screen-sharing";
    private static final int NOTIFICATION_ID = 1;
    private static int currentStatus;
    private static boolean running;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final BroadcastReceiver screenOff = new BroadcastReceiver() {
        @Override public void onReceive(Context context, Intent intent) {
            if (Intent.ACTION_SCREEN_OFF.equals(intent.getAction()) && session != null) {
                finish(session, R.string.connection_ended);
            }
        }
    };
    private Session session;

    static int status() { return currentStatus; }
    static boolean isRunning() { return running; }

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
        IntentFilter filter = new IntentFilter(Intent.ACTION_SCREEN_OFF);
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(screenOff, filter, Context.RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(screenOff, filter);
        }
    }

    @Override public int onStartCommand(Intent intent, int flags, int start) {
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
            Object controlGrant = intent.getBooleanExtra(CONTROLS, false) ? ControlService.grant() : null;
            Session next = new Session(pairing, projection, controlGrant);
            session = next;
            running = true;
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
        return new Notification.Builder(this, CHANNEL)
                .setSmallIcon(R.drawable.helper_mark)
                .setContentTitle(getString(R.string.app_name))
                .setContentText(getString(status))
                .setContentIntent(open)
                .setCategory(Notification.CATEGORY_SERVICE)
                .setOnlyAlertOnce(true)
                .setOngoing(true)
                .addAction(new Notification.Action.Builder(
                        (android.graphics.drawable.Icon) null, getString(R.string.stop), stop).build())
                .build();
    }

    private void finish(Session closing, int status) {
        if (closing != session) {
            return;
        }
        closing.close();
        session = null;
        running = false;
        currentStatus = status;
        stopForeground(STOP_FOREGROUND_REMOVE);
        stopSelf();
    }

    @Override public void onDestroy() {
        unregisterReceiver(screenOff);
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
        private final Object grant;
        private final HandlerThread captureThread;
        private final Handler captureHandler;
        private final FrameSource frames;
        private final Socket transport = new Socket();
        private final AtomicBoolean alive = new AtomicBoolean(true);
        private final AtomicBoolean pendingInput = new AtomicBoolean();
        private final ArrayBlockingQueue<FrameSource.Frame> queue = new ArrayBlockingQueue<>(1);
        private volatile FrameSource.Frame presented;

        Session(Pairing pairing, MediaProjection projection, Object grant) {
            this.pairing = pairing;
            this.projection = projection;
            this.grant = grant;
            captureThread = new HandlerThread("amirror screen projection");
            captureThread.start();
            captureHandler = new Handler(captureThread.getLooper());
            frames = new FrameSource(CastService.this, projection, captureHandler,
                    this::offer, () -> main.post(() -> finish(this, R.string.connection_ended)));
        }

        private void offer(FrameSource.Frame frame) {
            queue.poll();
            if (frame != null && alive.get()) {
                queue.offer(frame);
            } else {
                presented = null;
            }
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
                            currentStatus = grant == null ? R.string.connected_view : R.string.connected_control;
                            getSystemService(NotificationManager.class).notify(
                                    NOTIFICATION_ID, notification(currentStatus));
                        }
                    });
                    captureHandler.post(() -> {
                        if (alive.get()) {
                            frames.start();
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
            while (alive.get()) {
                FrameSource.Frame frame = queue.poll(2, TimeUnit.SECONDS);
                if (!canShare(CastService.this)) {
                    return;
                }
                if (frame == null) {
                    frame = presented;
                }
                if (frame == null || !frames.current(frame, false)) {
                    continue;
                }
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
                                if (session == this && frame != null && alive.get()
                                        && frames.current(frame, true) && canShare(CastService.this)) {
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
                frames.close();
                captureThread.quitSafely();
            });
        }
    }
}
