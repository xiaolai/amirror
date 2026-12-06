package app.amirror.helper;

import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.UnknownHostException;
import java.security.MessageDigest;
import java.security.cert.CertificateException;
import java.security.cert.X509Certificate;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import javax.net.ssl.X509TrustManager;

final class Pairing {
    enum Scan { HELPER, WIRELESS_DEBUGGING, UNSUPPORTED_HELPER, OTHER }

    private static final Pattern QR = Pattern.compile(
            "amirror://pair\\?v=1&host=((?:[0-9]{1,3}\\.){3}[0-9]{1,3})&port=([0-9]{1,5})"
                    + "&pin=([0-9a-f]{64})&token=([0-9a-f]{64})");
    final InetSocketAddress endpoint;
    final byte[] token;
    private final byte[] fingerprint;

    private Pairing(InetSocketAddress endpoint, byte[] fingerprint, byte[] token) {
        this.endpoint = endpoint;
        this.fingerprint = fingerprint;
        this.token = token;
    }

    static Scan identify(String qr) {
        if (qr == null) {
            return Scan.OTHER;
        }
        if (qr.startsWith("WIFI:T:ADB;")) {
            return Scan.WIRELESS_DEBUGGING;
        }
        if (qr.startsWith("amirror://pair?")) {
            return parse(qr) == null ? Scan.UNSUPPORTED_HELPER : Scan.HELPER;
        }
        return Scan.OTHER;
    }

    static Pairing parse(String qr) {
        if (qr == null || qr.length() > 200) {
            return null;
        }
        Matcher match = QR.matcher(qr);
        if (!match.matches()) {
            return null;
        }
        String[] parts = match.group(1).split("\\.");
        byte[] address = new byte[4];
        for (int i = 0; i < address.length; i++) {
            int part = Integer.parseInt(parts[i]);
            if (part > 255 || !Integer.toString(part).equals(parts[i])) {
                return null;
            }
            address[i] = (byte) part;
        }
        int first = address[0] & 255;
        int second = address[1] & 255;
        int port = Integer.parseInt(match.group(2));
        boolean privateAddress = first == 10
                || first == 172 && second >= 16 && second <= 31
                || first == 192 && second == 168
                || first == 169 && second == 254
                || first == 100 && second >= 64 && second <= 127;
        if (!privateAddress || port == 0 || port > 65535) {
            return null;
        }
        try {
            return new Pairing(new InetSocketAddress(InetAddress.getByAddress(address), port),
                    unhex(match.group(3)), unhex(match.group(4)));
        } catch (UnknownHostException impossible) {
            throw new AssertionError(impossible);
        }
    }

    private static byte[] unhex(String source) {
        byte[] bytes = new byte[source.length() / 2];
        for (int i = 0; i < bytes.length; i++) {
            bytes[i] = (byte) Integer.parseInt(source.substring(i * 2, i * 2 + 2), 16);
        }
        return bytes;
    }

    X509TrustManager trustManager() {
        return new X509TrustManager() {
            @Override public void checkClientTrusted(X509Certificate[] chain, String authType)
                    throws CertificateException {
                throw new CertificateException("Client authentication is disabled");
            }

            @Override public void checkServerTrusted(X509Certificate[] chain, String authType)
                    throws CertificateException {
                if (chain == null || chain.length == 0) {
                    throw new CertificateException("Missing pairing certificate");
                }
                chain[0].checkValidity();
                try {
                    byte[] presented = MessageDigest.getInstance("SHA-256").digest(chain[0].getEncoded());
                    if (!MessageDigest.isEqual(presented, fingerprint)) {
                        throw new CertificateException("Pairing certificate mismatch");
                    }
                } catch (java.security.NoSuchAlgorithmException impossible) {
                    throw new AssertionError(impossible);
                }
            }

            @Override public X509Certificate[] getAcceptedIssuers() {
                return new X509Certificate[0];
            }
        };
    }
}
