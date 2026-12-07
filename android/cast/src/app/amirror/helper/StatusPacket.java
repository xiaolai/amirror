package app.amirror.helper;

import java.nio.charset.StandardCharsets;

final class StatusPacket {
    static final byte[] MAGIC = new byte[] {0x41, 0x4D, 0x53, 0x01}; // "AMS\x01"

    final boolean controlsActive;
    final String blockedReason;
    final String deviceId;
    final String deviceName;
    final long frameSeq;
    final boolean screenLocked;
    final String videoCodec;

    StatusPacket(boolean controlsActive, String blockedReason, String deviceId,
                 String deviceName, long frameSeq, boolean screenLocked) {
        this(controlsActive, blockedReason, deviceId, deviceName, frameSeq, screenLocked, null);
    }

    StatusPacket(boolean controlsActive, String blockedReason, String deviceId,
                 String deviceName, long frameSeq, boolean screenLocked, String videoCodec) {
        this.controlsActive = controlsActive;
        this.blockedReason = blockedReason == null ? "" : blockedReason;
        this.deviceId = deviceId == null ? "" : deviceId;
        this.deviceName = deviceName == null ? "" : deviceName;
        this.frameSeq = frameSeq;
        this.screenLocked = screenLocked;
        this.videoCodec = videoCodec;
    }

    byte[] encode() {
        StringBuilder json = new StringBuilder(224);
        json.append('{');
        json.append("\"controlsActive\":").append(controlsActive).append(',');
        json.append("\"blockedReason\":\"").append(escape(blockedReason)).append("\",");
        json.append("\"deviceId\":\"").append(escape(deviceId)).append("\",");
        json.append("\"deviceName\":\"").append(escape(deviceName)).append("\",");
        json.append("\"frameSeq\":").append(frameSeq).append(',');
        json.append("\"screenLocked\":").append(screenLocked);
        if (videoCodec != null && !videoCodec.isEmpty()) {
            json.append(",\"videoCodec\":\"").append(escape(videoCodec)).append("\"");
        }
        json.append('}');
        byte[] body = json.toString().getBytes(StandardCharsets.UTF_8);
        byte[] packet = new byte[MAGIC.length + body.length];
        System.arraycopy(MAGIC, 0, packet, 0, MAGIC.length);
        System.arraycopy(body, 0, packet, MAGIC.length, body.length);
        return packet;
    }

    static boolean hasMagic(byte[] bytes) {
        if (bytes == null || bytes.length < MAGIC.length) {
            return false;
        }
        for (int i = 0; i < MAGIC.length; i++) {
            if (bytes[i] != MAGIC[i]) {
                return false;
            }
        }
        return true;
    }

    static String payloadJson(byte[] packet) {
        if (!hasMagic(packet)) {
            return null;
        }
        return new String(packet, MAGIC.length, packet.length - MAGIC.length, StandardCharsets.UTF_8);
    }

    private static String escape(String value) {
        StringBuilder out = new StringBuilder(value.length());
        for (int i = 0; i < value.length(); i++) {
            char c = value.charAt(i);
            switch (c) {
                case '\\': out.append("\\\\"); break;
                case '"': out.append("\\\""); break;
                case '\n': out.append("\\n"); break;
                case '\r': out.append("\\r"); break;
                case '\t': out.append("\\t"); break;
                default:
                    if (c >= 0x20) {
                        out.append(c);
                    }
                    break;
            }
        }
        return out.toString();
    }
}
