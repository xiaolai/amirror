package app.amirror.helper;

import java.nio.charset.StandardCharsets;

final class ClipboardPacket {
    static final byte[] MAGIC = new byte[] {0x41, 0x4D, 0x43, 0x01}; // "AMC\x01"
    static final byte KIND_TEXT = 1;
    static final byte KIND_IMAGE_PNG = 2;
    static final int MAX_TEXT_BYTES = 262_130;
    static final int MAX_IMAGE_BYTES = 8 * 1024 * 1024;
    static final String EXTRA_IS_SENSITIVE = "android.content.extra.IS_SENSITIVE";

    final byte kind;
    final byte[] payload;

    ClipboardPacket(byte kind, byte[] payload) {
        this.kind = kind;
        this.payload = payload;
    }

    static ClipboardPacket forText(String text, boolean isSensitive) {
        if (isSensitive || text == null || text.isEmpty()) {
            return null;
        }
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        if (bytes.length == 0 || bytes.length > MAX_TEXT_BYTES) {
            return null;
        }
        return new ClipboardPacket(KIND_TEXT, bytes);
    }

    static ClipboardPacket forImage(byte[] imageBytes, boolean isSensitive) {
        if (isSensitive || imageBytes == null || imageBytes.length == 0 || imageBytes.length > MAX_IMAGE_BYTES) {
            return null;
        }
        return new ClipboardPacket(KIND_IMAGE_PNG, imageBytes);
    }

    byte[] encode() {
        byte[] packet = new byte[MAGIC.length + 1 + payload.length];
        System.arraycopy(MAGIC, 0, packet, 0, MAGIC.length);
        packet[MAGIC.length] = kind;
        System.arraycopy(payload, 0, packet, MAGIC.length + 1, payload.length);
        return packet;
    }

    static boolean hasMagic(byte[] bytes) {
        if (bytes == null || bytes.length < MAGIC.length + 2) {
            return false;
        }
        for (int i = 0; i < MAGIC.length; i++) {
            if (bytes[i] != MAGIC[i]) {
                return false;
            }
        }
        return true;
    }

    static ClipboardPacket decode(byte[] bytes) {
        if (!hasMagic(bytes)) {
            return null;
        }
        byte kind = bytes[MAGIC.length];
        int length = bytes.length - MAGIC.length - 1;
        if (kind == KIND_TEXT && (length <= 0 || length > MAX_TEXT_BYTES)) {
            return null;
        }
        if (kind == KIND_IMAGE_PNG && (length <= 0 || length > MAX_IMAGE_BYTES)) {
            return null;
        }
        if (kind != KIND_TEXT && kind != KIND_IMAGE_PNG) {
            return null;
        }
        byte[] payload = new byte[length];
        System.arraycopy(bytes, MAGIC.length + 1, payload, 0, length);
        return new ClipboardPacket(kind, payload);
    }
}
