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
import android.media.AudioDeviceCallback;
import android.media.AudioDeviceInfo;
import android.media.AudioManager;
import android.net.Uri;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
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
 *   startCall({video})   call audio mode (echo cancelling); sound goes to Bluetooth first, then a wired
 *                        headset, then the earpiece (never the loudspeaker unless chosen),
 *                        shows the "call in progress" notification that keeps the call alive in the
 *                        background, and turns the screen off at your ear on voice calls
 *   endCall()            back to normal audio, notification removed
 *   setSpeaker({on})     loudspeaker (true) or headset/earpiece (false)
 *   getState()           { speaker, inCall, headset, bluetooth, route }
 *   getPushToken()       { token } for Firebase push (incoming calls and messages when closed)
 *   clearAlerts()        removes Tama's call and message notifications
 * Event "hangup": the Hang up button on the call notification was tapped.
 * Event "pushToken": the push token changed.
 * Event "route": earbuds connected/removed mid-call and the sound moved ({ route, speaker }).
 */
@CapacitorPlugin(name = "TamaAudio")
public class TamaAudioPlugin extends Plugin {

    private static TamaAudioPlugin instance;
    private static volatile boolean callLive = false;
    private PowerManager.WakeLock proximityLock;
    private boolean inCall = false;
    private boolean videoCall = false;
    private boolean speakerChosen = false;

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
        if (firstStart) {
            // Every call starts off the loudspeaker: Bluetooth if connected,
            // then a wired headset, then the earpiece. Speaker only by choice.
            speakerChosen = false;
            applyRoute(am);
            watchDevices(am);
        }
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
        ret.put("route", currentRoute(am));
        call.resolve(ret);
    }

    @PluginMethod
    public void endCall(PluginCall call) {
        inCall = false;
        callLive = false;
        videoCall = false;
        speakerChosen = false;
        CallService.stop(getContext());
        releaseProximity();
        AudioManager am = audio();
        unwatchDevices(am);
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
        speakerChosen = on;
        boolean ok = applyRoute(am);
        updateProximity();
        JSObject ret = new JSObject();
        ret.put("on", on);
        ret.put("ok", ok);
        ret.put("route", currentRoute(am));
        call.resolve(ret);
    }

    @PluginMethod
    public void getState(PluginCall call) {
        AudioManager am = audio();
        JSObject ret = new JSObject();
        ret.put("speaker", isSpeakerOn(am));
        ret.put("inCall", am.getMode() == AudioManager.MODE_IN_COMMUNICATION);
        ret.put("headset", headsetDevice(am) != null);
        ret.put("bluetooth", bluetoothDevice(am) != null || (Build.VERSION.SDK_INT < Build.VERSION_CODES.S && hasBluetoothHeadsetLegacy(am)));
        ret.put("route", currentRoute(am));
        call.resolve(ret);
    }

    // ---- routing helpers ----

    /**
     * Sends call audio where it belongs: the loudspeaker only when the user
     * chose it; otherwise Bluetooth first, then a wired headset, then the
     * earpiece. Returns false if the wanted device couldn't be selected.
     */
    private boolean applyRoute(AudioManager am) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                AudioDeviceInfo target = speakerChosen
                        ? findDevice(am, AudioDeviceInfo.TYPE_BUILTIN_SPEAKER)
                        : headsetDevice(am);
                if (target == null && !speakerChosen) target = findDevice(am, AudioDeviceInfo.TYPE_BUILTIN_EARPIECE);
                if (target != null) return am.setCommunicationDevice(target);
                if (!speakerChosen) { am.clearCommunicationDevice(); return true; }
                return false;
            }
            if (speakerChosen) {
                if (am.isBluetoothScoOn()) { am.stopBluetoothSco(); am.setBluetoothScoOn(false); }
                am.setSpeakerphoneOn(true);
            } else {
                am.setSpeakerphoneOn(false);
                if (hasBluetoothHeadsetLegacy(am)) { am.startBluetoothSco(); am.setBluetoothScoOn(true); }
                else if (am.isBluetoothScoOn()) { am.stopBluetoothSco(); am.setBluetoothScoOn(false); }
            }
            return true;
        } catch (Exception e) {
            return false;
        }
    }

    /** "speaker", "bluetooth", "headset" or "earpiece". */
    private String currentRoute(AudioManager am) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            AudioDeviceInfo d = am.getCommunicationDevice();
            if (d == null) return "earpiece";
            if (d.getType() == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER) return "speaker";
            if (isBluetoothType(d.getType())) return "bluetooth";
            if (d.getType() == AudioDeviceInfo.TYPE_WIRED_HEADSET || d.getType() == AudioDeviceInfo.TYPE_WIRED_HEADPHONES
                    || d.getType() == AudioDeviceInfo.TYPE_USB_HEADSET) return "headset";
            return "earpiece";
        }
        if (am.isSpeakerphoneOn()) return "speaker";
        if (am.isBluetoothScoOn()) return "bluetooth";
        if (am.isWiredHeadsetOn()) return "headset";
        return "earpiece";
    }

    private static boolean isBluetoothType(int t) {
        return t == AudioDeviceInfo.TYPE_BLUETOOTH_SCO
                || t == AudioDeviceInfo.TYPE_BLE_HEADSET
                || t == AudioDeviceInfo.TYPE_BLE_SPEAKER
                || t == AudioDeviceInfo.TYPE_HEARING_AID;
    }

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

    /** A Bluetooth headset, earbuds, car kit or hearing aid (newest Android only). */
    private AudioDeviceInfo bluetoothDevice(AudioManager am) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return null;
        int[] preferred = {
                AudioDeviceInfo.TYPE_BLE_HEADSET,
                AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
                AudioDeviceInfo.TYPE_HEARING_AID,
                AudioDeviceInfo.TYPE_BLE_SPEAKER,
        };
        for (int t : preferred) {
            AudioDeviceInfo d = findDevice(am, t);
            if (d != null) return d;
        }
        return null;
    }

    /** Bluetooth first, then a wired/USB headset (newest Android only). */
    private AudioDeviceInfo headsetDevice(AudioManager am) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return null;
        AudioDeviceInfo bt = bluetoothDevice(am);
        if (bt != null) return bt;
        int[] wired = {
                AudioDeviceInfo.TYPE_WIRED_HEADSET,
                AudioDeviceInfo.TYPE_USB_HEADSET,
                AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
        };
        for (int t : wired) {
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

    // ---- earbuds connected or removed during a call ----

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private AudioDeviceCallback deviceCallback;

    private void watchDevices(AudioManager am) {
        if (deviceCallback != null) return;
        deviceCallback = new AudioDeviceCallback() {
            @Override
            public void onAudioDevicesAdded(AudioDeviceInfo[] added) {
                boolean bt = false;
                for (AudioDeviceInfo d : added) if (isBluetoothType(d.getType())) bt = true;
                // Earbuds or a car kit just connected: they win, even over the speaker.
                if (bt) speakerChosen = false;
                rerouteSoon();
            }

            @Override
            public void onAudioDevicesRemoved(AudioDeviceInfo[] removed) {
                // Earbuds gone: back to the earpiece (or the speaker if chosen), never a surprise speaker.
                rerouteSoon();
            }
        };
        try { am.registerAudioDeviceCallback(deviceCallback, mainHandler); } catch (Exception ignored) { }
    }

    private void unwatchDevices(AudioManager am) {
        mainHandler.removeCallbacksAndMessages(null);
        if (deviceCallback == null) return;
        try { am.unregisterAudioDeviceCallback(deviceCallback); } catch (Exception ignored) { }
        deviceCallback = null;
    }

    private void rerouteSoon() {
        mainHandler.removeCallbacksAndMessages(null);
        // Bluetooth call audio becomes selectable a moment after the device appears.
        mainHandler.postDelayed(this::rerouteNow, 600);
        mainHandler.postDelayed(this::rerouteNow, 2000);
    }

    private void rerouteNow() {
        if (!inCall) return;
        AudioManager am = audio();
        applyRoute(am);
        updateProximity();
        JSObject data = new JSObject();
        data.put("route", currentRoute(am));
        data.put("speaker", isSpeakerOn(am));
        notifyListeners("route", data, true);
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
 *   anything else (quiz, game, ...) a plain alert that opens data.url
 */
public class TamaMessagingService extends FirebaseMessagingService {
    static final String BASE_URL = "https://tama.base44.app";
    static final String CH_RING = "tama_ring_v2"; // v2: Tama's own "Moon chimes" ringtone
    static final String CH_MSG = "tama_msg_v1";
    static final String CH_MISSED = "tama_missed_v1";
    static final int ID_RING = 5001;
    static final int ID_MISSED = 5002;
    static final int ID_MSG = 5003;
    static final int ID_OTHER = 5004;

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
        } else {
            // Any other alert (quiz, couple game turn, ...): title + body that
            // opens the page in "url". One slot per tag, newest replaces last.
            if (MainActivity.isVisible) return;
            String url = text(d.get("url"), "/");
            String tag = text(d.get("tag"), "tama-other");
            String body = text(d.get("body"), "");
            NotificationCompat.Builder b = new NotificationCompat.Builder(this, CH_MSG)
                    .setSmallIcon(getApplicationInfo().icon)
                    .setContentTitle(text(d.get("title"), "Tama"))
                    .setContentText(body)
                    .setStyle(new NotificationCompat.BigTextStyle().bigText(body))
                    .setPriority(NotificationCompat.PRIORITY_HIGH)
                    .setAutoCancel(true)
                    .setContentIntent(openIntent(this, url, 6 + (tag.hashCode() & 0xff)));
            if (photo != null) b.setLargeIcon(photo);
            nm.notify(tag, ID_OTHER, b.build());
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
for f in ['camera', 'microphone', 'telephony', 'screen.portrait']:
    if 'android.hardware.' + f + '"' not in s:
        add += '    <uses-feature android:name="android.hardware.%s" android:required="false" />\n' % f
s = s.replace('</manifest>', add + '</manifest>')
# Not declared on Google Play, so drop it if an older run added it.
s = s.replace('    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_PHONE_CALL" />\n', '')
# Tama is portrait only: the phone never turns the app sideways.
if 'android:screenOrientation=' not in s:
    s = s.replace('android:launchMode="singleTask"', 'android:launchMode="singleTask"\n            android:screenOrientation="portrait"', 1)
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
# 6. Icons and splash screen. Built into this file, so no download is needed:
#    the round Tama emblem (same as the Google Play icon), on black.
mkdir -p resources
rm -f resources/logo.png resources/logo-dark.png
base64 -d > resources/tama-emblem.webp <<'B64'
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
nmEDcANjYCj/btKaNRKHe5DJQgAAAAAAAA==
B64
node -e "require('sharp')('resources/tama-emblem.webp').png().toFile('resources/round-logo.png').then(()=>console.log('Tama emblem ready'))"
# iPhone and fallback icon: the emblem on black, full size
node -e "const s=require('sharp');s('resources/tama-emblem.webp').resize(920,920).png().toBuffer().then(b=>s({create:{width:1024,height:1024,channels:4,background:{r:0,g:0,b:0,alpha:1}}}).composite([{input:b,gravity:'center'}]).png().toFile('resources/icon-only.png'))"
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
  npx capacitor-assets generate --android --ios --iconBackgroundColor '#000000' --iconBackgroundColorDark '#000000' --splashBackgroundColor '#000000' --splashBackgroundColorDark '#000000' || echo "Icon generation failed"
# Android app icon: the emblem on black (adaptive icon + older phones)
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
    const F = Math.round(108 * m), FL = Math.round(F * 0.68);
    const fl = await sharp('resources/tama-emblem.webp').resize(FL, FL, { fit: 'contain', background: clear }).png().toBuffer();
    await sharp({ create: { width: F, height: F, channels: 4, background: clear } })
      .composite([{ input: fl, gravity: 'center' }]).png().toFile(`${dir}/ic_launcher_foreground.png`);
    // Older phones (48dp): logo on black.
    const L = Math.round(48 * m), LL = Math.round(L * 0.94);
    const ll = await sharp('resources/tama-emblem.webp').resize(LL, LL, { fit: 'contain', background: clear }).png().toBuffer();
    for (const f of ['ic_launcher.png', 'ic_launcher_round.png']) {
      await sharp({ create: { width: L, height: L, channels: 4, background: black } })
        .composite([{ input: ll, gravity: 'center' }]).png().toFile(`${dir}/${f}`);
    }
  }
  console.log('Round app icon made');
})().catch((e) => { console.error(e); process.exit(1); });
JS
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
# versionCode = minutes since 1 Jan 2026, so every build gets a new, higher
# number and Google Play never says "version code already used" (Codemagic's
# BUILD_NUMBER can repeat). Matches both the stock line and older rewrites.
s = re.sub(r'versionCode[ \t]*(\d+|\(.*\))[ \t]*(?=\n)',
           'versionCode((int)((System.currentTimeMillis() / 1000L - 1767225600L) / 60L))', s)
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
