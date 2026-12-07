package app.amirror.clipboard;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.EOFException;
import java.io.IOException;
import java.nio.charset.StandardCharsets;

public final class ClipboardWireCodec {
    public static final byte TYPE_TEXT = 1;
    public static final byte TYPE_IMAGE_PNG = 2;
    public static final byte TYPE_URI_CLIP = 3;
    public static final byte TYPE_ACK = 4;
    public static final byte TYPE_PING = 5;

    public static final int MAX_TEXT_BYTES = 262_130;
    public static final int MAX_IMAGE_BYTES = 8 * 1024 * 1024;
    public static final int MAX_URI_BYTES = 2048;

    public static final class Frame {
        public final byte type;
        public final byte[] payload;

        public Frame(byte type, byte[] payload) {
            this.type = type;
            this.payload = payload == null ? new byte[0] : payload;
        }

        public String text() {
            return new String(payload, StandardCharsets.UTF_8);
        }
    }

    public static void write(DataOutputStream out, byte type, byte[] payload) throws IOException {
        byte[] body = payload == null ? new byte[0] : payload;
        validate(type, body.length);
        out.writeByte(type);
        out.writeInt(body.length);
        if (body.length > 0) {
            out.write(body);
        }
        out.flush();
    }

    public static void writeText(DataOutputStream out, String text) throws IOException {
        write(out, TYPE_TEXT, text.getBytes(StandardCharsets.UTF_8));
    }

    public static void writeImage(DataOutputStream out, byte[] png) throws IOException {
        write(out, TYPE_IMAGE_PNG, png);
    }

    public static void writeAck(DataOutputStream out, boolean ok) throws IOException {
        write(out, TYPE_ACK, new byte[] {(byte) (ok ? 1 : 0)});
    }

    public static Frame read(DataInputStream in) throws IOException {
        int rawType = in.read();
        if (rawType < 0) {
            throw new EOFException("Clipboard stream closed");
        }
        byte type = (byte) rawType;
        int length = in.readInt();
        validate(type, length);
        byte[] payload = new byte[length];
        if (length > 0) {
            in.readFully(payload);
        }
        return new Frame(type, payload);
    }

    public static void validate(byte type, int length) throws IOException {
        if (length < 0) {
            throw new IOException("Negative frame length");
        }
        switch (type) {
            case TYPE_TEXT:
                if (length == 0 || length > MAX_TEXT_BYTES) {
                    throw new IOException("Text frame length out of bounds: " + length);
                }
                break;
            case TYPE_IMAGE_PNG:
                if (length == 0 || length > MAX_IMAGE_BYTES) {
                    throw new IOException("Image frame length out of bounds: " + length);
                }
                break;
            case TYPE_URI_CLIP:
                if (length == 0 || length > MAX_URI_BYTES) {
                    throw new IOException("URI frame length out of bounds: " + length);
                }
                break;
            case TYPE_ACK:
                if (length != 1) {
                    throw new IOException("Invalid ACK length: " + length);
                }
                break;
            case TYPE_PING:
                if (length != 0) {
                    throw new IOException("Invalid PING length: " + length);
                }
                break;
            default:
                throw new IOException("Unknown clipboard frame type: " + type);
        }
    }
}
