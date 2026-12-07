package app.amirror.helper;

import java.nio.charset.StandardCharsets;
import java.util.Arrays;

final class HelperClipboardSmoke {
    public static void main(String[] args) {
        // Sensitive text & images must never produce a packet.
        expect(ClipboardPacket.forText("secret-password", true) == null);
        expect(ClipboardPacket.forImage(new byte[] {1, 2, 3}, true) == null);
        expect(ClipboardPacket.forImage(new byte[ClipboardPacket.MAX_IMAGE_BYTES + 1], false) == null);

        // Round-trip text packet ("AMC\x01").
        ClipboardPacket text = ClipboardPacket.forText("Hello Mac from Helper", false);
        expect(text != null);
        byte[] encodedText = text.encode();
        expect(ClipboardPacket.hasMagic(encodedText));
        ClipboardPacket decodedText = ClipboardPacket.decode(encodedText);
        expect(decodedText != null && decodedText.kind == ClipboardPacket.KIND_TEXT);
        expect("Hello Mac from Helper".equals(new String(decodedText.payload, StandardCharsets.UTF_8)));

        // Round-trip PNG packet.
        byte[] png = new byte[] {(byte) 0x89, 0x50, 0x4E, 0x47};
        ClipboardPacket image = ClipboardPacket.forImage(png, false);
        expect(image != null);
        ClipboardPacket decodedImage = ClipboardPacket.decode(image.encode());
        expect(decodedImage != null && decodedImage.kind == ClipboardPacket.KIND_IMAGE_PNG);
        expect(Arrays.equals(decodedImage.payload, png));

        // Rejects non-clipboard JPEG header.
        expect(ClipboardPacket.decode(new byte[] {(byte) 0xFF, (byte) 0xD8, (byte) 0xFF, (byte) 0xE0, 1, 2}) == null);
        System.out.println("Helper AMC\\x01 TLS clipboard packet round-trip and EXTRA_IS_SENSITIVE guard passed.");
    }

    private static void expect(boolean condition) {
        if (!condition) {
            throw new AssertionError("HelperClipboardSmoke assertion failed");
        }
    }
}
