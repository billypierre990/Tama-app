#!/bin/bash
# Sets up the Tama Android and iPhone projects (runs automatically after npm install).
# Creates android/ and ios/ if missing, adds the TamaAudio plugin, permissions and icons.
set -e
cd "$(dirname "$0")"
# 1. Config and fallback page (made here so the build works even if they're missing from the repo)
if [ ! -f capacitor.config.json ]; then
cat > capacitor.config.json <<'EOF'
{
  "appId": "com.billypierre.tama",
  "appName": "Tama",
  "webDir": "www",
  "server": {
    "url": "https://tama.base44.app",
    "cleartext": false,
    "allowNavigation": ["tama.base44.app", "*.base44.app", "base44.app", "*.base44.com"]
  },
  "ios": { "contentInset": "never" },
  "plugins": {
    "SplashScreen": { "launchShowDuration": 0, "launchAutoHide": true, "backgroundColor": "#000000", "showSpinner": false }
  }
}
EOF
fi
mkdir -p www
cat > www/index.html <<'EOF'
<!DOCTYPE html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Tama</title>
<style>body{font-family:-apple-system,Roboto,sans-serif;display:flex;align-items:center;justify-content:center;height:100vh;margin:0;text-align:center;color:#444}</style></head>
<body><div><h2>Tama</h2><p>Can't connect. Check your internet and try again.</p><button onclick="location.href='https://tama.base44.app'">Try again</button></div></body></html>
EOF
# 2. Native projects: create them if they aren't in the repo
[ -d android ] || npx cap add android
[ -d ios ] || npx cap add ios
# 3. Android native code: call audio, call-in-progress service, push (incoming calls, messages)
J=android/app/src/main/java/com/billypierre/tama
mkdir -p "$J"
cat > "$J/MainActivity.java" <<'EOF'
package com.billypierre.tama;

import android.Manifest;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.os.Build;
import android.os.Bundle;

import androidx.core.app.ActivityCompat;
import androidx.core.content.ContextCompat;

import com.getcapacitor.BridgeActivity;

public class MainActivity extends BridgeActivity {
    static final String EXTRA_PATH = "tamaPath";
    static volatile boolean isVisible = false;

    @Override
    public void onCreate(Bundle savedInstanceState) {
        registerPlugin(TamaAudioPlugin.class);
        super.onCreate(savedInstanceState);
        TamaMessagingService.createChannels(this);
        // Opened from a notification: go straight to the right place (e.g. the chat).
        openPath(getIntent(), true);
        // Android 13+: ask once to show notifications (calls and messages).
        if (Build.VERSION.SDK_INT >= 33 &&
                ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            ActivityCompat.requestPermissions(this, new String[]{Manifest.permission.POST_NOTIFICATIONS}, 7001);
        }
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        openPath(intent, false);
    }

    private void openPath(Intent intent, boolean coldStart) {
        if (intent == null) return;
        String path = intent.getStringExtra(EXTRA_PATH);
        intent.removeExtra(EXTRA_PATH);
        if (path == null || !path.startsWith("/")) return;
        // An incoming call shows by itself once Tama is open; only a cold start needs loading.
        // Never reload the page during a live call.
        if (TamaAudioPlugin.isInCall()) return;
        if (!coldStart && path.startsWith("/?call=")) return;
        try {
            getBridge().getWebView().loadUrl(TamaMessagingService.BASE_URL + path);
        } catch (Exception ignored) { }
    }

    @Override
    public void onResume() {
        super.onResume();
        isVisible = true;
        // Tama is on screen: alerts in the tray are stale.
        TamaMessagingService.clearAll(this);
    }

    @Override
    public void onPause() {
        isVisible = false;
        super.onPause();
    }

    @Override
    public void onDestroy() {
        CallService.stop(this);
        super.onDestroy();
    }
}
EOF
cat > "$J/TamaAudioPlugin.java" <<'EOF'
package com.billypierre.tama;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.media.AudioDeviceInfo;
import android.media.AudioManager;
import android.net.Uri;
import android.os.Build;
import android.os.PowerManager;
import android.provider.Settings;

import com.getcapacitor.JSObject;
import com.getcapacitor.Plugin;
import com.getcapacitor.PluginCall;
import com.getcapacitor.PluginMethod;
import com.getcapacitor.annotation.CapacitorPlugin;

import java.util.List;

/**
 * Call audio for Tama on Android.
 * Used from the web app via window.Capacitor.Plugins.TamaAudio (see src/lib/nativeApp.js):
 *   startCall({video})   call audio mode (echo cancelling), routes to a headset if one is connected,
 *                        shows the "call in progress" notification that keeps the call alive in the
 *                        background, and turns the screen off at your ear on voice calls
 *   endCall()            back to normal audio, notification removed
 *   setSpeaker({on})     loudspeaker (true) or headset/earpiece (false)
 *   getState()           { speaker, inCall, headset }
 *   getPushToken()       { token } for Firebase push (incoming calls and messages when closed)
 *   clearAlerts()        removes Tama's call and message notifications
 * Event "hangup": the Hang up button on the call notification was tapped.
 * Event "pushToken": the push token changed.
 */
@CapacitorPlugin(name = "TamaAudio")
public class TamaAudioPlugin extends Plugin {

    private static TamaAudioPlugin instance;
    private static volatile boolean callLive = false;
    private PowerManager.WakeLock proximityLock;
    private boolean inCall = false;
    private boolean videoCall = false;

    @Override
    public void load() {
        instance = this;
    }

    /** Called by CallService when the notification's Hang up button is tapped. */
    static void emitHangup() {
        if (instance != null) instance.notifyListeners("hangup", new JSObject(), true);
    }

    static void emitToken(String token) {
        if (instance == null) return;
        JSObject data = new JSObject();
        data.put("token", token);
        instance.notifyListeners("pushToken", data, true);
    }

    static boolean isInCall() {
        return callLive;
    }

    @PluginMethod
    public void getPushToken(PluginCall call) {
        try {
            com.google.firebase.messaging.FirebaseMessaging.getInstance().getToken()
                    .addOnCompleteListener(task -> {
                        JSObject ret = new JSObject();
                        if (task.isSuccessful() && task.getResult() != null) {
                            ret.put("token", task.getResult());
                        } else {
                            ret.put("token", "");
                            ret.put("error", task.getException() != null ? task.getException().getMessage() : "no token");
                        }
                        call.resolve(ret);
                    });
        } catch (Throwable t) {
            // Firebase isn't set up in this build (no google-services.json).
            JSObject ret = new JSObject();
            ret.put("token", "");
            ret.put("error", "push not set up");
            call.resolve(ret);
        }
    }

    @PluginMethod
    public void clearAlerts(PluginCall call) {
        TamaMessagingService.clearAll(getContext());
        call.resolve();
    }

    private AudioManager audio() {
        return (AudioManager) getContext().getSystemService(Context.AUDIO_SERVICE);
    }

    @PluginMethod
    public void startCall(PluginCall call) {
        AudioManager am = audio();
        am.setMode(AudioManager.MODE_IN_COMMUNICATION);
        videoCall = Boolean.TRUE.equals(call.getBoolean("video", false));
        boolean firstStart = !inCall;
        inCall = true;
        callLive = true;
        TamaMessagingService.clearAll(getContext());
        if (firstStart) routeToHeadsetIfAny(am);
        try {
            CallService.start(getContext(), videoCall);
        } catch (Exception e) {
            // The call still works while Tama is open; it just may stop in the background.
        }
        updateProximity();
        if (firstStart) maybeAskBatteryExemption();
        JSObject ret = new JSObject();
        ret.put("mode", "communication");
        ret.put("headset", headsetDevice(am) != null);
        call.resolve(ret);
    }

    @PluginMethod
    public void endCall(PluginCall call) {
        inCall = false;
        callLive = false;
        videoCall = false;
        CallService.stop(getContext());
        releaseProximity();
        AudioManager am = audio();
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            am.clearCommunicationDevice();
        } else {
            am.setSpeakerphoneOn(false);
            if (am.isBluetoothScoOn()) { am.stopBluetoothSco(); am.setBluetoothScoOn(false); }
        }
        am.setMode(AudioManager.MODE_NORMAL);
        call.resolve();
    }

    @PluginMethod
    public void setSpeaker(PluginCall call) {
        boolean on = Boolean.TRUE.equals(call.getBoolean("on", false));
        AudioManager am = audio();
        if (am.getMode() != AudioManager.MODE_IN_COMMUNICATION) {
            am.setMode(AudioManager.MODE_IN_COMMUNICATION);
        }
        boolean ok = true;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            AudioDeviceInfo target = on
                    ? findDevice(am, AudioDeviceInfo.TYPE_BUILTIN_SPEAKER)
                    : headsetDevice(am);
            if (target == null && !on) target = findDevice(am, AudioDeviceInfo.TYPE_BUILTIN_EARPIECE);
            if (target != null) {
                ok = am.setCommunicationDevice(target);
            } else if (!on) {
                am.clearCommunicationDevice();
            } else {
                ok = false;
            }
        } else {
            am.setSpeakerphoneOn(on);
            if (!on && hasBluetoothHeadsetLegacy(am)) { am.startBluetoothSco(); am.setBluetoothScoOn(true); }
            if (on && am.isBluetoothScoOn()) { am.stopBluetoothSco(); am.setBluetoothScoOn(false); }
        }
        updateProximity();
        JSObject ret = new JSObject();
        ret.put("on", on);
        ret.put("ok", ok);
        call.resolve(ret);
    }

    @PluginMethod
    public void getState(PluginCall call) {
        AudioManager am = audio();
        JSObject ret = new JSObject();
        ret.put("speaker", isSpeakerOn(am));
        ret.put("inCall", am.getMode() == AudioManager.MODE_IN_COMMUNICATION);
        ret.put("headset", headsetDevice(am) != null);
        call.resolve(ret);
    }

    // ---- routing helpers ----

    private boolean isSpeakerOn(AudioManager am) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            AudioDeviceInfo d = am.getCommunicationDevice();
            return d != null && d.getType() == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER;
        }
        return am.isSpeakerphoneOn();
    }

    private AudioDeviceInfo findDevice(AudioManager am, int type) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return null;
        List<AudioDeviceInfo> devices = am.getAvailableCommunicationDevices();
        for (AudioDeviceInfo d : devices) if (d.getType() == type) return d;
        return null;
    }

    /** A Bluetooth or wired headset, if one is connected (newest Android only). */
    private AudioDeviceInfo headsetDevice(AudioManager am) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return null;
        int[] preferred = {
                AudioDeviceInfo.TYPE_BLE_HEADSET,
                AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
                AudioDeviceInfo.TYPE_WIRED_HEADSET,
                AudioDeviceInfo.TYPE_USB_HEADSET,
        };
        for (int t : preferred) {
            AudioDeviceInfo d = findDevice(am, t);
            if (d != null) return d;
        }
        return null;
    }

    private boolean hasBluetoothHeadsetLegacy(AudioManager am) {
        for (AudioDeviceInfo d : am.getDevices(AudioManager.GET_DEVICES_OUTPUTS)) {
            if (d.getType() == AudioDeviceInfo.TYPE_BLUETOOTH_SCO) return true;
        }
        return false;
    }

    private void routeToHeadsetIfAny(AudioManager am) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                AudioDeviceInfo h = headsetDevice(am);
                if (h != null) am.setCommunicationDevice(h);
            } else if (hasBluetoothHeadsetLegacy(am)) {
                am.startBluetoothSco();
                am.setBluetoothScoOn(true);
            }
        } catch (Exception ignored) { }
    }

    // ---- screen off at the ear (voice calls on the earpiece only) ----

    private void updateProximity() {
        AudioManager am = audio();
        boolean wanted = inCall && !videoCall && !isSpeakerOn(am) && headsetDevice(am) == null;
        if (wanted) acquireProximity(); else releaseProximity();
    }

    private void acquireProximity() {
        if (proximityLock != null && proximityLock.isHeld()) return;
        try {
            PowerManager pm = (PowerManager) getContext().getSystemService(Context.POWER_SERVICE);
            if (pm.isWakeLockLevelSupported(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK)) {
                proximityLock = pm.newWakeLock(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK, "tama:proximity");
                proximityLock.acquire(4 * 60 * 60 * 1000L);
            }
        } catch (Exception ignored) { }
    }

    private void releaseProximity() {
        try {
            if (proximityLock != null && proximityLock.isHeld()) proximityLock.release();
        } catch (Exception ignored) { }
        proximityLock = null;
    }

    // ---- battery saver exception, asked once at the first call ----

    private void maybeAskBatteryExemption() {
        final Activity activity = getActivity();
        if (activity == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return;
        PowerManager pm = (PowerManager) activity.getSystemService(Context.POWER_SERVICE);
        if (pm.isIgnoringBatteryOptimizations(activity.getPackageName())) return;
        final SharedPreferences prefs = activity.getSharedPreferences("tama", Context.MODE_PRIVATE);
        if (prefs.getBoolean("askedBattery", false)) return;
        prefs.edit().putBoolean("askedBattery", true).apply();
        activity.runOnUiThread(() -> new AlertDialog.Builder(activity)
                .setTitle("Keep calls from dropping")
                .setMessage("Your phone's battery saver can cut Tama calls when you leave the app. Allow Tama to keep running during calls?")
                .setPositiveButton("Allow", (d, w) -> {
                    try {
                        Intent i = new Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS);
                        i.setData(Uri.parse("package:" + activity.getPackageName()));
                        activity.startActivity(i);
                    } catch (Exception e) {
                        try {
                            activity.startActivity(new Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS));
                        } catch (Exception ignored) { }
                    }
                })
                .setNegativeButton("Not now", null)
                .show());
    }
}
EOF
cat > "$J/CallService.java" <<'EOF'
package com.billypierre.tama;

