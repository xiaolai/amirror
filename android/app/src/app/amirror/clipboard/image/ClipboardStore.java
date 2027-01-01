package app.amirror.clipboard.image;

import android.app.job.JobInfo;
import android.app.job.JobScheduler;
import android.content.ComponentName;
import android.content.Context;
import android.net.Uri;
import java.io.File;
import java.io.FileNotFoundException;
import java.io.FileOutputStream;
import java.io.IOException;
import java.util.regex.Pattern;

final class ClipboardStore {
    static final int MAX_BYTES = 8 * 1024 * 1024;
    static final String MIME = "image/png";
    private static final long HOUR_MS = 60 * 60 * 1000L;
    private static final long STAGING_MS = 2 * 60 * 1000L;
    private static final int MAX_FILES = 8;
    private static final int CLEANUP_JOB = 150;
    private static final Pattern TOKEN = Pattern.compile("[0-9a-f]{32}");

    static boolean validToken(String token) {
        return token != null && TOKEN.matcher(token).matches();
    }

    static Uri uri(String token) {
        return Uri.parse("content://app.amirror.clipboard.content/" + token + ".png");
    }

    private static File directory(Context context) {
        return new File(context.getNoBackupFilesDir(), "clipboard");
    }

    static synchronized File existing(Context context, String token, String suffix)
            throws FileNotFoundException {
        if (!validToken(token)) throw new FileNotFoundException();
        File file = new File(directory(context), token + suffix);
        if (!file.isFile() || expired(file, System.currentTimeMillis())) {
            throw new FileNotFoundException();
        }
        return file;
    }

    static synchronized void stage(Context context, String token, byte[] data) throws IOException {
        if (!validToken(token) || data.length > MAX_BYTES) throw new IOException();
        File directory = directory(context);
        if (!directory.isDirectory() && !directory.mkdirs()) throw new IOException();
        clean(context);
        String[] names = directory.list();
        if (names == null || names.length >= MAX_FILES) throw new IOException();

        File temporary = new File(directory, token + ".part");
        File staged = new File(directory, token + ".ready");
        if (staged.exists() || new File(directory, token + ".png").exists()
                || !temporary.createNewFile()) throw new IOException();
        try {
            try (FileOutputStream output = new FileOutputStream(temporary)) {
                output.write(data);
            }
            if (!temporary.renameTo(staged)) throw new IOException();
        } finally {
            temporary.delete();
        }

        JobScheduler scheduler = context.getSystemService(JobScheduler.class);
        if (scheduler.getPendingJob(CLEANUP_JOB) == null) {
            scheduler.schedule(new JobInfo.Builder(CLEANUP_JOB,
                    new ComponentName(context, CleanupJob.class))
                    .setPeriodic(JobInfo.getMinPeriodMillis()).build());
        }
    }

    static synchronized void publish(Context context, String token) throws IOException {
        File staged = existing(context, token, ".ready");
        File image = new File(directory(context), token + ".png");
        if (image.exists() || !staged.setLastModified(System.currentTimeMillis())
                || !staged.renameTo(image)) throw new IOException();
    }

    static synchronized void discardReplacedImages(Context context, String current) {
        File[] files = directory(context).listFiles();
        if (files == null) return;
        for (File file : files) {
            if (file.getName().endsWith(".png") && !file.getName().equals(current + ".png")) {
                file.delete();
            }
        }
    }

    static synchronized void clean(Context context) {
        File[] files = directory(context).listFiles();
        if (files == null) return;
        long now = System.currentTimeMillis();
        for (File file : files) {
            if (expired(file, now)) file.delete();
        }
    }

    private static boolean expired(File file, long now) {
        long age = now - file.lastModified();
        return age < 0 || age >= (file.getName().endsWith(".png") ? HOUR_MS : STAGING_MS);
    }
}
