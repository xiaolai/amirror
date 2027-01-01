package app.amirror.notifications;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.RemoteInput;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.util.HashSet;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Set;
import java.util.UUID;

public final class MirrorListener extends NotificationListenerService {
    private static final long LEASE_MS = 15_000;
    private static final long REPLY_MS = 120_000;
    private static final int MAX_EVENTS = 32;
    private static final int MAX_REPLIES = 64;
    private static final int MAX_TITLE_CODE_POINTS = 80;
    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static final Object LOCK = new Object();
    private static MirrorListener listener;
    private static Session session;
    private static final Runnable EXPIRE = () -> {
        synchronized (LOCK) {
            if (session != null && session.deadline <= SystemClock.elapsedRealtime()) session = null;
        }
    };

    private record Event(String app, String token, boolean reply, boolean audible) {}
    private record Reply(String key, long postTime, long deadline, String conversationTitle) {}

    private static final class Session {
        final String id;
        final Set<String> apps;
        final boolean replies;
        final Set<String> activeKeys = new HashSet<>();
        final Map<String, Event> events = new LinkedHashMap<>();
        final Map<String, Reply> actions = new LinkedHashMap<>();
        final Map<String, String> results = new LinkedHashMap<>();
        long deadline;

        Session(String id, Set<String> apps, boolean replies) {
            this.id = id;
            this.apps = apps;
            this.replies = replies;
        }

        void invalidateReply(String key) {
            actions.values().removeIf(reply -> reply.key().equals(key));
        }

        boolean accepts(StatusBarNotification posted) {
            Notification notification = posted.getNotification();
            return apps.contains(posted.getPackageName())
                    && posted.getUser().equals(android.os.Process.myUserHandle())
                    && notification.visibility != Notification.VISIBILITY_SECRET
                    && (notification.flags & Notification.FLAG_GROUP_SUMMARY) == 0;
        }

        void rememberActive(StatusBarNotification[] active) {
            if (active == null) return;
            for (StatusBarNotification posted : active) {
                if (accepts(posted)) activeKeys.add(posted.getKey());
            }
        }
    }

    private static boolean granted(Context context) {
        return context.getSystemService(NotificationManager.class)
                .isNotificationListenerAccessGranted(new ComponentName(context, MirrorListener.class));
    }

    static JSONObject accessStatus(Context context) throws JSONException {
        synchronized (LOCK) {
            boolean access = granted(context);
            return new JSONObject().put("access", access).put("ready", access && listener != null);
        }
    }

    @Override public void onListenerConnected() {
        synchronized (LOCK) {
            listener = this;
            session = null;
        }
    }

    @Override public void onListenerDisconnected() {
        synchronized (LOCK) {
            if (listener == this) {
                listener = null;
                session = null;
            }
        }
    }

    @Override public void onDestroy() {
        onListenerDisconnected();
        super.onDestroy();
    }

    private static Session live(Context context) {
        if (listener == null || !granted(context)
                || (session != null && session.deadline <= SystemClock.elapsedRealtime())) session = null;
        return session;
    }

    static JSONObject poll(Context context, String id, Set<String> apps, boolean replies)
            throws JSONException {
        synchronized (LOCK) {
            boolean access = granted(context);
            boolean ready = access && listener != null;
            JSONArray events = new JSONArray();
            Session current = live(context);
            if (ready) {
                if (current == null || !current.id.equals(id) || !current.apps.equals(apps)
                        || current.replies != replies) {
                    session = new Session(id, apps, replies);
                    // Remember pre-existing keys without replaying them or reading their content.
                    if (!apps.isEmpty()) session.rememberActive(listener.getActiveNotifications());
                }
                session.deadline = SystemClock.elapsedRealtime() + LEASE_MS;
                MAIN.removeCallbacks(EXPIRE);
                MAIN.postDelayed(EXPIRE, LEASE_MS);
                for (Event event : session.events.values()) {
                    events.put(new JSONObject().put("app", event.app())
                            .put("token", event.token()).put("reply", event.reply())
                            .put("audible", event.audible()));
                }
                session.events.clear();
                session.actions.values().removeIf(reply -> reply.deadline() <= SystemClock.elapsedRealtime());
            }
            return new JSONObject().put("access", access).put("ready", ready).put("events", events);
        }
    }

    static void pause(String id) {
        synchronized (LOCK) {
            if (session != null && session.id.equals(id)) session = null;
        }
    }

    @Override public void onNotificationPosted(StatusBarNotification posted, RankingMap rankings) {
        synchronized (LOCK) {
            Session current = live(this);
            if (current == null || !current.apps.contains(posted.getPackageName())) return;
            String key = posted.getKey();
            Notification notification = posted.getNotification();
            current.invalidateReply(key);
            if (!current.accepts(posted)) {
                current.events.remove(key);
                return;
            }
            boolean firstPost = current.activeKeys.add(key);
            Ranking rank = new Ranking();
            boolean hasRank = rankings != null && rankings.getRanking(key, rank);
            if (isBackgroundUpdate(notification)
                    || (hasRank && rank.getImportance() == NotificationManager.IMPORTANCE_NONE)) {
                current.events.remove(key);
                return;
            }
            if (!firstPost && (notification.flags & Notification.FLAG_ONLY_ALERT_ONCE) != 0) {
                // Keep a first alert queued between polls, with no action for the changed post.
                current.events.computeIfPresent(key, (ignored, event) ->
                        new Event(event.app(), event.token(), false, event.audible()));
                return;
            }
            current.events.remove(key);
            // Android records actual alerting after channel, grouping and interruption policy.
            boolean audible = hasRank && rank.getImportance() >= NotificationManager.IMPORTANCE_DEFAULT
                    && rank.getChannel() != null && rank.getChannel().getSound() != null
                    && rank.getLastAudiblyAlertedMillis() >= posted.getPostTime();
            String token = UUID.randomUUID().toString();
            String title = current.replies && replyAction(posted) != null ? conversationTitle(notification) : null;
            boolean reply = title != null;
            current.events.put(key, new Event(posted.getPackageName(), token, reply, audible));
            trim(current.events, MAX_EVENTS);
            if (reply) {
                current.actions.put(token, new Reply(key, posted.getPostTime(),
                        SystemClock.elapsedRealtime() + REPLY_MS, title));
                trim(current.actions, MAX_REPLIES);
            }
        }
    }

