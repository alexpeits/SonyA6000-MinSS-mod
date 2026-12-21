package com.a6000.minss;

import android.content.Context;
import android.content.res.AssetManager;
import android.util.Log;

import java.io.BufferedReader;
import java.io.Closeable;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.util.ArrayList;
import java.util.List;

/**
 * Unpacks bundled Min.SS RAM-mod payloads from APK assets/mods/ into the app's
 * own ext2 private directory (context.getFilesDir(), visible on native Linux as
 * /android/data/data/com.a6000.minss/files/), and reads live status from sysfs,
 * procfs, and autorun status/log files.
 */
public final class ModDeployer {
    private static final String TAG = "A6000MinSS";

    // Real NAND flash dir managed by root autorun.sh (crash-persistent guard flags)
    public static final String FLASH_DIR = "/data/local/mods";
    public static final String EXPECTED_KERNEL = "3.0.27_nl-rt106";

    private static final String SYSFS_PARAM_DIR = "/sys/module/iso_min_ss/parameters";
    private static final String ASSET_PREFIX = "mods/";
    private static final String VERSION_FILE = "version.txt";

    private static final String[] PAYLOAD_FILES = new String[] {
        "iso_min_ss.ko",
        "iso_min_ss.sh",
        "gui_patch",
        "gui_min_ss.sh",
        "autorun.sh"
    };

    private static final int[] TV_APEX = new int[] {
        2816, 2901, 2986, 3072, 3157, 3242, 3328, 3413, 3498, 3584,
        3669, 3754, 3840, 3925, 4010, 4096, 4181, 4266, 4352, 4437,
        4522, 4608, 4693, 4778, 4864, 4949, 5034, 5120, 5205, 5290,
        5376, 5461, 5546, 5632, 5717, 5802, 5888, 5973, 6058, 6144,
        6229, 6314, 6400, 6485, 6570, 6656, 6741, 6826, 6912, 6997,
        7082, 7168
    };

    private static final String[] TV_LABEL = new String[] {
        "30\"", "25\"", "20\"", "15\"", "13\"", "10\"", "8\"", "6\"", "5\"", "4\"",
        "3.2\"", "2.5\"", "2\"", "1.6\"", "1.3\"", "1\"", "0.8\"", "0.6\"", "1/2", "0.4\"",
        "1/3", "1/4", "1/5", "1/6", "1/8", "1/10", "1/13", "1/15", "1/20", "1/25",
        "1/30", "1/40", "1/50", "1/60", "1/80", "1/100", "1/125", "1/160", "1/200", "1/250",
        "1/320", "1/400", "1/500", "1/640", "1/800", "1/1000", "1/1250", "1/1600", "1/2000", "1/2500",
        "1/3200", "1/4000"
    };

    private ModDeployer() {}

    public static File getAppModsDir(Context ctx) {
        File dir = ctx.getFilesDir();
        if (dir == null) {
            dir = new File("/data/data/com.a6000.minss/files");
        }
        return dir;
    }

    /**
     * Ensures all bundled mod files are extracted to context.getFilesDir().
     * Only writes when missing, corrupt (0 bytes), or version.txt changed.
     *
     * @return null on success, or an error description on failure.
     */
    public static synchronized String ensureDeployed(Context ctx, boolean force) {
        AssetManager assets = ctx.getAssets();
        String bundledVer = readAssetText(assets, ASSET_PREFIX + VERSION_FILE);
        if (bundledVer == null || bundledVer.length() == 0) {
            return "Missing bundled mods/version.txt";
        }

        File dir = getAppModsDir(ctx);
        if (!force && isUpToDate(dir, bundledVer)) {
            return null;
        }

        if (!dir.exists() && !dir.mkdirs()) {
            return "Failed to create " + dir.getPath();
        }

        for (int i = 0; i < PAYLOAD_FILES.length; i++) {
            String name = PAYLOAD_FILES[i];
            String err = copyAssetAtomically(assets, ASSET_PREFIX + name, new File(dir, name));
            if (err != null) {
                return err;
            }
        }

        // Write version.txt last so an interrupted deploy retries on next boot
        String verErr = copyAssetAtomically(
                assets, ASSET_PREFIX + VERSION_FILE, new File(dir, VERSION_FILE));
        if (verErr != null) {
            return verErr;
        }

        Log.i(TAG, "Deployed mod payloads (" + bundledVer + ") to " + dir.getPath());
        return null;
    }

