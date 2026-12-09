// Runs on the phone (via app_process, as the adb shell user): prints each app's launcher icon as a PNG, so the
// Mac can show it on that app's notifications.
//
// Usage: app_process / PairedIcon <size> <package> [<package> ...]
// Output: one line per package: "<package> <base64 PNG>", or "<package> -" if it has no icon.
//
// Uses only reflection, so it compiles without the Android SDK (see build.sh). Gets a system Context the same way
// scrcpy's server does.
import java.io.ByteArrayOutputStream;
import java.io.OutputStream;
import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.util.Base64;

public final class PairedIcon {
    public static void main(String[] args) throws Exception {
        int size = Integer.parseInt(args[0]);
        Class<?> looper = Class.forName("android.os.Looper");
        if (looper.getMethod("getMainLooper").invoke(null) == null) looper.getMethod("prepareMainLooper").invoke(null);
        Class<?> at = Class.forName("android.app.ActivityThread");
        Constructor<?> ctor = at.getDeclaredConstructor();
        ctor.setAccessible(true);
        Object thread = ctor.newInstance();
        Field current = at.getDeclaredField("sCurrentActivityThread");
        current.setAccessible(true);
        current.set(null, thread);
        // Android 13+: the thread needs a ConfigurationController before it can hand out a Context with resources
        // (same workaround as scrcpy's server).
        try {
            Class<?> cc = Class.forName("android.app.ConfigurationController");
            Class<?> internal = Class.forName("android.app.ActivityThreadInternal");
            Constructor<?> make = cc.getDeclaredConstructor(internal);
            make.setAccessible(true);
            Field f = at.getDeclaredField("mConfigurationController");
            f.setAccessible(true);
            f.set(thread, make.newInstance(thread));
        } catch (ClassNotFoundException older) {
            // Android 12 and earlier: not needed
        }
        Method getSystemContext = at.getDeclaredMethod("getSystemContext");
        getSystemContext.setAccessible(true);
        Object context = getSystemContext.invoke(thread);
        Object pm = context.getClass().getMethod("getPackageManager").invoke(context);

        Class<?> bitmap = Class.forName("android.graphics.Bitmap");
        Class<?> config = Class.forName("android.graphics.Bitmap$Config");
        Class<?> canvasClass = Class.forName("android.graphics.Canvas");
        Class<?> format = Class.forName("android.graphics.Bitmap$CompressFormat");
        Object argb = enumValue(config, "ARGB_8888");
        Object png = enumValue(format, "PNG");
        Method getIcon = pm.getClass().getMethod("getApplicationIcon", String.class);
        Class<?> appInfo = Class.forName("android.content.pm.ApplicationInfo");
        Method getInfo = pm.getClass().getMethod("getApplicationInfo", String.class, int.class);
        Method getLabel = pm.getClass().getMethod("getApplicationLabel", appInfo);

        // "thumbs" then base64-encoded file paths: a small JPEG thumbnail of each photo or video (for Paired's
        // Recents shelf), "path-b64 jpeg-b64" per line, or "path-b64 -" when there's none.
        if (args.length > 1 && args[1].equals("thumbs")) {
            for (int i = 2; i < args.length; i++) {
                String b64 = args[i];
                String path;
                try { path = new String(Base64.getDecoder().decode(b64), "UTF-8"); } catch (Throwable t) { continue; }
                String out = "-";
                try { out = thumb(path, size, bitmap, format); } catch (Throwable t) { }
                System.out.println(b64 + " " + out);
            }
            System.out.flush();
            System.exit(0);
        }

        // "wallpaper" instead of package names: the phone's wallpaper (lock screen's if it has its own), for
        // Paired's "Connecting to…" window. Reading it is allowed for adb's shell user (READ_WALLPAPER_INTERNAL).
        if (args.length > 1 && args[1].equals("wallpaper")) {
            System.out.println("wallpaper " + wallpaper(context, size, bitmap, config, canvasClass, format, argb, png));
            System.out.flush();
            System.exit(0);
        }

        for (int i = 1; i < args.length; i++) {
            String pkg = args[i];
            try {
                Object drawable = getIcon.invoke(pm, pkg);
                Object bmp = bitmap.getMethod("createBitmap", int.class, int.class, config).invoke(null, size, size, argb);
                Object canvas = canvasClass.getConstructor(bitmap).newInstance(bmp);
                drawable.getClass().getMethod("setBounds", int.class, int.class, int.class, int.class).invoke(drawable, 0, 0, size, size);
                drawable.getClass().getMethod("draw", canvasClass).invoke(drawable, canvas);
                ByteArrayOutputStream out = new ByteArrayOutputStream();
                bitmap.getMethod("compress", format, int.class, OutputStream.class).invoke(bmp, png, 100, out);
                // The app's own name as the phone shows it (base64, it may contain spaces); "-" if it has none.
                String label = "-";
                try {
                    Object name = getLabel.invoke(pm, getInfo.invoke(pm, pkg, 0));
                    if (name != null && name.toString().trim().length() > 0)
                        label = Base64.getEncoder().encodeToString(name.toString().trim().getBytes("UTF-8"));
                } catch (Throwable ignored) { }
                System.out.println(pkg + " " + Base64.getEncoder().encodeToString(out.toByteArray()) + " " + label);
            } catch (Throwable t) {
                System.out.println(pkg + " -");
            }
        }
        System.out.flush();
        System.exit(0);
    }

