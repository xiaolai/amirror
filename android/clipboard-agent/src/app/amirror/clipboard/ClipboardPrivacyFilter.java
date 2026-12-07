package app.amirror.clipboard;

import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;

public final class ClipboardPrivacyFilter {
    public static final String EXTRA_IS_SENSITIVE = "android.content.extra.IS_SENSITIVE";

    public static boolean shouldForwardText(boolean isSensitive, byte[] utf8Bytes) {
        return !isSensitive
                && utf8Bytes != null
                && utf8Bytes.length > 0
                && utf8Bytes.length <= ClipboardWireCodec.MAX_TEXT_BYTES;
    }

    public static boolean shouldForwardImage(boolean isSensitive, String mimeType, int byteLength, boolean allowImages) {
        if (isSensitive || !allowImages || mimeType == null) {
            return false;
        }
        String normalized = mimeType.toLowerCase();
        if (!normalized.startsWith("image/")) {
            return false;
        }
        return byteLength > 0 && byteLength <= ClipboardWireCodec.MAX_IMAGE_BYTES;
    }

    public static String sha256Hex(byte[] data) {
        try {
            byte[] digest = MessageDigest.getInstance("SHA-256").digest(data);
            StringBuilder out = new StringBuilder(digest.length * 2);
            for (byte b : digest) {
                out.append(Character.forDigit((b >> 4) & 0xF, 16));
                out.append(Character.forDigit(b & 0xF, 16));
            }
            return out.toString();
        } catch (NoSuchAlgorithmException impossible) {
            throw new AssertionError(impossible);
        }
    }
}
