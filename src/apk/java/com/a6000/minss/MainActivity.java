package com.a6000.minss;

import android.app.Activity;
import android.graphics.Typeface;
import android.os.Bundle;
import android.os.Handler;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

/**
 * Clean Sony A6000 landscape D-pad UI for the RAM-only ISO AUTO Min. SS mod.
 *
 * - Top header with glanceable STATUS pill (ACTIVE / APPLYING / REMOVING / NOT LOADED)
 * - Color-coded status card separating module state from active Min.SS setting
 * - 2x2 D-pad button grid: Apply Min.SS mod | Turn off Min.SS mod, AutoStart | Exit
 * - Automatic 500ms state-driven polling so status & logs refresh immediately after every action
 * - Always-visible quick controls cheatsheet and boot.log at the bottom
 * - Apply and Turn off are the Min.SS on/off switch; the camera controls only edit the speed
 */
public class MainActivity extends Activity
        implements Runnable, View.OnClickListener, View.OnFocusChangeListener {
    private static final int COLOR_BG = 0xFF101216;
    private static final int COLOR_CARD = 0xFF1A1E24;
    private static final int COLOR_HINT_BG = 0xFF151920;
    private static final int COLOR_ACCENT = 0xFFE67E00;
    private static final int COLOR_BTN_IDLE = 0xFF282E38;
    private static final int COLOR_BTN_FOCUS = 0xFFE67E00;
    private static final int COLOR_TEXT = 0xFFF0F2F5;
    private static final int COLOR_MUTED = 0xFF9EA7B3;
    private static final int COLOR_CREDIT = 0xFF5C6470;
    private static final int COLOR_GREEN = 0xFF4CD964;
    private static final int COLOR_GREEN_BG = 0xFF173824;
    private static final int COLOR_AMBER = 0xFFFFB74D;
    private static final int COLOR_AMBER_BG = 0xFF3A2B14;
    private static final int COLOR_RED = 0xFFFF6B6B;
    private static final int COLOR_RED_BG = 0xFF3D1919;
    private static final int COLOR_LOG_BG = 0xFF0A0C0F;
    private static final int COLOR_LOG_TEXT = 0xFFC5D1DE;

    private static final int WAIT_NONE = 0;
    private static final int WAIT_LOAD = 1;
    private static final int WAIT_UNLOAD = 2;
    private static final int WAIT_STATUS = 3;
    private static final long POLL_INTERVAL_MS = 500L;

    private final Handler mHandler = new Handler();

    private TextView mStatusBadge;
    private TextView mValKernel;
    private TextView mValLogic;
    private TextView mValGui;
    private TextView mValSetting;
    private TextView mValAutoStart;
    private TextView mValSha;
    private LinearLayout mRowIpcErr;
    private TextView mValIpcErr;

    private Button mBtnLoad;
    private Button mBtnUnload;
    private Button mBtnAutoStart;
    private Button mBtnExit;

    private TextView mDiagSummary;
    private TextView mLogView;

    private String mErrorStatus = null;
    private int mWaitMode = WAIT_NONE;
    private int mPollTicksLeft = 0;

    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        String deployErr = ModDeployer.ensureDeployed(this, false);
        if (deployErr != null) {
            mErrorStatus = "DEPLOY ERROR";
        }

        ScrollView scroll = new ScrollView(this);
        scroll.setBackgroundColor(COLOR_BG);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(14, 10, 14, 12);

        // 1. Header bar: Title + glanceable Status pill
        LinearLayout header = new LinearLayout(this);
        header.setOrientation(LinearLayout.HORIZONTAL);
        header.setPadding(0, 0, 0, 6);

        TextView title = new TextView(this);
        title.setText("A6000 Min.SS v" + BuildConfig.VERSION_NAME);
        title.setTextSize(17.0f);
        title.setTextColor(COLOR_ACCENT);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        title.setGravity(Gravity.LEFT | Gravity.CENTER_VERTICAL);
        header.addView(title, new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1.0f));

        mStatusBadge = new TextView(this);
        mStatusBadge.setTextSize(11.5f);
        mStatusBadge.setTypeface(Typeface.DEFAULT_BOLD);
        mStatusBadge.setPadding(10, 3, 10, 3);
        mStatusBadge.setGravity(Gravity.CENTER);
        header.addView(mStatusBadge, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        root.addView(header);

        // 2. Clean two-column color-coded status card
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setBackgroundColor(COLOR_CARD);
        card.setPadding(10, 7, 10, 7);
        LinearLayout.LayoutParams cardLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        cardLp.setMargins(0, 0, 0, 6);

        mValKernel = addStatusRow(card, "Camera Kernel");
        mValLogic = addStatusRow(card, "Min.SS Logic Module");
        mValGui = addStatusRow(card, "Min.SS GUI Module");
        mValSetting = addStatusRow(card, "Min.SS Current Setting");
        mValAutoStart = addStatusRow(card, "AutoStart");
        mValSha = addStatusRow(card, "Mod SHA-256");

        // Error-only IPC row (hidden unless libminss_ipc.so failed to load)
        mRowIpcErr = new LinearLayout(this);
        mRowIpcErr.setOrientation(LinearLayout.HORIZONTAL);
        mRowIpcErr.setPadding(0, 2, 0, 1);
        TextView ipcErrKey = new TextView(this);
        ipcErrKey.setText("IPC Error");
        ipcErrKey.setTextSize(12.0f);
        ipcErrKey.setTextColor(COLOR_RED);
        ipcErrKey.setTypeface(Typeface.DEFAULT_BOLD);
        mRowIpcErr.addView(ipcErrKey, new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 0.42f));
        mValIpcErr = new TextView(this);
        mValIpcErr.setTextSize(12.0f);
        mValIpcErr.setTextColor(COLOR_RED);
        mRowIpcErr.addView(mValIpcErr, new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 0.58f));
        mRowIpcErr.setVisibility(View.GONE);
        card.addView(mRowIpcErr);

        root.addView(card, cardLp);

        // 3. D-pad 2x2 Button Grid: Row 1 (Apply | Remove), Row 2 (AutoStart | Exit)
        LinearLayout row1 = new LinearLayout(this);
        row1.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams row1Lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        row1Lp.setMargins(0, 0, 0, 6);

        mBtnLoad = createButton("Apply Min.SS mod");
        mBtnUnload = createButton("Turn off Min.SS mod");
        row1.addView(mBtnLoad, gridButtonLp(0, 4));
        row1.addView(mBtnUnload, gridButtonLp(4, 0));
        root.addView(row1, row1Lp);

        LinearLayout row2 = new LinearLayout(this);
        row2.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams row2Lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        row2Lp.setMargins(0, 0, 0, 8);

        mBtnAutoStart = createButton("AutoStart: ON");
        mBtnExit = createButton("Exit");
        row2.addView(mBtnAutoStart, gridButtonLp(0, 4));
        row2.addView(mBtnExit, gridButtonLp(4, 0));
        root.addView(row2, row2Lp);

        // 5. Always-visible quick controls cheatsheet
        LinearLayout hintBox = new LinearLayout(this);
        hintBox.setOrientation(LinearLayout.VERTICAL);
        hintBox.setBackgroundColor(COLOR_HINT_BG);
        hintBox.setPadding(10, 6, 10, 6);

        TextView hintTitle = new TextView(this);
        hintTitle.setText("Controls (A mode + ISO AUTO):");
        hintTitle.setTextColor(COLOR_ACCENT);
        hintTitle.setTextSize(11.0f);
        hintTitle.setTypeface(Typeface.DEFAULT_BOLD);
        hintBox.addView(hintTitle);

        TextView hintBody = new TextView(this);
        hintBody.setText(
                "Apply turns Min.SS on, Turn off restores stock camera behaviour\n"
                + "Hold ISO (Right) >= 0.4s: start or stop setting Min.SS (label turns red)\n"
                + "While red, the S/S dial/wheel changes Min.SS   |   MENU: Exit app");
        hintBody.setTextColor(COLOR_MUTED);
        hintBody.setTextSize(10.5f);
        hintBox.addView(hintBody);
        root.addView(hintBox);

        // 6. Subtle credit line centered between Controls box and Diagnostics
        TextView credit = new TextView(this);
        credit.setText("Made by https://github.com/vasilylun");
        credit.setTextColor(COLOR_CREDIT);
        credit.setTextSize(10.0f);
        credit.setGravity(Gravity.CENTER);
        credit.setPadding(0, 6, 0, 10);
        root.addView(credit, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        // 7. Always-visible Diagnostics & boot.log at the bottom
        mDiagSummary = new TextView(this);
        mDiagSummary.setTextColor(COLOR_MUTED);
        mDiagSummary.setTextSize(10.5f);
        mDiagSummary.setTypeface(Typeface.MONOSPACE);
        mDiagSummary.setPadding(2, 4, 2, 4);
        root.addView(mDiagSummary);

        mLogView = new TextView(this);
        mLogView.setBackgroundColor(COLOR_LOG_BG);
        mLogView.setTextColor(COLOR_LOG_TEXT);
        mLogView.setTextSize(10.0f);
        mLogView.setTypeface(Typeface.MONOSPACE);
        mLogView.setPadding(8, 6, 8, 6);
        root.addView(mLogView);

        scroll.addView(root);
        setContentView(scroll);

        mBtnLoad.requestFocus();
        styleButton(mBtnLoad, true);
    }

    protected void onResume() {
        super.onResume();
        refreshUi();
        if (NativeShell.isAvailable() && ModDeployer.isExpectedKernel()) {
            NativeShell.execAutorun(this, "status");
            startPolling(WAIT_STATUS, 6);
        }
    }

    protected void onPause() {
        super.onPause();
        stopPolling();
    }

    public void run() {
        refreshUi();

        boolean aeLoaded = ModDeployer.isAeLoaded();
        boolean guiLoaded = ModDeployer.isGuiLoaded(this);
        String guiRaw = ModDeployer.getGuiStatus(this);
        boolean guardTripped = ModDeployer.isBootLoopGuardTripped();

        boolean done = false;
        if (mWaitMode == WAIT_LOAD) {
            if (aeLoaded && guiLoaded) {
                mErrorStatus = null;
                mWaitMode = WAIT_NONE;
                refreshUi();
                // Keep polling briefly while the 3s boot-loop guard clears
                if (guardTripped) {
                    mWaitMode = WAIT_STATUS;
                    mPollTicksLeft = 10;
                    mHandler.postDelayed(this, POLL_INTERVAL_MS);
                    return;
                }
                done = true;
            } else if (isErrorGuiStatus(guiRaw)) {
                mErrorStatus = "ERROR: " + guiRaw;
                mWaitMode = WAIT_NONE;
                refreshUi();
                done = true;
            }
        } else if (mWaitMode == WAIT_UNLOAD) {
            if (!aeLoaded && !guiLoaded && !"REMOVING...".equals(guiRaw)) {
                mErrorStatus = null;
                mWaitMode = WAIT_NONE;
                refreshUi();
                done = true;
            }
        } else if (mWaitMode == WAIT_STATUS) {
            if (mPollTicksLeft <= 1 && !(guardTripped && aeLoaded)) {
                done = true;
            }
        } else {
            done = true;
        }

        if (!done && mPollTicksLeft > 0) {
            mPollTicksLeft--;
            mHandler.postDelayed(this, POLL_INTERVAL_MS);
        } else if (!done) {
            // Timed out waiting for transition; refresh once more via status
            mWaitMode = WAIT_NONE;
            refreshUi();
        }
    }

    private boolean isErrorGuiStatus(String s) {
        if (s == null) return false;
        return s.indexOf("FAIL") >= 0
                || s.indexOf("MISSING") >= 0
                || s.indexOf("UNSUPPORTED") >= 0
                || s.indexOf("NOT FOUND") >= 0;
    }

    public void onClick(View v) {
        if (v == mBtnLoad) {
            onLoadClicked();
        } else if (v == mBtnUnload) {
            onUnloadClicked();
        } else if (v == mBtnAutoStart) {
            onToggleAutoStart();
        } else if (v == mBtnExit) {
            finish();
        }
    }

    public void onFocusChange(View v, boolean hasFocus) {
        if (v instanceof Button) {
            styleButton((Button) v, hasFocus);
        }
    }

    public boolean onKeyDown(int keyCode, KeyEvent event) {
        if (keyCode == KeyEvent.KEYCODE_MENU || keyCode == KeyEvent.KEYCODE_BACK) {
            finish();
            return true;
        }
        return super.onKeyDown(keyCode, event);
    }

    private TextView addStatusRow(LinearLayout parent, String label) {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setPadding(0, 2, 0, 2);

        TextView key = new TextView(this);
        key.setText(label);
        key.setTextSize(12.0f);
        key.setTextColor(COLOR_MUTED);
        row.addView(key, new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 0.42f));

        TextView val = new TextView(this);
        val.setTextSize(12.0f);
        val.setTextColor(COLOR_TEXT);
        val.setTypeface(Typeface.DEFAULT_BOLD);
        row.addView(val, new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 0.58f));

        parent.addView(row);
        return val;
    }

    private Button createButton(String label) {
        Button btn = new Button(this);
        btn.setText(label);
        btn.setTextSize(12.5f);
        btn.setTypeface(Typeface.DEFAULT_BOLD);
        btn.setGravity(Gravity.CENTER);
        btn.setPadding(8, 8, 8, 8);
        btn.setFocusable(true);
        btn.setFocusableInTouchMode(false);
        btn.setOnFocusChangeListener(this);
        btn.setOnClickListener(this);
        styleButton(btn, false);
        return btn;
    }

    private LinearLayout.LayoutParams gridButtonLp(int leftMargin, int rightMargin) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1.0f);
        lp.setMargins(leftMargin, 0, rightMargin, 0);
        return lp;
    }

    private void styleButton(Button btn, boolean focused) {
        if (focused) {
            btn.setBackgroundColor(COLOR_BTN_FOCUS);
            btn.setTextColor(0xFF000000);
        } else {
            btn.setBackgroundColor(COLOR_BTN_IDLE);
            btn.setTextColor(COLOR_TEXT);
        }
    }

    private void onLoadClicked() {
        mErrorStatus = null;
        if (!ModDeployer.isExpectedKernel()) {
            mErrorStatus = "UNSUPPORTED KERNEL";
            refreshUi();
            return;
        }
        String err = ModDeployer.ensureDeployed(this, true);
        if (err != null) {
            mErrorStatus = "DEPLOY FAILED";
            refreshUi();
            return;
        }
        int rc = NativeShell.execAutorun(this, "force");
        if (rc == 0) {
            startPolling(WAIT_LOAD, 24);
        } else {
            mErrorStatus = "IPC ERROR (" + rc + ")";
        }
        refreshUi();
    }

    private void onUnloadClicked() {
        mErrorStatus = null;
        int rc = NativeShell.execAutorun(this, "unload");
        if (rc == 0) {
            startPolling(WAIT_UNLOAD, 24);
        } else {
            mErrorStatus = "IPC ERROR (" + rc + ")";
        }
        refreshUi();
    }

    private void onToggleAutoStart() {
        mErrorStatus = null;
        boolean currentlyDisabled = ModDeployer.isAutoStartDisabled(this);
        boolean ok = ModDeployer.setAutoStartDisabled(this, !currentlyDisabled);
        if (ok) {
            startPolling(WAIT_STATUS, 8);
        } else {
            mErrorStatus = "AUTOSTART WRITE ERROR";
        }
        refreshUi();
    }

    private void startPolling(int mode, int maxTicks) {
        mHandler.removeCallbacks(this);
        mWaitMode = mode;
        mPollTicksLeft = maxTicks;
        mHandler.postDelayed(this, POLL_INTERVAL_MS);
    }

    private void stopPolling() {
        mHandler.removeCallbacks(this);
        mWaitMode = WAIT_NONE;
        mPollTicksLeft = 0;
    }

    private void refreshUi() {
        String kernel = ModDeployer.getKernelRelease();
        boolean kernelOk = ModDeployer.isExpectedKernel();
        boolean aeLoaded = ModDeployer.isAeLoaded();
        boolean guiLoaded = ModDeployer.isGuiLoaded(this);
        String guiRaw = ModDeployer.getGuiStatus(this);
        boolean overrideOn = ModDeployer.isAeOverrideActive();
        boolean autoDisabled = ModDeployer.isAutoStartDisabled(this);
        boolean guardTripped = ModDeployer.isBootLoopGuardTripped();

        // Top glanceable badge (single status indicator for progress, errors, and state)
        if (!kernelOk) {
            mStatusBadge.setText("UNSUPPORTED");
            mStatusBadge.setTextColor(COLOR_RED);
            mStatusBadge.setBackgroundColor(COLOR_RED_BG);
        } else if (mWaitMode == WAIT_LOAD || "LOADING...".equals(guiRaw)) {
            mStatusBadge.setText("APPLYING...");
            mStatusBadge.setTextColor(COLOR_AMBER);
            mStatusBadge.setBackgroundColor(COLOR_AMBER_BG);
        } else if (mWaitMode == WAIT_UNLOAD || "REMOVING...".equals(guiRaw)) {
            mStatusBadge.setText("REMOVING...");
            mStatusBadge.setTextColor(COLOR_AMBER);
            mStatusBadge.setBackgroundColor(COLOR_AMBER_BG);
        } else if (mErrorStatus != null) {
            mStatusBadge.setText(mErrorStatus);
            mStatusBadge.setTextColor(COLOR_RED);
            mStatusBadge.setBackgroundColor(COLOR_RED_BG);
        } else if (aeLoaded && guiLoaded) {
            mStatusBadge.setText("STATUS: ACTIVE");
            mStatusBadge.setTextColor(COLOR_GREEN);
            mStatusBadge.setBackgroundColor(COLOR_GREEN_BG);
        } else if (aeLoaded || guiLoaded) {
            mStatusBadge.setText("STATUS: PARTIAL");
            mStatusBadge.setTextColor(COLOR_AMBER);
            mStatusBadge.setBackgroundColor(COLOR_AMBER_BG);
        } else {
            mStatusBadge.setText("STATUS: NOT LOADED");
            mStatusBadge.setTextColor(COLOR_AMBER);
            mStatusBadge.setBackgroundColor(COLOR_AMBER_BG);
        }

        // Camera Kernel
        mValKernel.setText(kernel + (kernelOk ? " (OK)" : " (Unsupported)"));
        mValKernel.setTextColor(kernelOk ? COLOR_GREEN : COLOR_RED);

        // Min.SS Logic Module
        mValLogic.setText(aeLoaded ? "Loaded" : "Not loaded");
        mValLogic.setTextColor(aeLoaded ? COLOR_GREEN : COLOR_AMBER);

        // Min.SS GUI Module
        if (guiLoaded) {
            mValGui.setText("Loaded");
            mValGui.setTextColor(COLOR_GREEN);
        } else if ("LOADING...".equals(guiRaw)) {
            mValGui.setText("Loading...");
            mValGui.setTextColor(COLOR_AMBER);
        } else if ("REMOVING...".equals(guiRaw)) {
            mValGui.setText("Removing...");
            mValGui.setTextColor(COLOR_AMBER);
        } else if ("NOT LOADED".equals(guiRaw) || "UNKNOWN".equals(guiRaw)) {
            mValGui.setText("Not loaded");
            mValGui.setTextColor(COLOR_AMBER);
        } else {
            mValGui.setText(guiRaw);
            mValGui.setTextColor(COLOR_RED);
        }

        // Min.SS Current Setting (separate from module load state)
        mValSetting.setText(ModDeployer.getAeSettingSummary());
        if (overrideOn) {
            mValSetting.setTextColor(COLOR_GREEN);
        } else {
            mValSetting.setTextColor(COLOR_MUTED);
        }

        // AutoStart
        if (autoDisabled) {
            mValAutoStart.setText("OFF (disabled by user)");
            mValAutoStart.setTextColor(COLOR_AMBER);
        } else if (guardTripped) {
            if (aeLoaded) {
                mValAutoStart.setText("ON (stabilizing...)");
                mValAutoStart.setTextColor(COLOR_AMBER);
            } else {
                mValAutoStart.setText("PAUSED (boot guard; tap Apply)");
                mValAutoStart.setTextColor(COLOR_RED);
            }
        } else {
            mValAutoStart.setText("ON (persists across battery pull)");
            mValAutoStart.setTextColor(COLOR_GREEN);
        }

        // Mod SHA-256
        mValSha.setText(ModDeployer.getFormattedSha256(this));
        mValSha.setTextColor(COLOR_TEXT);

        // Error-only IPC row
        if (!NativeShell.isAvailable()) {
            mRowIpcErr.setVisibility(View.VISIBLE);
            mValIpcErr.setText(String.valueOf(NativeShell.getLoadError()));
        } else {
            mRowIpcErr.setVisibility(View.GONE);
        }

        // AutoStart button label
        mBtnAutoStart.setText(autoDisabled ? "AutoStart: OFF" : "AutoStart: ON");

        // Always-visible Diagnostics & boot.log
        String ipc = NativeShell.isAvailable()
                ? "READY (bootin UIPC)"
                : "ERROR (" + NativeShell.getLoadError() + ")";
        mDiagSummary.setText("IPC: " + ipc + "   |   AE Hook Hits: " + ModDeployer.getAeHits());
        mLogView.setText(ModDeployer.getBootLogTail(this, 8));
    }
}
