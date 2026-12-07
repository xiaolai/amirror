package app.amirror.helper;

import android.Manifest;
import android.app.Activity;
import android.app.KeyguardManager;
import android.content.ActivityNotFoundException;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.media.projection.MediaProjectionConfig;
import android.media.projection.MediaProjectionManager;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.SystemClock;
import android.provider.Settings;
import android.view.Gravity;
import android.view.View;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.Switch;
import android.widget.TextView;

public final class MainActivity extends Activity {
    private static final int CAMERA = 1;
    private static final int SCAN = 2;
    private static final int PROJECT = 3;
    // Mac codes are valid for at most two minutes. The scan time is an upper bound.
    private static final long PAIRING_LIFETIME_MS = 120_000;
    private Form form;
    private LinearLayout content;
    private int renderedStatus;
    private boolean renderedControls;
    private final Runnable refresh = new Runnable() {
        @Override public void run() {
            int status = CastService.status();
            boolean controls = ControlService.isAvailable();
            if (renderedStatus != status || renderedControls != controls || pairingExpired()) {
                render();
            }
            content.postDelayed(this, 350);
        }
    };

    private static final class Form {
        String qr;
        long scannedAt;
        boolean controls;
        boolean asking;
        int message;
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        Object retained = getLastNonConfigurationInstance();
        if (retained instanceof Form) {
            form = (Form) retained;
        } else {
            form = new Form();
            form.controls = DeviceIdentity.controlsOptIn(this);
        }
        FrameLayout safe = new FrameLayout(this);
        ScrollView scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        safe.addView(scroll);
        FrameLayout center = new FrameLayout(this);
        scroll.addView(center);
        content = new LinearLayout(this);
        content.setOrientation(LinearLayout.VERTICAL);
        content.setPadding(dp(24), dp(32), dp(24), dp(28));
        center.addView(content, new FrameLayout.LayoutParams(
                Math.min(getResources().getDisplayMetrics().widthPixels, dp(560)),
                FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.TOP | Gravity.CENTER_HORIZONTAL));
        ScreenLayout.safeArea(this, safe);
        setContentView(safe);
        render();
    }

    @Override public Object onRetainNonConfigurationInstance() {
        return form;
    }

    @Override protected void onResume() {
        super.onResume();
        render();
        content.postDelayed(refresh, 350);
    }

    @Override protected void onPause() {
        content.removeCallbacks(refresh);
        super.onPause();
    }

    private int dp(int value) {
        return ScreenLayout.dp(this, value);
    }

    private void render() {
        if (pairingExpired()) {
            form.qr = null;
            form.message = R.string.pairing_expired;
        }
        renderedStatus = CastService.status();
        renderedControls = ControlService.isAvailable();
        content.removeAllViews();
        TextView title = new TextView(this);
        title.setText(R.string.app_name);
        title.setTextSize(32);
        title.setAccessibilityHeading(true);
        add(title, 0);

        if (CastService.isRunning()) {
            int status = renderedStatus;
            if (status == R.string.connected_control && !renderedControls) {
                status = R.string.connected_view;
            }
            message(status, 16);
            add(ScreenLayout.button(this, R.string.send_clipboard, v -> startService(
                    new Intent(this, CastService.class).setAction(CastService.SEND_CLIPBOARD))), 16);
            add(ScreenLayout.button(this, R.string.stop, v -> stopService(
                    new Intent(this, CastService.class))), 12);
            return;
        }
        if (form.qr == null) {
            message(R.string.intro, 16);
            renderReadinessCard();
            int status = form.message != 0 ? form.message : renderedStatus;
            if (status != 0) {
                message(status, 12);
            }
            add(ScreenLayout.button(this, R.string.scan, v -> scan()), 20);
            return;
        }
        message(R.string.ready_to_share, 16);
        Switch controls = new Switch(this);
        controls.setMinHeight(dp(48));
        controls.setText(R.string.control_toggle);
        controls.setEnabled(renderedControls && !form.asking);
        controls.setChecked(renderedControls && form.controls);
        controls.setOnCheckedChangeListener((view, checked) -> {
            form.controls = checked;
            DeviceIdentity.setControlsOptIn(this, checked);
        });
        add(controls, 20);
        message(R.string.control_support, 8);
        if (!renderedControls) {
            renderRestrictedSettingsGuide();
        }
        if (form.message != 0) {
            message(form.message, 12);
        }
        View share = ScreenLayout.button(this, R.string.share, v -> requestProjection());
        share.setEnabled(!form.asking);
        add(share, 20);
        View cancel = ScreenLayout.button(this, R.string.cancel_pairing, v -> cancelPairing());
        cancel.setEnabled(!form.asking);
        add(cancel, 8);
    }

