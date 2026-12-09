// Silences the phone's own earpiece and speaker during a call while Paired plays the call on the Mac.
// Android's volume settings never go below step 1 for calls, so this sets the call volume one level lower,
// in the audio policy itself (AudioSystem.setStreamVolumeIndexAS, allowed for adb's shell user). The caller's
// voice is captured before that volume, so the Mac still hears it.
//   PairedVoice hold   call volume 0 on the earpiece and speaker until stdin closes (Paired ends it when the call
//                      ends), re-applied often because Android resets it on route or volume changes; then the
//                      phone's own volume is put back. Gives up after 4 hours whatever happens.
// Run as: CLASSPATH=... app_process / PairedVoice hold
import java.lang.reflect.Method;

public final class PairedVoice {
    private static final int VOICE_CALL = 0;
    private static final int[] DEVICES = { 0x1, 0x2 };   // earpiece, speaker

    public static void main(String[] args) throws Exception {
        Class<?> as = Class.forName("android.media.AudioSystem");
        final Method get = as.getMethod("getStreamVolumeIndex", int.class, int.class);
        final Method set = as.getMethod("setStreamVolumeIndexAS", int.class, int.class, boolean.class, int.class);
        final int[] saved = new int[DEVICES.length];
        for (int i = 0; i < DEVICES.length; i++) saved[i] = (Integer) get.invoke(null, VOICE_CALL, DEVICES[i]);

        final boolean[] done = { false };
        Thread watch = new Thread(new Runnable() {
            public void run() {
                try { while (System.in.read() >= 0) { } } catch (Throwable ignored) { }
                done[0] = true;
            }
        });
        watch.setDaemon(true);
        watch.start();
        Runtime.getRuntime().addShutdownHook(new Thread(new Runnable() {
            public void run() { restore(set, saved); }
        }));

        int status = (Integer) set.invoke(null, VOICE_CALL, 0, false, DEVICES[0]);
        set.invoke(null, VOICE_CALL, 0, false, DEVICES[1]);
        System.out.println("PAIRED_VOICE " + (status == 0 ? "silent" : "failed " + status));
        System.out.flush();
        long end = System.currentTimeMillis() + 4L * 3600 * 1000;
        while (!done[0] && System.currentTimeMillis() < end) {
            Thread.sleep(200);
            for (int d : DEVICES) {
                if ((Integer) get.invoke(null, VOICE_CALL, d) != 0) set.invoke(null, VOICE_CALL, 0, false, d);
            }
        }
        restore(set, saved);
        System.out.println("PAIRED_VOICE restored");
        System.exit(0);
    }

    private static boolean restored = false;
    private static synchronized void restore(Method set, int[] saved) {
        if (restored) return;
        restored = true;
        for (int i = 0; i < DEVICES.length; i++) {
            try { set.invoke(null, VOICE_CALL, Math.max(1, saved[i]), false, DEVICES[i]); } catch (Throwable ignored) { }
        }
    }
}
