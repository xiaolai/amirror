package app.amirror.clipboard;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;

final class ClipboardAgentSmoke {
    public static void main(String[] args) throws Exception {
        // 1. Privacy filter blocks EXTRA_IS_SENSITIVE and enforces size caps.
        byte[] sampleText = "Hello Universal Clipboard".getBytes(StandardCharsets.UTF_8);
        expect(!ClipboardPrivacyFilter.shouldForwardText(true, sampleText));
        expect(ClipboardPrivacyFilter.shouldForwardText(false, sampleText));
        expect(!ClipboardPrivacyFilter.shouldForwardText(false, new byte[0]));
        expect(!ClipboardPrivacyFilter.shouldForwardText(false, new byte[ClipboardWireCodec.MAX_TEXT_BYTES + 1]));

        expect(!ClipboardPrivacyFilter.shouldForwardImage(true, "image/png", 1024, true));
        expect(!ClipboardPrivacyFilter.shouldForwardImage(false, "image/png", 1024, false));
        expect(!ClipboardPrivacyFilter.shouldForwardImage(false, "text/plain", 1024, true));
        expect(!ClipboardPrivacyFilter.shouldForwardImage(false, "image/png", ClipboardWireCodec.MAX_IMAGE_BYTES + 1, true));
        expect(ClipboardPrivacyFilter.shouldForwardImage(false, "image/png", 1024, true));

        // 2. Wire codec round-trip for text, image, URI, ACK, PING.
        ByteArrayOutputStream raw = new ByteArrayOutputStream();
        DataOutputStream out = new DataOutputStream(raw);
        byte[] fakePng = new byte[] {(byte) 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A};
        ClipboardWireCodec.writeText(out, "你好 Android ↔ Mac");
        ClipboardWireCodec.writeImage(out, fakePng);
        ClipboardWireCodec.write(out, ClipboardWireCodec.TYPE_URI_CLIP,
                "content://mirror.clipboard.image.provider/abc.png".getBytes(StandardCharsets.UTF_8));
        ClipboardWireCodec.writeAck(out, true);
        ClipboardWireCodec.write(out, ClipboardWireCodec.TYPE_PING, null);

        DataInputStream in = new DataInputStream(new ByteArrayInputStream(raw.toByteArray()));
        ClipboardWireCodec.Frame f1 = ClipboardWireCodec.read(in);
        expect(f1.type == ClipboardWireCodec.TYPE_TEXT && "你好 Android ↔ Mac".equals(f1.text()));
        ClipboardWireCodec.Frame f2 = ClipboardWireCodec.read(in);
        expect(f2.type == ClipboardWireCodec.TYPE_IMAGE_PNG && Arrays.equals(f2.payload, fakePng));
        ClipboardWireCodec.Frame f3 = ClipboardWireCodec.read(in);
        expect(f3.type == ClipboardWireCodec.TYPE_URI_CLIP
                && "content://mirror.clipboard.image.provider/abc.png".equals(f3.text()));
        ClipboardWireCodec.Frame f4 = ClipboardWireCodec.read(in);
        expect(f4.type == ClipboardWireCodec.TYPE_ACK && f4.payload.length == 1 && f4.payload[0] == 1);
        ClipboardWireCodec.Frame f5 = ClipboardWireCodec.read(in);
        expect(f5.type == ClipboardWireCodec.TYPE_PING && f5.payload.length == 0);

        // 3. Rejects oversize image frame.
        boolean rejected = false;
        try {
            ClipboardWireCodec.validate(ClipboardWireCodec.TYPE_IMAGE_PNG, ClipboardWireCodec.MAX_IMAGE_BYTES + 1);
        } catch (IOException expected) {
            rejected = true;
        }
        expect(rejected);

        // 4. IClipboard overload picker. Newest signature wins; unknown shapes score zero.
        expect(ClipboardBinderPlan.score(ClipboardBinderPlan.Operation.GET, new String[] {"String"}) == 1);
        expect(ClipboardBinderPlan.score(ClipboardBinderPlan.Operation.GET, new String[] {"String", "int"}) == 2);
        expect(ClipboardBinderPlan.score(ClipboardBinderPlan.Operation.GET,
                new String[] {"String", "String", "int"}) == 3);
        expect(ClipboardBinderPlan.score(ClipboardBinderPlan.Operation.GET,
                new String[] {"String", "String", "int", "int"}) == 4);
        // Android 17 (API 37) keeps that four-argument binder shape. `cmd clipboard` is absent.
        expect(ClipboardBinderPlan.DEFAULT_DEVICE_ID == 0);
        expect(Arrays.equals(
                ClipboardBinderPlan.argumentRoles(ClipboardBinderPlan.Operation.GET,
                        new String[] {"String", "String", "int", "int"}),
                new String[] {"package", "attribution", "user", "device"}));
        expect(ClipboardBinderPlan.score(ClipboardBinderPlan.Operation.SET,
                new String[] {"ClipData", "String", "String", "int", "int"}) == 4);
        expect(ClipboardBinderPlan.score(ClipboardBinderPlan.Operation.SET, new String[] {"String"}) == 0);
        expect(ClipboardBinderPlan.score(ClipboardBinderPlan.Operation.LISTEN,
                new String[] {"IOnPrimaryClipChangedListener", "String", "int"}) == 2);
        expect(ClipboardBinderPlan.score(ClipboardBinderPlan.Operation.GET, new String[] {"int", "String"}) == 0);
        expect(Arrays.equals(
                ClipboardBinderPlan.argumentRoles(ClipboardBinderPlan.Operation.GET, new String[] {"String", "int"}),
                new String[] {"package", "user"}));
        expect(Arrays.equals(
                ClipboardBinderPlan.argumentRoles(ClipboardBinderPlan.Operation.SET,
                        new String[] {"ClipData", "String", "String", "int", "int"}),
                new String[] {"clip", "package", "attribution", "user", "device"}));
        expect(ClipboardBinderPlan.argumentRoles(ClipboardBinderPlan.Operation.GET, new String[] {"int"}).length == 0);

        System.out.println("ClipboardAgent EXTRA_IS_SENSITIVE filter and binary wire codec round-trip passed.");
    }

    private static void expect(boolean condition) {
        if (!condition) {
            throw new AssertionError("ClipboardAgentSmoke assertion failed");
        }
    }
}