    private void renderReadinessCard() {
        TextView heading = new TextView(this);
        heading.setText(renderedControls ? R.string.controls_ready : R.string.controls_off_view_only);
        heading.setTextSize(18);
        heading.setAccessibilityHeading(true);
        add(heading, 20);

        if (renderedControls) {
            Switch optIn = new Switch(this);
            optIn.setMinHeight(dp(48));
            optIn.setText(R.string.control_toggle);
            optIn.setChecked(form.controls);
            optIn.setOnCheckedChangeListener((view, checked) -> {
                form.controls = checked;
                DeviceIdentity.setControlsOptIn(this, checked);
            });
            add(optIn, 8);
            message(R.string.control_support, 6);
        } else {
            renderRestrictedSettingsGuide();
        }
    }

    private void renderRestrictedSettingsGuide() {
        if (Build.VERSION.SDK_INT >= 33) {
            message(R.string.restricted_settings_guide, 8);
            add(ScreenLayout.button(this, R.string.open_app_info, v -> openAppInfo()), 8);
        }
        add(ScreenLayout.button(this, R.string.open_accessibility, v -> openAccessibility()), 8);
    }

    private void message(int string, int marginTop) {
        TextView text = new TextView(this);
        text.setText(string);
        text.setTextSize(16);
        text.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        add(text, marginTop);
    }

    private void add(View view, int marginTop) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        params.topMargin = dp(marginTop);
        content.addView(view, params);
    }

    private void scan() {
        form.message = 0;
        CastService.clearResult();
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[] {Manifest.permission.CAMERA}, CAMERA);
        } else {
            launchScanner();
        }
    }

    private void launchScanner() {
        startActivityForResult(new Intent(this, ScannerActivity.class), SCAN);
    }

    @Override public void onRequestPermissionsResult(int request, String[] permissions, int[] grants) {
        super.onRequestPermissionsResult(request, permissions, grants);
        if (request == CAMERA) {
            if (grants.length > 0 && grants[0] == PackageManager.PERMISSION_GRANTED) {
                launchScanner();
            } else {
                form.message = R.string.camera_permission;
                render();
            }
        }
    }

    private void openAppInfo() {
        try {
            Intent intent = new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.fromParts("package", getPackageName(), null));
            startActivity(intent);
        } catch (ActivityNotFoundException e) {
            form.message = R.string.control_denied;
            render();
        }
    }

    private void openAccessibility() {
        try {
            startActivity(new Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS));
        } catch (ActivityNotFoundException e) {
            form.message = R.string.control_denied;
            render();
        }
    }

    private void requestProjection() {
        if (pairingExpired()) {
            render();
            return;
        }
        if (form.asking || form.qr == null || CastService.isRunning()) {
            return;
        }
        KeyguardManager lock = getSystemService(KeyguardManager.class);
        if (lock == null || lock.isDeviceLocked() || lock.isKeyguardLocked()) {
            form.message = R.string.locked;
            render();
            return;
        }
        MediaProjectionManager manager = getSystemService(MediaProjectionManager.class);
        if (manager == null) {
            form.message = R.string.screen_error;
            render();
            return;
        }
        Intent consent = Build.VERSION.SDK_INT >= 34
                ? manager.createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay())
                : manager.createScreenCaptureIntent();
        try {
            form.asking = true;
            form.message = 0;
            startActivityForResult(consent, PROJECT);
        } catch (ActivityNotFoundException | SecurityException e) {
            form.message = R.string.screen_error;
            form.asking = false;
        }
        render();
    }

    @Override protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if (request == SCAN) {
            if (data != null) {
                String qr = data.getStringExtra(ScannerActivity.QR);
                if (result == RESULT_OK && Pairing.parse(qr) != null) {
                    form.qr = qr;
                    form.scannedAt = SystemClock.elapsedRealtime();
                    // Preserve the user's saved controls opt-in preference across scans.
                    form.controls = DeviceIdentity.controlsOptIn(this);
                } else if (data.getBooleanExtra(ScannerActivity.CAMERA_FAILED, false)) {
                    form.message = R.string.camera_error;
                }
            }
        } else if (request == PROJECT) {
            form.asking = false;
            if (result == RESULT_OK && data != null && form.qr != null && !pairingExpired()) {
                Intent start = new Intent(this, CastService.class)
                        .putExtra(CastService.CONSENT, data)
                        .putExtra(CastService.PAIRING, form.qr)
                        .putExtra(CastService.CONTROLS, form.controls && ControlService.isAvailable());
                form.qr = null;
                try {
                    startForegroundService(start);
                } catch (IllegalStateException | SecurityException e) {
                    form.message = R.string.screen_error;
                }
            } else if (form.qr != null) {
                form.message = R.string.screen_denied;
            }
        }
        render();
    }

    private boolean pairingExpired() {
        return form.qr != null && SystemClock.elapsedRealtime() - form.scannedAt >= PAIRING_LIFETIME_MS;
    }

    private void cancelPairing() {
        form.qr = null;
        form.message = 0;
        render();
    }
}
