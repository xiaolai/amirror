package app.amirror.helper;

import android.app.Activity;
import android.os.Build;
import android.view.View;
import android.view.WindowInsets;
import android.widget.Button;

final class ScreenLayout {
    private ScreenLayout() { }

    static void safeArea(Activity activity, View root) {
        if (Build.VERSION.SDK_INT >= 30) {
            activity.getWindow().setDecorFitsSystemWindows(false);
            root.setOnApplyWindowInsetsListener((view, windowInsets) -> {
                android.graphics.Insets safe = windowInsets.getInsets(
                        WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                view.setPadding(safe.left, safe.top, safe.right, safe.bottom);
                return windowInsets;
            });
        }
    }

    static int dp(Activity activity, int dp) {
        return Math.round(dp * activity.getResources().getDisplayMetrics().density);
    }

    static Button button(Activity activity, int label, View.OnClickListener action) {
        Button button = new Button(activity);
        button.setText(label);
        button.setMinHeight(dp(activity, 48));
        button.setOnClickListener(action);
        return button;
    }
}