import android.Manifest;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.os.Build;
import android.os.IBinder;
import android.os.PowerManager;

import androidx.core.app.NotificationCompat;
import androidx.core.content.ContextCompat;

/**
 * Keeps Tama running while a call is live, so the call keeps going when you
 * press Home or switch apps. Shows a "Call in progress" notification; tapping
 * it brings Tama back.
 */
public class CallService extends Service {
    private static final String CHANNEL_ID = "tama_call";
    private static final int NOTIFICATION_ID = 4242;
    static final String ACTION_HANGUP = "com.billypierre.tama.HANGUP";
    private PowerManager.WakeLock wakeLock;

    public static void start(Context ctx, boolean video) {
        Intent i = new Intent(ctx, CallService.class);
        i.putExtra("video", video);
        ContextCompat.startForegroundService(ctx, i);
    }

    public static void stop(Context ctx) {
        ctx.stopService(new Intent(ctx, CallService.class));
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && ACTION_HANGUP.equals(intent.getAction())) {
            // Hang up button on the notification: tell the web app to end the call.
            TamaAudioPlugin.emitHangup();
            stopSelf();
            return START_NOT_STICKY;
        }
        boolean video = intent != null && intent.getBooleanExtra("video", false);
        createChannel();

        Intent open = new Intent(this, MainActivity.class);
        open.setFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP | Intent.FLAG_ACTIVITY_REORDER_TO_FRONT);
        PendingIntent pi = PendingIntent.getActivity(this, 0, open,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);

        Notification n = new NotificationCompat.Builder(this, CHANNEL_ID)
                .setSmallIcon(getApplicationInfo().icon)
                .setContentTitle("Tama")
                .setContentText(video ? "Video call in progress. Tap to return." : "Call in progress. Tap to return.")
                .setOngoing(true)
                .setCategory(NotificationCompat.CATEGORY_CALL)
                .setPriority(NotificationCompat.PRIORITY_LOW)
                .setContentIntent(pi)
                .addAction(0, "Hang up", hangupIntent())
                .build();

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIFICATION_ID, n, serviceTypes(video));
            } else {
                startForeground(NOTIFICATION_ID, n);
            }
        } catch (Exception e) {
            // Missing permission or not allowed right now: fall back to mic only, then give up quietly.
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    startForeground(NOTIFICATION_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE);
                } else {
                    startForeground(NOTIFICATION_ID, n);
                }
            } catch (Exception ignored) {
                stopSelf();
                return START_NOT_STICKY;
            }
        }

        if (wakeLock == null) {
            PowerManager pm = (PowerManager) getSystemService(Context.POWER_SERVICE);
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "tama:call");
            wakeLock.acquire(4 * 60 * 60 * 1000L); // safety limit: 4 hours
        }
        return START_NOT_STICKY;
    }

    private PendingIntent hangupIntent() {
        Intent i = new Intent(this, CallService.class);
        i.setAction(ACTION_HANGUP);
        return PendingIntent.getService(this, 1, i,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    }

    private int serviceTypes(boolean video) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK;
        }
        int types = 0;
        if (granted(Manifest.permission.RECORD_AUDIO)) types |= ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE;
        if (video && granted(Manifest.permission.CAMERA)) types |= ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA;
        if (types == 0) types = ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK;
        return types;
    }

    private boolean granted(String perm) {
        return ContextCompat.checkSelfPermission(this, perm) == PackageManager.PERMISSION_GRANTED;
    }

    private void createChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            NotificationManager nm = getSystemService(NotificationManager.class);
            if (nm.getNotificationChannel(CHANNEL_ID) == null) {
                NotificationChannel ch = new NotificationChannel(CHANNEL_ID, "Calls in progress",
                        NotificationManager.IMPORTANCE_LOW);
                ch.setDescription("Shown while a Tama call is live so it keeps running in the background.");
                ch.setShowBadge(false);
                nm.createNotificationChannel(ch);
            }
        }
    }

    @Override
    public void onTaskRemoved(Intent rootIntent) {
        // Swiping Tama away ends the call, so stop too.
        stopSelf();
        super.onTaskRemoved(rootIntent);
    }

    @Override
    public void onDestroy() {
        if (wakeLock != null && wakeLock.isHeld()) wakeLock.release();
        wakeLock = null;
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
EOF
cat > "$J/TamaMessagingService.java" <<'EOF'
package com.billypierre.tama;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.media.AudioAttributes;
import android.media.RingtoneManager;
import android.net.Uri;
import android.os.Build;

import androidx.core.app.NotificationCompat;

import com.google.firebase.messaging.FirebaseMessagingService;
import com.google.firebase.messaging.RemoteMessage;

import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.util.Map;

/**
 * Receives Tama's push messages (sent by the callPush function through Firebase),
 * even when the app is closed:
 *   kind=ring     incoming call: rings like a phone, full screen on a locked phone,
 *                 with Answer and Decline buttons
 *   kind=missed   stops the ringing and shows "Missed call"
 *   kind=message  a new chat message
 */
public class TamaMessagingService extends FirebaseMessagingService {
    static final String BASE_URL = "https://tama.base44.app";
    static final String CH_RING = "tama_ring_v2"; // v2: Tama's own "Moon chimes" ringtone
    static final String CH_MSG = "tama_msg_v1";
    static final String CH_MISSED = "tama_missed_v1";
    static final int ID_RING = 5001;
    static final int ID_MISSED = 5002;
    static final int ID_MSG = 5003;

    @Override
    public void onNewToken(String token) {
        getSharedPreferences("tama", MODE_PRIVATE).edit().putString("fcmToken", token).apply();
        TamaAudioPlugin.emitToken(token);
    }

    @Override
    public void onMessageReceived(RemoteMessage msg) {
        Map<String, String> d = msg.getData();
        String kind = d.get("kind");
        if (kind == null) return;
        createChannels(this);
        NotificationManager nm = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
        Bitmap photo = loadPhoto(d.get("icon"));

        if ("ring".equals(kind)) {
            // Tama already open on screen rings by itself.
            if (MainActivity.isVisible) return;
            String callType = d.get("callType");
            PendingIntent open = openIntent(this, "/?call=incoming", 1);
            NotificationCompat.Builder b = new NotificationCompat.Builder(this, CH_RING)
                    .setSmallIcon(getApplicationInfo().icon)
                    .setContentTitle(text(d.get("title"), "Incoming call"))
                    .setContentText(text(d.get("body"), "video".equals(callType) ? "Incoming video call" : "Incoming voice call"))
                    .setPriority(NotificationCompat.PRIORITY_MAX)
                    .setCategory(NotificationCompat.CATEGORY_CALL)
                    .setOngoing(true)
                    .setAutoCancel(true)
                    .setOnlyAlertOnce(true)
                    .setTimeoutAfter(45_000)
                    .setContentIntent(open)
                    .setFullScreenIntent(open, true)
                    .addAction(0, "Decline", declineIntent(d))
                    .addAction(0, "Answer", openIntent(this, "/?call=incoming", 2));
            if (photo != null) b.setLargeIcon(photo);
            Notification n = b.build();
            n.flags |= Notification.FLAG_INSISTENT; // keep ringing until answered, declined or timed out
            nm.notify(ID_RING, n);
        } else if ("missed".equals(kind)) {
            nm.cancel(ID_RING);
            NotificationCompat.Builder b = new NotificationCompat.Builder(this, CH_MISSED)
                    .setSmallIcon(getApplicationInfo().icon)
                    .setContentTitle(text(d.get("title"), "Missed call"))
                    .setContentText(text(d.get("body"), "You missed a call"))
                    .setCategory(NotificationCompat.CATEGORY_MISSED_CALL)
                    .setAutoCancel(true)
                    .setContentIntent(openIntent(this, "/?open=chat", 3));
            if (photo != null) b.setLargeIcon(photo);
            nm.notify(ID_MISSED, b.build());
        } else if ("message".equals(kind)) {
            if (MainActivity.isVisible) return;
            String body = text(d.get("body"), "Sent you a message");
            NotificationCompat.Builder b = new NotificationCompat.Builder(this, CH_MSG)
                    .setSmallIcon(getApplicationInfo().icon)
                    .setContentTitle(text(d.get("title"), "Tama"))
                    .setContentText(body)
                    .setStyle(new NotificationCompat.BigTextStyle().bigText(body))
                    .setPriority(NotificationCompat.PRIORITY_HIGH)
                    .setCategory(NotificationCompat.CATEGORY_MESSAGE)
                    .setAutoCancel(true)
                    .setContentIntent(openIntent(this, "/?open=chat", 4));
            if (photo != null) b.setLargeIcon(photo);
            nm.notify(ID_MSG, b.build());
        }
    }

    static void clearAll(Context ctx) {
        NotificationManager nm = (NotificationManager) ctx.getSystemService(Context.NOTIFICATION_SERVICE);
        nm.cancel(ID_RING);
        nm.cancel(ID_MISSED);
        nm.cancel(ID_MSG);
    }

    static PendingIntent openIntent(Context ctx, String path, int requestCode) {
        Intent i = new Intent(ctx, MainActivity.class);
        i.putExtra(MainActivity.EXTRA_PATH, path);
        i.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP);
        return PendingIntent.getActivity(ctx, requestCode, i,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    }

    private PendingIntent declineIntent(Map<String, String> d) {
        Intent i = new Intent(this, DeclineReceiver.class);
        i.putExtra("decline", d.get("decline"));
        return PendingIntent.getBroadcast(this, 10, i,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    }

    private static String text(String s, String fallback) {
        return s == null || s.isEmpty() ? fallback : s;
    }

    private static Bitmap loadPhoto(String url) {
        if (url == null || !url.startsWith("https://")) return null;
        try {
            HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
            c.setConnectTimeout(3000);
            c.setReadTimeout(3000);
            try (InputStream in = c.getInputStream()) {
                return BitmapFactory.decodeStream(in);
            } finally {
                c.disconnect();
            }
        } catch (Exception e) {
            return null;
        }
    }

    static void createChannels(Context ctx) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return;
        NotificationManager nm = ctx.getSystemService(NotificationManager.class);
        // A channel's sound can't change once made, so the old ringtone
        // channel (phone's default ringtone) is replaced by tama_ring_v2.
        if (nm.getNotificationChannel("tama_ring_v1") != null) nm.deleteNotificationChannel("tama_ring_v1");
        if (nm.getNotificationChannel(CH_RING) == null) {
            NotificationChannel ring = new NotificationChannel(CH_RING, "Incoming calls", NotificationManager.IMPORTANCE_HIGH);
            ring.setDescription("Rings when your partner calls.");
            // Tama's "Moon chimes" ringtone (res/raw/tama_ring.ogg); the phone's
            // own ringtone if it's missing from this build.
            int raw = ctx.getResources().getIdentifier("tama_ring", "raw", ctx.getPackageName());
            Uri tone = raw != 0
                    ? Uri.parse("android.resource://" + ctx.getPackageName() + "/" + raw)
                    : RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE);
            ring.setSound(tone, new AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build());
            ring.enableVibration(true);
            ring.setVibrationPattern(new long[]{0, 1000, 800, 1000, 800});
            ring.setLockscreenVisibility(Notification.VISIBILITY_PUBLIC);
            nm.createNotificationChannel(ring);
        }
        if (nm.getNotificationChannel(CH_MSG) == null) {
            NotificationChannel msg = new NotificationChannel(CH_MSG, "Messages", NotificationManager.IMPORTANCE_HIGH);
            msg.setDescription("New messages from your partner.");
            nm.createNotificationChannel(msg);
        }
        if (nm.getNotificationChannel(CH_MISSED) == null) {
            NotificationChannel missed = new NotificationChannel(CH_MISSED, "Missed calls", NotificationManager.IMPORTANCE_DEFAULT);
            nm.createNotificationChannel(missed);
        }
    }
}
EOF
cat > "$J/DeclineReceiver.java" <<'EOF'
package com.billypierre.tama;

