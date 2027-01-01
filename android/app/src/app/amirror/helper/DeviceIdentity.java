package app.amirror.helper;

import android.content.Context;
import android.content.SharedPreferences;
import android.os.Build;
import java.security.SecureRandom;

final class DeviceIdentity {
    private static final String PREFS = "amirror_helper_prefs";
    private static final String KEY_DEVICE_ID = "device_id";
    private static final String KEY_CONTROLS_OPT_IN = "controls_opt_in";
    private static final String KEY_PREFER_H264 = "prefer_h264";

    static String deviceId(Context context) {
        SharedPreferences prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        String existing = prefs.getString(KEY_DEVICE_ID, null);
        if (existing != null && existing.length() == 64) {
            return existing;
        }
        byte[] bytes = new byte[32];
        new SecureRandom().nextBytes(bytes);
        StringBuilder hex = new StringBuilder(64);
        for (byte b : bytes) {
            hex.append(Character.forDigit((b >> 4) & 0xF, 16));
            hex.append(Character.forDigit(b & 0xF, 16));
        }
        String created = hex.toString();
        prefs.edit().putString(KEY_DEVICE_ID, created).apply();
        return created;
    }

    static String deviceName() {
        String manufacturer = Build.MANUFACTURER == null ? "" : Build.MANUFACTURER.trim();
        String model = Build.MODEL == null ? "" : Build.MODEL.trim();
        if (model.isEmpty()) {
            return manufacturer.isEmpty() ? "Android Phone" : manufacturer;
        }
        if (manufacturer.isEmpty() || model.toLowerCase().startsWith(manufacturer.toLowerCase())) {
            return model;
        }
        return manufacturer + " " + model;
    }

    static boolean controlsOptIn(Context context) {
        SharedPreferences prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        return prefs.getBoolean(KEY_CONTROLS_OPT_IN, true);
    }

    static void setControlsOptIn(Context context, boolean enabled) {
        SharedPreferences prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        prefs.edit().putBoolean(KEY_CONTROLS_OPT_IN, enabled).apply();
    }

    static boolean preferH264(Context context) {
        SharedPreferences prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        return prefs.getBoolean(KEY_PREFER_H264, true);
    }

    static void setPreferH264(Context context, boolean enabled) {
        SharedPreferences prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        prefs.edit().putBoolean(KEY_PREFER_H264, enabled).apply();
    }
}
