package local.adbmirror.notificationfixture;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.RemoteInput;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

public final class ReplyReceiver extends BroadcastReceiver {
    static final int ACK_ID = 900;

    @Override public void onReceive(Context context, Intent intent) {
        var results = RemoteInput.getResultsFromIntent(intent);
        if (results == null || !"synthetic reply ✓".contentEquals(results.getCharSequence("synthetic_reply"))) return;
        context.getSystemService(NotificationManager.class).notify(ACK_ID, new Notification.Builder(context, "test")
                .setSmallIcon(android.R.drawable.ic_dialog_info).setContentTitle("Synthetic acknowledgement")
                .setVisibility(Notification.VISIBILITY_SECRET).build());
    }
}
