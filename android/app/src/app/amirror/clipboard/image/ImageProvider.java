package app.amirror.clipboard.image;

import android.database.Cursor;
import android.database.MatrixCursor;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import android.provider.OpenableColumns;
import java.io.File;
import java.io.FileNotFoundException;

public final class ImageProvider extends ReadOnlyProvider {
    private File image(Uri uri) throws FileNotFoundException {
        String name = uri.getLastPathSegment();
        if (uri.getPathSegments().size() != 1 || name == null || !name.endsWith(".png")) {
            throw new FileNotFoundException();
        }
        return ClipboardStore.existing(getContext(), name.substring(0, name.length() - 4), ".png");
    }

    @Override public String getType(Uri uri) {
        try {
            image(uri);
            return ClipboardStore.MIME;
        } catch (FileNotFoundException unavailable) {
            return null;
        }
    }

    // The default ContentProvider implementation may disclose MIME to callers without a grant.
    @Override public String getTypeAnonymous(Uri uri) { return null; }

    @Override public Cursor query(Uri uri, String[] fields, String where, String[] args, String sort) {
        String[] columns = fields == null
                ? new String[] { OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE } : fields;
        MatrixCursor result = new MatrixCursor(columns);
        try {
            File file = image(uri);
            MatrixCursor.RowBuilder row = result.newRow();
            for (String column : columns) {
                switch (column) {
                    case OpenableColumns.DISPLAY_NAME: row.add("Clipboard Image.png"); break;
                    case OpenableColumns.SIZE: row.add(file.length()); break;
                    default: row.add(null);
                }
            }
        } catch (FileNotFoundException unavailable) {
            // Expired clips have no rows.
        }
        return result;
    }

    @Override public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        if (!"r".equals(mode)) throw new FileNotFoundException();
        return ParcelFileDescriptor.open(image(uri), ParcelFileDescriptor.MODE_READ_ONLY);
    }
}