import android.app.NotificationManager;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;

/**
 * The Decline button on an incoming call notification. Stops the ringing and
 * tells Tama's callDecline function (with the signed pass from callPush), so the
 * caller's phone stops ringing too.
 */
public class DeclineReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context ctx, Intent intent) {
        NotificationManager nm = (NotificationManager) ctx.getSystemService(Context.NOTIFICATION_SERVICE);
        nm.cancel(TamaMessagingService.ID_RING);
        final String body = intent.getStringExtra("decline");
        if (body == null || body.isEmpty()) return;
        final PendingResult pending = goAsync();
        new Thread(() -> {
            try {
                HttpURLConnection c = (HttpURLConnection) new URL(TamaMessagingService.BASE_URL + "/functions/callDecline").openConnection();
                c.setRequestMethod("POST");
                c.setRequestProperty("Content-Type", "application/json");
                c.setConnectTimeout(8000);
                c.setReadTimeout(8000);
                c.setDoOutput(true);
                try (OutputStream out = c.getOutputStream()) {
                    out.write(body.getBytes(StandardCharsets.UTF_8));
                }
                c.getResponseCode();
                c.disconnect();
            } catch (Exception ignored) {
            } finally {
                pending.finish();
            }
        }).start();
    }
}
EOF
# Firebase: push library, plus the project's google-services.json if it's in the repo
python3 - <<'PY'
p = 'android/app/build.gradle'
g = open(p).read()
if 'firebase-messaging' not in g:
    g = g.replace("    implementation project(':capacitor-android')",
                  "    implementation project(':capacitor-android')\n    implementation 'com.google.firebase:firebase-messaging:25.0.1'")
    open(p, 'w').write(g)