    @Override public void onNotificationRemoved(StatusBarNotification removed) {
        synchronized (LOCK) {
            if (session == null) return;
            String key = removed.getKey();
            session.activeKeys.remove(key);
            session.events.remove(key);
            session.invalidateReply(key);
        }
    }

    private static boolean isBackgroundUpdate(Notification notification) {
        return (notification.flags & (Notification.FLAG_ONGOING_EVENT | Notification.FLAG_FOREGROUND_SERVICE)) != 0
                || Notification.CATEGORY_PROGRESS.equals(notification.category);
    }

    private static void trim(Map<?, ?> map, int maximum) {
        if (map.size() <= maximum) return;
        Iterator<?> entries = map.keySet().iterator();
        entries.next();
        entries.remove();
    }

    private static String conversationTitle(Notification notification) {
        if (notification.extras == null) return null;
        CharSequence title = notification.extras.getCharSequence(Notification.EXTRA_CONVERSATION_TITLE);
        return title == null ? null : limitedTitle(title);
    }

    static String limitedTitle(CharSequence title) {
        if (title.length() == 0 || title.length() > MAX_TITLE_CODE_POINTS * 2) return null;
        String plain = title.toString();
        if (plain.codePointCount(0, plain.length()) > MAX_TITLE_CODE_POINTS
                || plain.codePoints().anyMatch(codePoint -> {
                    int type = Character.getType(codePoint);
                    return type == Character.CONTROL || type == Character.FORMAT
                            || type == Character.LINE_SEPARATOR || type == Character.PARAGRAPH_SEPARATOR
                            || type == Character.SURROGATE;
                })
                || plain.codePoints().allMatch(Character::isSpaceChar)) return null;
        return plain;
    }

    private static Notification.Action replyAction(StatusBarNotification posted) {
        if (Build.VERSION.SDK_INT < 31) return null;
        Notification.Action[] actions = posted.getNotification().actions;
        if (actions == null) return null;
        for (Notification.Action action : actions) {
            PendingIntent intent = action.actionIntent;
            RemoteInput[] inputs = action.getRemoteInputs();
            if (action.getSemanticAction() == Notification.Action.SEMANTIC_ACTION_REPLY
                    && intent != null && !intent.isImmutable() && !intent.isActivity()
                    && posted.getPackageName().equals(intent.getCreatorPackage())
                    && posted.getUser().equals(intent.getCreatorUserHandle())
                    && !action.isAuthenticationRequired() && inputs != null && inputs.length == 1
                    && inputs[0].getAllowFreeFormInput()) return action;
        }
        return null;
    }

    private record CurrentReply(StatusBarNotification posted, Notification.Action action) {}

    private static CurrentReply currentReply(Session current, Reply reply) {
        if (reply == null || reply.deadline() <= SystemClock.elapsedRealtime()) return null;
        StatusBarNotification[] active = listener.getActiveNotifications(new String[]{reply.key()});
        if (active == null || active.length != 1 || active[0].getPostTime() != reply.postTime()
                || !current.accepts(active[0]) || isBackgroundUpdate(active[0].getNotification())
                || !reply.conversationTitle().equals(conversationTitle(active[0].getNotification()))) return null;
        Notification.Action action = replyAction(active[0]);
        return action == null ? null : new CurrentReply(active[0], action);
    }

    static JSONObject recipient(Context context, String id, String token) throws JSONException {
        synchronized (LOCK) {
            Session current = live(context);
            if (current == null || !current.id.equals(id) || !current.replies) return new JSONObject();
            Reply reply = current.actions.get(token);
            CurrentReply target = currentReply(current, reply);
            if (target == null) return new JSONObject();
            return new JSONObject().put("app", target.posted().getPackageName())
                    .put("title", reply.conversationTitle());
        }
    }

    static void reply(Context context, String id, String token, String text) {
        synchronized (LOCK) {
            Session current = live(context);
            if (current == null || !current.id.equals(id) || !current.replies) return;
            Reply reply = current.actions.remove(token);
            if (reply == null) return;
            boolean sent = false;
            try {
                CurrentReply target = currentReply(current, reply);
                if (target != null) {
                    Notification.Action action = target.action();
                    RemoteInput[] inputs = action.getRemoteInputs();
                    Bundle results = new Bundle();
                    results.putCharSequence(inputs[0].getResultKey(), text);
                    Intent intent = new Intent();
                    RemoteInput.addResultsToIntent(inputs, intent, results);
                    RemoteInput.setResultsSource(intent, RemoteInput.SOURCE_FREE_FORM_INPUT);
                    action.actionIntent.send(context, 0, intent);
                    sent = true;
                }
            } catch (PendingIntent.CanceledException | RuntimeException ignored) {
                // The Android app or notification may have changed while the Mac alert was visible.
            }
            current.results.put(token, sent ? "sent" : "failed");
            trim(current.results, MAX_REPLIES);
        }
    }

    static String result(Context context, String id, String token) {
        synchronized (LOCK) {
            Session current = live(context);
            if (current == null || !current.id.equals(id)) return "failed";
            String result = current.results.remove(token);
            if (result != null) return result;
            return "pending";
        }
    }
}
