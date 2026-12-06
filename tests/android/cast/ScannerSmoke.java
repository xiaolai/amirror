package app.amirror.helper;

import java.net.InetAddress;
import java.net.UnknownHostException;

final class ScannerSmoke {
    public static void main(String[] args) throws UnknownHostException {
        String host = InetAddress.getByAddress(new byte[] {10, 0, 0, 2}).getHostAddress();
        String helper = "amirror://pair?v=1&host=" + host + "&port=1234&pin="
                + "a".repeat(64) + "&token=" + "b".repeat(64);
        expect(Pairing.identify("WIFI:T:ADB;S:studio;P:test;;") == Pairing.Scan.WIRELESS_DEBUGGING);
        expect(Pairing.identify("WIFI:T:WPA;S:studio;P:test;;") == Pairing.Scan.OTHER);
        expect(Pairing.identify("https://example.org") == Pairing.Scan.OTHER);
        expect(Pairing.identify(helper.replace("v=1", "v=9")) == Pairing.Scan.UNSUPPORTED_HELPER);
        expect(Pairing.identify(helper) == Pairing.Scan.HELPER);

        // Portrait-native phone, followed by the two landscape directions and reverse portrait.
        checkFrame(360, 640, 90, 0, 480, 640, 0);
        checkFrame(640, 360, 90, 90, 480, 640, -90);
        checkFrame(640, 360, 90, 270, 480, 640, -270);
        checkFrame(360, 640, 90, 180, 480, 640, -180);
        // Landscape-native tablet rotated into portrait, and a fold that changes the window shape.
        checkFrame(360, 640, 0, 90, 640, 480, -90);
        checkFrame(800, 600, 0, 0, 800, 600, 0);
        checkFrame(800, 600, 270, 0, 800, 1066.6667f, 0);
        System.out.println("Scanner classification and seven preview geometries passed.");
    }

    private static void checkFrame(int viewWidth, int viewHeight, int sensor, int display,
                                   float width, float height, int rotation) {
        PreviewGeometry frame = new PreviewGeometry(viewWidth, viewHeight, 640, 480, sensor, display);
        expect(Math.abs(frame.width - width) < 0.01f);
        expect(Math.abs(frame.height - height) < 0.01f);
        expect(frame.rotation == rotation);
    }

    private static void expect(boolean condition) {
        if (!condition) {
            throw new AssertionError();
        }
    }
}