print('Firebase messaging library added')
PY
if [ -f google-services.json ]; then
  cp google-services.json android/app/google-services.json
  echo "google-services.json added"
else
  echo "No google-services.json in the repo: push (ringing when closed) is off in this build"
fi
# Tama's ringtone "Moon chimes" (original, made for Tama 2026-12-11), used by
# the incoming-call notification when the app is closed.
mkdir -p android/app/src/main/res/raw
python3 - <<'PY'
import base64
open('android/app/src/main/res/raw/tama_ring.ogg', 'wb').write(base64.b64decode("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"))
print('Ringtone tama_ring.ogg added')
PY
# 4. Android permissions (added once)
python3 - <<'EOF'
p = 'android/app/src/main/AndroidManifest.xml'
s = open(p).read()
perms = ['ACCESS_NETWORK_STATE', 'CAMERA', 'RECORD_AUDIO', 'MODIFY_AUDIO_SETTINGS', 'BLUETOOTH_CONNECT',
         'WAKE_LOCK', 'VIBRATE', 'POST_NOTIFICATIONS', 'USE_FULL_SCREEN_INTENT', 'FOREGROUND_SERVICE',
         'FOREGROUND_SERVICE_MICROPHONE', 'FOREGROUND_SERVICE_CAMERA',
         'FOREGROUND_SERVICE_MEDIA_PLAYBACK']
