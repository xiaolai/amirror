package app.amirror.helper;

final class StatusAndPrefsSmoke {
    public static void main(String[] args) {
        String id = "a".repeat(64);
        StatusPacket packet = new StatusPacket(
                false, "accessibility_disabled", id, "Google \"Pixel\" 10a", 42, true);
        byte[] encoded = packet.encode();
        expect(StatusPacket.hasMagic(encoded));
        expect(!StatusPacket.hasMagic(new byte[] {(byte) 0xFF, (byte) 0xD8, (byte) 0xFF, (byte) 0xE0}));
        String json = StatusPacket.payloadJson(encoded);
        expect(json != null);
        expect(json.contains("\"controlsActive\":false"));
        expect(json.contains("\"blockedReason\":\"accessibility_disabled\""));
        expect(json.contains("\"deviceId\":\"" + id + "\""));
        expect(json.contains("\"deviceName\":\"Google \\\"Pixel\\\" 10a\""));
        expect(json.contains("\"frameSeq\":42"));
        expect(json.contains("\"screenLocked\":true"));
        System.out.println("StatusPacket framing, magic prefix, and JSON serialization passed.");
    }

    private static void expect(boolean condition) {
        if (!condition) {
            throw new AssertionError("StatusAndPrefsSmoke assertion failed");
        }
    }
}
