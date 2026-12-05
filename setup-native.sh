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
    "SplashScreen": { "launchShowDuration": 1500, "launchAutoHide": true, "backgroundColor": "#000000", "showSpinner": false }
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
    static final String CH_RING = "tama_ring_v1";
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
        if (nm.getNotificationChannel(CH_RING) == null) {
            NotificationChannel ring = new NotificationChannel(CH_RING, "Incoming calls", NotificationManager.IMPORTANCE_HIGH);
            ring.setDescription("Rings when your partner calls.");
            Uri tone = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE);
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
# Not used (the call service is microphone|camera|mediaPlayback), and Play asks about every one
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
else
  echo "Icon download failed, keeping the default icons"
fi
# Loading screen colours: black on Android 12+ too, and in the Capacitor splash settings.
python3 - <<'PY'
import json, os
p = 'android/app/src/main/res/values/styles.xml'
s = open(p).read()
if 'windowSplashScreenBackground' not in s:
    items = '        <item name="windowSplashScreenBackground">#FF000000</item>\n'
    if os.path.exists('android/app/src/main/res/drawable-nodpi/splash_icon.png'):
        items += '        <item name="windowSplashScreenAnimatedIcon">@drawable/splash_icon</item>\n'
    s = s.replace('        <item name="android:background">@drawable/splash</item>',
                  '        <item name="android:background">@drawable/splash</item>\n' + items.rstrip('\n'))
    open(p, 'w').write(s)
c = json.load(open('capacitor.config.json'))
sp = c.setdefault('plugins', {}).setdefault('SplashScreen', {})
sp['backgroundColor'] = '#000000'
sp.setdefault('launchShowDuration', 1500)
sp.setdefault('launchAutoHide', True)
sp['showSpinner'] = False
json.dump(c, open('capacitor.config.json', 'w'), indent=2)
print('Loading screen set to black')
PY
# 7. Google Play release: version number from the Codemagic build number, and signing with
#    the upload key when Codemagic provides it (android_signing in codemagic.yaml).
python3 - <<'PY2'
import re
p = 'android/app/build.gradle'
g = open(p).read()
if 'TAMA_RELEASE_SIGNING' not in g:
    g = re.sub(r'versionCode \d+', 'versionCode((System.getenv("BUILD_NUMBER") ?: "1").toInteger())', g, count=1)
    g = re.sub(r'versionName "[^"]*"', 'versionName("1.0." + (System.getenv("BUILD_NUMBER") ?: "1"))', g, count=1)
    signing = """    // TAMA_RELEASE_SIGNING
    signingConfigs {
        release {
            if (System.getenv("CM_KEYSTORE_PATH")) {
                storeFile file(System.getenv("CM_KEYSTORE_PATH"))
                storePassword System.getenv("CM_KEYSTORE_PASSWORD")
                keyAlias System.getenv("CM_KEY_ALIAS")
                keyPassword System.getenv("CM_KEY_PASSWORD")
            }
        }
    }
    buildTypes {
        release {
            if (System.getenv("CM_KEYSTORE_PATH")) {
                signingConfig signingConfigs.release
            }"""
    g = g.replace("""    buildTypes {
        release {""", signing, 1)
    open(p, 'w').write(g)
print('Release version and signing ready')
PY2