add = ''
for x in perms:
    if 'android.permission.' + x + '"' not in s:
        add += '    <uses-permission android:name="android.permission.%s" />\n' % x
for f in ['camera', 'microphone', 'telephony']:
    if 'android.hardware.' + f + '"' not in s:
        add += '    <uses-feature android:name="android.hardware.%s" android:required="false" />\n' % f
s = s.replace('</manifest>', add + '</manifest>')
# Not declared on Google Play, so drop it if an older run added it.
s = s.replace('    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_PHONE_CALL" />\n', '')
if 'showWhenLocked' not in s:
    s = s.replace('android:launchMode="singleTask"', 'android:launchMode="singleTask"\n            android:showWhenLocked="true"\n            android:turnScreenOn="true"')
if '.TamaMessagingService' not in s:
    s = s.replace('    </application>', '''        <service
            android:name=".TamaMessagingService"
            android:exported="false">
            <intent-filter>
                <action android:name="com.google.firebase.MESSAGING_EVENT" />
            </intent-filter>
        </service>
        <receiver
            android:name=".DeclineReceiver"
            android:exported="false" />
    </application>''')
if '.CallService' not in s:
    s = s.replace('    </application>', '        <service\n            android:name=".CallService"\n            android:exported="false"\n            android:foregroundServiceType="microphone|camera|mediaPlayback" />\n    </application>')