    private static boolean isUpToDate(File dir, String bundledVer) {
        if (!dir.isDirectory()) {
            return false;
        }
        String installedVer = readTrimmedFile(new File(dir, VERSION_FILE).getPath());
        if (installedVer == null || !installedVer.equals(bundledVer)) {
            return false;
        }
        for (int i = 0; i < PAYLOAD_FILES.length; i++) {
            File f = new File(dir, PAYLOAD_FILES[i]);
            if (!f.isFile() || f.length() <= 0L) {
                return false;
            }
        }
        return true;
    }

    private static String copyAssetAtomically(AssetManager assets, String assetPath, File dst) {
        File tmp = new File(dst.getParentFile(), dst.getName() + ".tmp");
        InputStream in = null;
        FileOutputStream out = null;
        try {
            in = assets.open(assetPath);
            out = new FileOutputStream(tmp);
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) >= 0) {
                if (n > 0) {
                    out.write(buf, 0, n);
                }
            }
            out.flush();
            try {
                out.getFD().sync();
            } catch (IOException ignored) {
                // Best-effort sync
            }
            closeQuietly(out);
            out = null;
            closeQuietly(in);
            in = null;

            if (dst.exists() && !dst.delete()) {
                return "Cannot replace " + dst.getPath();
            }
            if (!tmp.renameTo(dst)) {
                return "Cannot rename " + tmp.getName() + " -> " + dst.getName();
            }
            return null;
        } catch (IOException e) {
            Log.e(TAG, "Deploy error for " + assetPath, e);
            if (tmp.exists()) {
                tmp.delete();
            }
            return "Failed to extract " + dst.getName() + ": " + e.getMessage();
        } finally {
            closeQuietly(out);
            closeQuietly(in);
        }
    }

    private static String readAssetText(AssetManager assets, String assetPath) {
        InputStream in = null;
        BufferedReader br = null;
        try {
            in = assets.open(assetPath);
            br = new BufferedReader(new InputStreamReader(in, "UTF-8"));
            String line = br.readLine();
            return line != null ? line.trim() : null;
        } catch (IOException e) {
            Log.e(TAG, "Cannot read asset " + assetPath, e);
            return null;
        } finally {
            closeQuietly(br);
            closeQuietly(in);
        }
    }

    public static String getKernelRelease() {
        String rel = readTrimmedFile("/proc/sys/kernel/osrelease");
        return rel != null ? rel : "unknown";
    }

    public static boolean isExpectedKernel() {
        return EXPECTED_KERNEL.equals(getKernelRelease());
    }

    public static boolean isAeLoaded() {
        return new File(SYSFS_PARAM_DIR + "/mode").exists();
    }

    public static boolean isAeOverrideActive() {
        if (!isAeLoaded()) {
            return false;
        }
        String mode = readTrimmedFile(SYSFS_PARAM_DIR + "/mode");
        return "1".equals(mode) || "2".equals(mode);
    }

    public static String getAeSettingSummary() {
        if (!isAeLoaded()) {
            return "Inactive (module not loaded)";
        }
        String mode = readTrimmedFile(SYSFS_PARAM_DIR + "/mode");
        String ev = readTrimmedFile(SYSFS_PARAM_DIR + "/ev_shift");
        String ftv = readTrimmedFile(SYSFS_PARAM_DIR + "/fixed_tv");

        if ("0".equals(mode)) {
            return "Off (press Apply Min.SS mod)";
        } else if ("1".equals(mode)) {
            return "AUTO " + decodeEvShift(ev);
        } else if ("2".equals(mode)) {
            return "Min.SS " + decodeTv(ftv);
        }
        return "mode=" + safeStr(mode);
    }

    public static String getAeHits() {
        if (!isAeLoaded()) {
            return "-";
        }
        String hits = readTrimmedFile(SYSFS_PARAM_DIR + "/hits");
        return (hits != null && hits.length() > 0) ? hits : "0";
    }

    private static String decodeEvShift(String ev) {
        if ("-2".equals(ev)) return "SLW- (-2 EV)";
        if ("-1".equals(ev)) return "SLOW (-1 EV)";
        if ("0".equals(ev)) return "STD (0 EV)";
        if ("1".equals(ev)) return "FAST (+1 EV)";
        if ("2".equals(ev)) return "FST+ (+2 EV)";
        return safeStr(ev) + " EV";
    }

    private static String decodeTv(String ftv) {
        if (ftv == null) return "?";
        int val;
        try {
            val = Integer.parseInt(ftv);
        } catch (NumberFormatException e) {
            return ftv;
        }
        for (int i = 0; i < TV_APEX.length; i++) {
            if (TV_APEX[i] == val) {
                return TV_LABEL[i];
            }
        }
        return "Tv=" + ftv;
    }

    public static String getGuiStatus(Context ctx) {
        String s = readTrimmedFile(new File(getAppModsDir(ctx), "gui_status.txt").getPath());
        return (s != null && s.length() > 0) ? s : "UNKNOWN";
    }

    public static boolean isGuiLoaded(Context ctx) {
        return "LOADED".equals(getGuiStatus(ctx));
    }

    public static String getInstalledVersion(Context ctx) {
        String s = readTrimmedFile(new File(getAppModsDir(ctx), VERSION_FILE).getPath());
        return (s != null && s.length() > 0) ? s : "not deployed";
    }

    public static String getFormattedSha256(Context ctx) {
        String ver = getInstalledVersion(ctx);
        int dash = ver.indexOf('-');
        if (dash > 0 && dash + 1 < ver.length()) {
            return ver.substring(dash + 1);
        }
        return ver;
    }

    public static boolean isAutoStartDisabled(Context ctx) {
        return new File(getAppModsDir(ctx), "disabled").exists()
                || new File(FLASH_DIR, "disabled").exists();
    }

    public static boolean setAutoStartDisabled(Context ctx, boolean disable) {
        File dir = getAppModsDir(ctx);
        if (!dir.exists()) {
            dir.mkdirs();
        }
        File flag = new File(dir, "disabled");
        boolean ok;
        if (disable) {
            FileOutputStream out = null;
            try {
                out = new FileOutputStream(flag);
                out.write("1\n".getBytes("UTF-8"));
                out.flush();
                ok = true;
            } catch (IOException e) {
                Log.e(TAG, "Cannot write disabled flag", e);
                ok = false;
            } finally {
                closeQuietly(out);
            }
        } else {
            ok = !flag.exists() || flag.delete();
        }
        // Mirror to real NAND flash via root autorun.sh so instant battery pull preserves it too
        if (NativeShell.isAvailable() && isExpectedKernel()) {
            NativeShell.execAutorun(ctx, disable ? "disable" : "enable");
        }
        return ok;
    }

    public static boolean isBootLoopGuardTripped() {
        return new File(FLASH_DIR, ".boot_pending").exists();
    }

    public static String getBootLogTail(Context ctx, int maxLines) {
        File f = new File(getAppModsDir(ctx), "boot.log");
        if (!f.isFile()) {
            return "(no boot.log yet)";
        }
        FileInputStream in = null;
        BufferedReader br = null;
        try {
            in = new FileInputStream(f);
            br = new BufferedReader(new InputStreamReader(in, "UTF-8"));
            List<String> lines = new ArrayList<String>();
            String line;
            while ((line = br.readLine()) != null) {
                lines.add(line);
            }
            if (lines.size() == 0) {
                return "(boot.log is empty)";
            }
            int start = lines.size() - maxLines;
            if (start < 0) start = 0;
            StringBuilder sb = new StringBuilder();
            for (int i = start; i < lines.size(); i++) {
                if (i > start) sb.append('\n');
                sb.append(lines.get(i));
            }
            return sb.toString();
        } catch (IOException e) {
            return "(cannot read boot.log: " + e.getMessage() + ")";
        } finally {
            closeQuietly(br);
            closeQuietly(in);
        }
    }

    public static String readTrimmedFile(String path) {
        File f = new File(path);
        if (!f.isFile()) {
            return null;
        }
        FileInputStream in = null;
        BufferedReader br = null;
        try {
            in = new FileInputStream(f);
            br = new BufferedReader(new InputStreamReader(in, "UTF-8"));
            String line = br.readLine();
            return line != null ? line.trim() : "";
        } catch (IOException e) {
            return null;
        } finally {
            closeQuietly(br);
            closeQuietly(in);
        }
    }

    private static String safeStr(String s) {
        return s != null ? s : "?";
    }

    private static void closeQuietly(Closeable c) {
        if (c != null) {
            try {
                c.close();
            } catch (IOException ignored) {
                // ignore
            }
        }
    }
}
