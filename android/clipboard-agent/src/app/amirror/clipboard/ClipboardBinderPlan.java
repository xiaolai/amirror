package app.amirror.clipboard;

/**
 * Picks an {@code IClipboard} overload. Android 10 through 17 changed the
 * package, attribution, user and device arguments; the first matching method
 * in reflection order is often the wrong one.
 *
 * <p>Android 17 (API 37) still uses {@code getPrimaryClip(String, String, int, int)}
 * and {@code setPrimaryClip(ClipData, String, String, int, int)}. There is no
 * {@code cmd clipboard} shell tool on that release ({@code No shell command
 * implementation.}). The device argument stays {@link #DEFAULT_DEVICE_ID}.
 * {@code -1} ({@code DEVICE_ID_INVALID}) makes the keyguard check report
 * unlocked and would read the clipboard while the phone is locked.
 */
public final class ClipboardBinderPlan {
    /** {@code Context.DEVICE_ID_DEFAULT}. Do not pass {@code DEVICE_ID_INVALID}. */
    public static final int DEFAULT_DEVICE_ID = 0;
    public enum Operation {
        GET, SET, LISTEN
    }

    private ClipboardBinderPlan() {}

    public static int score(Operation operation, String[] parameterTypes) {
        if (parameterTypes == null) {
            return 0;
        }
        switch (operation) {
            case GET:
                return scoreTail(parameterTypes, 0);
            case SET:
                if (parameterTypes.length < 2 || !"ClipData".equals(parameterTypes[0])) {
                    return 0;
                }
                return scoreTail(parameterTypes, 1);
            case LISTEN:
                if (parameterTypes.length < 2 || !"IOnPrimaryClipChangedListener".equals(parameterTypes[0])) {
                    return 0;
                }
                return scoreTail(parameterTypes, 1);
            default:
                return 0;
        }
    }

    /**
     * Roles for a scored overload: package, then a null attribution tag, then user id 0 and device id 0.
     * Empty when {@code parameterTypes} is not a known clipboard signature.
     */
    public static String[] argumentRoles(Operation operation, String[] parameterTypes) {
        if (score(operation, parameterTypes) == 0) {
            return new String[0];
        }
        String[] roles = new String[parameterTypes.length];
        int strings = 0;
        int ints = 0;
        for (int i = 0; i < parameterTypes.length; i++) {
            String type = parameterTypes[i];
            if ("ClipData".equals(type)) {
                roles[i] = "clip";
            } else if ("IOnPrimaryClipChangedListener".equals(type)) {
                roles[i] = "listener";
            } else if ("String".equals(type)) {
                roles[i] = strings == 0 ? "package" : "attribution";
                strings++;
            } else if ("int".equals(type)) {
                roles[i] = ints == 0 ? "user" : "device";
                ints++;
            } else {
                return new String[0];
            }
        }
        return roles;
    }

    private static int scoreTail(String[] parameterTypes, int begin) {
        int length = parameterTypes.length - begin;
        if (length == 1 && "String".equals(parameterTypes[begin])) {
            return 1;
        }
        if (length == 2 && "String".equals(parameterTypes[begin]) && "int".equals(parameterTypes[begin + 1])) {
            return 2;
        }
        if (length == 3 && "String".equals(parameterTypes[begin]) && "String".equals(parameterTypes[begin + 1])
                && "int".equals(parameterTypes[begin + 2])) {
            return 3;
        }
        if (length == 4 && "String".equals(parameterTypes[begin]) && "String".equals(parameterTypes[begin + 1])
                && "int".equals(parameterTypes[begin + 2]) && "int".equals(parameterTypes[begin + 3])) {
            return 4;
        }
        return 0;
    }
}