open(p, 'w').write(s)
print('AndroidManifest.xml ready')
EOF
# 5. iPhone camera/mic text and background modes
python3 - <<'EOF'
import plistlib
p = 'ios/App/App/Info.plist'
d = plistlib.load(open(p, 'rb'))
d['NSCameraUsageDescription'] = 'Tama uses the camera for video calls with your partner.'
d['NSMicrophoneUsageDescription'] = 'Tama uses the microphone for voice and video calls with your partner.'
d['NSPhotoLibraryUsageDescription'] = 'Tama lets you share photos from your library in chat.'
d['UIBackgroundModes'] = ['audio', 'voip', 'remote-notification']
d['ITSAppUsesNonExemptEncryption'] = False
plistlib.dump(d, open(p, 'wb'))
print('Info.plist ready')
EOF
# 6. Icons and splash screen (default icons are kept if a download fails)
#    App icon: the full-bleed Tama art. Loading screen: black, with the round Tama logo.
ICON_URL="https://tama.base44.app/icon-maskable-512.png"
LOGO_URL="https://media.base44.com/images/public/6a337e7a6b84535c235f3315/5be7aa880_TamaDesign3.png"
mkdir -p resources
rm -f resources/logo.png resources/logo-dark.png
if curl -fsSL -o resources/icon-only.png "$ICON_URL" && curl -fsSL -o resources/round-logo.png "$LOGO_URL"; then
  node - <<'JS' || echo "Splash images failed, keeping the defaults"
