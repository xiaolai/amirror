package local.adbmirror.notificationfixture;

import android.app.Activity;
import android.content.BroadcastReceiver;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.RemoteInput;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;

public final class Fixture extends BroadcastReceiver {
    @Override public void onReceive(Context context, Intent intent) {
        Bundle inputs = intent.getExtras();
        if (inputs == null) return;
        String operation = inputs.getString("operation", "");
        boolean passed = false;
        try {
            NotificationManager manager = context.getSystemService(NotificationManager.class);
            switch (operation) {
                case "denied":
                    try (var ignored = context.getContentResolver().openInputStream(
                            Uri.parse("content://local.adbmirror.notifications/v2/catalog"))) {
                        passed = false;
                    } catch (SecurityException expected) {
                        passed = true;
                    }
                    break;
                case "post":
                    int id = Integer.parseInt(inputs.getString("id"));
                    String mode = inputs.getString("mode", "");
                    String channel = switch (mode) {
                        case "low" -> "test-low";
                        case "silent" -> "test-silent";
                        default -> "test";
                    };
                    manager.createNotificationChannel(new NotificationChannel("test", "Synthetic test",
                            NotificationManager.IMPORTANCE_DEFAULT));
                    if (mode.equals("low")) {
                        manager.createNotificationChannel(new NotificationChannel(channel, "Synthetic low",
                                NotificationManager.IMPORTANCE_LOW));
                    } else if (mode.equals("silent")) {
                        var silent = new NotificationChannel(channel, "Synthetic silent",
                                NotificationManager.IMPORTANCE_HIGH);
                        silent.setSound(null, null);
                        manager.createNotificationChannel(silent);
                    }
                    var notification = new Notification.Builder(context, channel)
                            .setSmallIcon(android.R.drawable.ic_dialog_info)
                            .setContentTitle("Synthetic conversation")
                            .setContentText("Synthetic private body")
                            .setVisibility("yes".equals(inputs.getString("secret"))
                                    ? Notification.VISIBILITY_SECRET : Notification.VISIBILITY_PRIVATE);
                    switch (mode) {
                        case "ongoing" -> notification.setOngoing(true);
                        case "progress" -> notification.setCategory(Notification.CATEGORY_PROGRESS)
                                .setProgress(100, 50, false);
                        case "once" -> notification.setOnlyAlertOnce(true);
                        case "group-silent" -> notification.setGroup("synthetic-quiet")
                                .setGroupAlertBehavior(Notification.GROUP_ALERT_SUMMARY);
                    }
                    if ("yes".equals(inputs.getString("reply"))) {
                        Bundle metadata = new Bundle();
                        metadata.putCharSequence(Notification.EXTRA_CONVERSATION_TITLE, "Synthetic conversation");
                        notification.addExtras(metadata);
                        var reply = PendingIntent.getBroadcast(context, id, new Intent(context, ReplyReceiver.class),
                                PendingIntent.FLAG_MUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
                        notification.addAction(new Notification.Action.Builder(null, "Reply", reply)
                                .setSemanticAction(Notification.Action.SEMANTIC_ACTION_REPLY)
                                .addRemoteInput(new RemoteInput.Builder("synthetic_reply").build()).build());
                    }
                    manager.notify(id, notification.build());
                    passed = true;
                    break;
                case "cancel":
                    manager.cancel(Integer.parseInt(inputs.getString("id")));
                    passed = true;
                    break;
                case "ack":
                    passed = java.util.Arrays.stream(manager.getActiveNotifications())
                            .anyMatch(item -> item.getId() == ReplyReceiver.ACK_ID);
                    break;
            }
        } catch (Exception failure) {
            passed = false;
        }
        setResultCode(passed ? Activity.RESULT_OK : Activity.RESULT_CANCELED);
        setResultData("fixture_passed=" + passed);
    }
}
