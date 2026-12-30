package com.fongmi.vodplus.module;

import android.content.Context;
import android.text.InputType;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.view.View;
import android.widget.HorizontalScrollView;
import android.widget.RadioButton;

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

    // ---- sdk12 小件（自写简单实现） ----
    public static Button button(Context context, String title,
            Runnable action) {
        return textButton(context, title, action);
    }

    public static Button primary(Context context, String title,
            Runnable action) {
        Button button = textButton(context, title, action);
        button.setTextSize(16);
        return button;
    }

    public static RadioButton radio(Context context, String title) {
        RadioButton view = new RadioButton(context);
        view.setText(title);
        return view;
    }

    public static View tabs(Context context, String[] titles, int current,
            java.util.function.IntConsumer selected) {
        LinearLayout row = new LinearLayout(context);
        row.setOrientation(LinearLayout.HORIZONTAL);
        if (titles != null) {
            for (int i = 0; i < titles.length; i++) {
                final int index = i;
                Button button = textButton(context, titles[i],
                        () -> {
                            if (selected != null) selected.accept(index);
                        });
                button.setEnabled(i != current);
                row.addView(button);
            }
        }
        HorizontalScrollView scroll = new HorizontalScrollView(context);
        scroll.addView(row);
        return scroll;
    }

    public static View card(Context context, View content,
            Runnable click) {
        LinearLayout box = column(context);
        int pad = dp(context, 12);
        box.setPadding(pad, pad, pad, pad);
        if (content != null) box.addView(content);
        if (click != null) box.setOnClickListener(v -> click.run());
        return box;
    }

    public static TextView label(Context context, CharSequence text,
            PageWidgets.Text role) {
        TextView view = new TextView(context);
        view.setText(text);
        float size = 14;
        if (role == PageWidgets.Text.TITLE) size = 20;
        else if (role == PageWidgets.Text.HEADING) size = 16;
        else if (role == PageWidgets.Text.CAPTION) size = 11;
        view.setTextSize(size);
        return view;
    }

    public static View assistChip(Context context, String title) {
        return textButton(context, title, null);
    }
}