const sharp = require('sharp');
const fs = require('fs');
(async () => {
  const black = { r: 0, g: 0, b: 0, alpha: 1 };
  // Full-screen loading image (older Android and iPhone): logo at 42% of the width.
  const S = 2732, L = Math.round(S * 0.42);
  const logo = await sharp('resources/round-logo.png').resize(L, L, { fit: 'contain', background: { r: 0, g: 0, b: 0, alpha: 0 } }).png().toBuffer();
  for (const f of ['splash.png', 'splash-dark.png']) {
    await sharp({ create: { width: S, height: S, channels: 4, background: black } })
      .composite([{ input: logo, gravity: 'center' }]).png().toFile('resources/' + f);
  }
  // Android 12+ loading screen icon: Android shows it in a circle 2/3 the size of
  // this image, so the logo is sized to just fit inside that circle.
  const C = 864, I = Math.round(C * 0.64);
  const icon = await sharp('resources/round-logo.png').resize(I, I, { fit: 'contain', background: { r: 0, g: 0, b: 0, alpha: 0 } }).png().toBuffer();
  fs.mkdirSync('android/app/src/main/res/drawable-nodpi', { recursive: true });
  await sharp({ create: { width: C, height: C, channels: 4, background: black } })
    .composite([{ input: icon, gravity: 'center' }]).png().toFile('android/app/src/main/res/drawable-nodpi/splash_icon.png');
  console.log('Splash images made');
})().catch((e) => { console.error(e); process.exit(1); });
JS
  npx capacitor-assets generate --android --ios --iconBackgroundColor '#000000' --iconBackgroundColorDark '#000000' --splashBackgroundColor '#000000' --splashBackgroundColorDark '#000000' || echo "Icon generation failed, keeping the default icons"
  # App icon: the round Tama logo on black, so Samsung's app-opening animation and
  # the loading screen never show a white box around it.
  node - <<'JS' || echo "Round icon failed, keeping the generated icons"
