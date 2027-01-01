package app.amirror.clipboard.image;

import android.app.job.JobParameters;
import android.app.job.JobService;

public final class CleanupJob extends JobService {
    @Override public boolean onStartJob(JobParameters parameters) {
        ClipboardStore.clean(this);
        return false;
    }

    @Override public boolean onStopJob(JobParameters parameters) {
        return false;
    }
}