    @SuppressWarnings({"unchecked", "rawtypes"})
    private static Object enumValue(Class<?> type, String name) {
        return Enum.valueOf((Class) type, name);
    }

    private static String wallpaper(Object context, int width, Class<?> bitmap, Class<?> config, Class<?> canvasClass,
                                    Class<?> format, Object argb, Object png) {
        try {
            // Straight from the wallpaper service, naming adb's own package as the caller (WallpaperManager would
            // say "android", which this uid doesn't own). Lock-screen wallpaper first, else the home one.
            Object binder = Class.forName("android.os.ServiceManager").getMethod("getService", String.class).invoke(null, "wallpaper");
            Class<?> stub = Class.forName("android.app.IWallpaperManager$Stub");
            Object service = stub.getMethod("asInterface", Class.forName("android.os.IBinder")).invoke(null, binder);
            Class<?> callback = Class.forName("android.app.IWallpaperManagerCallback");
            Class<?> bundle = Class.forName("android.os.Bundle");
            Object fd = null;
            for (int which : new int[] { 2, 1 }) {   // FLAG_LOCK, FLAG_SYSTEM
                try {
                    Method get = service.getClass().getMethod("getWallpaperWithFeature", String.class, String.class, callback,
                            int.class, bundle, int.class, boolean.class);
                    fd = get.invoke(service, "com.android.shell", null, null, which, bundle.newInstance(), 0, true);
                } catch (NoSuchMethodException older) {
                    Method get = service.getClass().getMethod("getWallpaper", String.class, callback, int.class, bundle, int.class);
                    fd = get.invoke(service, "com.android.shell", null, which, bundle.newInstance(), 0);
                }
                if (fd != null) break;
            }
            if (fd == null) return "-";
            Object descriptor = fd.getClass().getMethod("getFileDescriptor").invoke(fd);
            Class<?> factory = Class.forName("android.graphics.BitmapFactory");
            Object full = factory.getMethod("decodeFileDescriptor", java.io.FileDescriptor.class).invoke(null, descriptor);
            fd.getClass().getMethod("close").invoke(fd);
            if (full == null) return "-";
            int w = (Integer) bitmap.getMethod("getWidth").invoke(full), h = (Integer) bitmap.getMethod("getHeight").invoke(full);
            int outW = Math.min(width, w), outH = Math.max(1, Math.round((float) h * outW / w));
            Object bmp = bitmap.getMethod("createScaledBitmap", bitmap, int.class, int.class, boolean.class).invoke(null, full, outW, outH, true);
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            bitmap.getMethod("compress", format, int.class, OutputStream.class).invoke(bmp, png, 90, out);
            return Base64.getEncoder().encodeToString(out.toByteArray());
        } catch (Throwable t) {
            Throwable c = t.getCause() != null ? t.getCause() : t;
            System.err.println("wallpaper: " + c);
            return "-";
        }
    }

    private static String thumb(String path, int size, Class<?> bitmap, Class<?> format) throws Exception {
        Object bmp = null;
        String lower = path.toLowerCase();
        if (lower.endsWith(".mp4") || lower.endsWith(".mov") || lower.endsWith(".3gp") || lower.endsWith(".mkv") || lower.endsWith(".webm")) {
            Class<?> tu = Class.forName("android.media.ThumbnailUtils");
            Class<?> sizeClass = Class.forName("android.util.Size");
            Object sz = sizeClass.getConstructor(int.class, int.class).newInstance(size, size);
            bmp = tu.getMethod("createVideoThumbnail", java.io.File.class, sizeClass, Class.forName("android.os.CancellationSignal"))
                    .invoke(null, new java.io.File(path), sz, null);
        } else {
            Class<?> factory = Class.forName("android.graphics.BitmapFactory");
            Class<?> opts = Class.forName("android.graphics.BitmapFactory$Options");
            Object o = opts.newInstance();
            opts.getField("inJustDecodeBounds").setBoolean(o, true);
            factory.getMethod("decodeFile", String.class, opts).invoke(null, path, o);
            int w = opts.getField("outWidth").getInt(o), h = opts.getField("outHeight").getInt(o);
            if (w <= 0 || h <= 0) return "-";
            int sample = 1;
            while (Math.min(w, h) / (sample * 2) >= size) sample *= 2;
            opts.getField("inJustDecodeBounds").setBoolean(o, false);
            opts.getField("inSampleSize").setInt(o, sample);
            bmp = factory.getMethod("decodeFile", String.class, opts).invoke(null, path, o);
        }
        if (bmp == null) return "-";
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        Object jpeg = null;
        for (Object c : format.getEnumConstants()) if (c.toString().equals("JPEG")) jpeg = c;
        bitmap.getMethod("compress", format, int.class, OutputStream.class).invoke(bmp, jpeg, 80, out);
        return Base64.getEncoder().encodeToString(out.toByteArray());
    }
}