const sharp = require('sharp');
const fs = require('fs');
(async () => {
  const res = 'android/app/src/main/res';
  const black = { r: 0, g: 0, b: 0, alpha: 1 };
  const clear = { r: 0, g: 0, b: 0, alpha: 0 };
  const dens = { mdpi: 1, hdpi: 1.5, xhdpi: 2, xxhdpi: 3, xxxhdpi: 4 };
  for (const [d, m] of Object.entries(dens)) {
    const dir = `${res}/mipmap-${d}`;
    fs.mkdirSync(dir, { recursive: true });
    // Adaptive icon foreground (108dp): logo fills the safe circle.
    const F = Math.round(108 * m), FL = Math.round(F * 0.64);
    const fl = await sharp('resources/round-logo.png').resize(FL, FL, { fit: 'contain', background: clear }).png().toBuffer();
    await sharp({ create: { width: F, height: F, channels: 4, background: clear } })
      .composite([{ input: fl, gravity: 'center' }]).png().toFile(`${dir}/ic_launcher_foreground.png`);
    // Older phones (48dp): logo on black.
    const L = Math.round(48 * m), LL = Math.round(L * 0.94);
    const ll = await sharp('resources/round-logo.png').resize(LL, LL, { fit: 'contain', background: clear }).png().toBuffer();
    for (const f of ['ic_launcher.png', 'ic_launcher_round.png']) {
      await sharp({ create: { width: L, height: L, channels: 4, background: black } })
        .composite([{ input: ll, gravity: 'center' }]).png().toFile(`${dir}/${f}`);
    }
  }
  console.log('Round app icon made');
})().catch((e) => { console.error(e); process.exit(1); });
JS
else
  echo "Icon download failed, keeping the default icons"
fi
for f in android/app/src/main/res/values/ic_launcher_background.xml; do
  [ -f "$f" ] && sed -i.bak 's#<color name="ic_launcher_background">[^<]*</color>#<color name="ic_launcher_background">\#000000</color>#' "$f" && rm -f "$f.bak"
done
# Loading screen colours: black on Android 12+ too, and in the Capacitor splash settings.
python3 - <<'PY'
import json, os
p = 'android/app/src/main/res/values/styles.xml'
s = open(p).read()
# Android 12+ system splash: the round Tama logo on black, with the icon's
# background also black so there's no grey/white box behind it.
import re
icon = 'splash_icon' if os.path.exists('android/app/src/main/res/drawable-nodpi/splash_icon.png') else 'splash_blank'
s = re.sub(r'\n\s*<item name="(windowSplashScreen[^"]*|postSplashScreenTheme)">[^<]*</item>', '', s)
items = ('        <item name="windowSplashScreenBackground">#FF000000</item>\n'
         '        <item name="windowSplashScreenAnimatedIcon">@drawable/' + icon + '</item>\n'
         '        <item name="windowSplashScreenIconBackgroundColor">#FF000000</item>\n'
         '        <item name="postSplashScreenTheme">@style/AppTheme.NoActionBar</item>')
s = s.replace('        <item name="android:background">@drawable/splash</item>',
              '        <item name="android:background">@drawable/splash</item>\n' + items, 1)
open(p, 'w').write(s)
open('android/app/src/main/res/drawable/splash_blank.xml', 'w').write(
    '<?xml version="1.0" encoding="utf-8"?>\n'
    '<shape xmlns:android="http://schemas.android.com/apk/res/android" android:shape="rectangle">\n'
    '    <solid android:color="#00000000" />\n'
    '    <size android:width="288dp" android:height="288dp" />\n'
    '</shape>\n')
c = json.load(open('capacitor.config.json'))
sp = c.setdefault('plugins', {}).setdefault('SplashScreen', {})
sp['backgroundColor'] = '#000000'
sp['launchShowDuration'] = 0  # no second native logo: the web app shows its own
sp.setdefault('launchAutoHide', True)
sp['showSpinner'] = False
json.dump(c, open('capacitor.config.json', 'w'), indent=2)
print('Loading screen set to black')
PY
# 7. Google Play release: version number from the Codemagic build number, and
#    release signing with the upload key Codemagic provides (android-release workflow)
python3 - <<'PY'
import re
p = 'android/app/build.gradle'
s = open(p).read()
s = re.sub(r'versionCode\s+\d+', 'versionCode((System.getenv("BUILD_NUMBER") ?: "1").toInteger())', s)
s = re.sub(r'versionName\s+"[^"]*"', 'versionName("1.0." + (System.getenv("BUILD_NUMBER") ?: "1"))', s)
if 'TAMA_RELEASE_SIGNING' not in s:
    block = ("    // TAMA_RELEASE_SIGNING: Codemagic's android_signing sets these\n"
             "    signingConfigs {\n"
             "        release {\n"
             "            if (System.getenv(\"CM_KEYSTORE_PATH\")) {\n"
             "                storeFile file(System.getenv(\"CM_KEYSTORE_PATH\"))\n"
             "                storePassword System.getenv(\"CM_KEYSTORE_PASSWORD\")\n"
             "                keyAlias System.getenv(\"CM_KEY_ALIAS\")\n"
             "                keyPassword System.getenv(\"CM_KEY_PASSWORD\")\n"
             "            }\n"
             "        }\n"
             "    }\n")
    s = s.replace('    buildTypes {', block + '    buildTypes {', 1)
    s = re.sub(r'(buildTypes\s*\{\s*release\s*\{)',
               r'\1\n            if (System.getenv("CM_KEYSTORE_PATH")) { signingConfig signingConfigs.release }', s, count=1)
open(p, 'w').write(s)
print('Release version (from BUILD_NUMBER) and signing set')
PY
