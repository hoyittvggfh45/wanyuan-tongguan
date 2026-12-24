package com.fongmi.vodplus.module;

import android.content.Context;
import android.text.InputType;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;

/**
 * 模块 UI 小件工厂（Mihomo 引用，2026-12-24 审计缺类）：
 * 真建 Android View，签名照模块 dex 引用定版。
 */
public final class ModuleUi {

    private ModuleUi() {
    }

    public static final class Input {
        public final LinearLayout view;
        public final EditText editor;

        Input(LinearLayout view, EditText editor) {
            this.view = view;
            this.editor = editor;
        }

        public String text() {
            return editor.getText() == null
                    ? "" : editor.getText().toString();
        }
    }

    public static int dp(Context context, int value) {
        float density = context.getResources().getDisplayMetrics().density;
        return Math.round(value * density);
    }

    public static LinearLayout column(Context context) {
        LinearLayout layout = new LinearLayout(context);
        layout.setOrientation(LinearLayout.VERTICAL);
        layout.setLayoutParams(new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT));
        return layout;
    }

    public static TextView panelTitle(Context context, String text) {
        TextView view = new TextView(context);
        view.setText(text);
        view.setTextSize(16);
        view.setPadding(dp(context, 16), dp(context, 16),
                dp(context, 16), dp(context, 8));
        return view;
    }

    public static Button textButton(Context context, String text,
            final Runnable action) {
        Button button = new Button(context);
        button.setText(text);
        button.setAllCaps(false);
        if (action != null) {
            button.setOnClickListener(v -> action.run());
        }
        return button;
    }

    public static Input input(Context context, String label,
            String initial, boolean password) {
        LinearLayout column = column(context);
        if (label != null && !label.isEmpty()) {
            TextView title = new TextView(context);
            title.setText(label);
            title.setTextSize(13);
            title.setPadding(dp(context, 16), dp(context, 8),
                    dp(context, 16), 0);
            column.addView(title);
        }
        EditText editor = new EditText(context);
        editor.setText(initial == null ? "" : initial);
        editor.setSingleLine(true);
        if (password) {
            editor.setInputType(InputType.TYPE_CLASS_TEXT
                    | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        }
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT);
        params.leftMargin = dp(context, 16);
        params.rightMargin = dp(context, 16);
        editor.setLayoutParams(params);
        column.addView(editor);
        return new Input(column, editor);
    }
}
