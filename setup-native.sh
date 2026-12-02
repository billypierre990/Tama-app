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
    "SplashScreen": { "launchShowDuration": 1500, "launchAutoHide": true, "backgroundColor": "#ffffff", "showSpinner": false }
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
# 3. Android call audio plugin
J=android/app/src/main/java/com/billypierre/tama
mkdir -p "$J"
cat > "$J/MainActivity.java" <<'EOF'
package com.billypierre.tama;

import android.os.Bundle;

import com.getcapacitor.BridgeActivity;

public class MainActivity extends BridgeActivity {
    @Override
    public void onCreate(Bundle savedInstanceState) {
        registerPlugin(TamaAudioPlugin.class);
        super.onCreate(savedInstanceState);
    }
}
EOF
cat > "$J/TamaAudioPlugin.java" <<'EOF'
package com.billypierre.tama;

import android.content.Context;
import android.media.AudioDeviceInfo;
import android.media.AudioManager;
import android.os.Build;

import com.getcapacitor.JSObject;
import com.getcapacitor.Plugin;
import com.getcapacitor.PluginCall;
import com.getcapacitor.PluginMethod;
import com.getcapacitor.annotation.CapacitorPlugin;

import java.util.List;

/**
 * Call audio for Tama on Android.
 * Used from the web app via window.Capacitor.Plugins.TamaAudio (see src/lib/nativeApp.js):
 *   startCall()          phone goes into call audio mode (echo cancelling, earpiece routing)
 *   endCall()            back to normal audio
 *   setSpeaker({on})     loudspeaker (true) or earpiece (false)
 */
@CapacitorPlugin(name = "TamaAudio")
public class TamaAudioPlugin extends Plugin {

    private AudioManager audio() {
        return (AudioManager) getContext().getSystemService(Context.AUDIO_SERVICE);
    }

    @PluginMethod
    public void startCall(PluginCall call) {
        AudioManager am = audio();
        am.setMode(AudioManager.MODE_IN_COMMUNICATION);
        JSObject ret = new JSObject();
        ret.put("mode", "communication");
        call.resolve(ret);
    }

    @PluginMethod
    public void endCall(PluginCall call) {
        AudioManager am = audio();
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            am.clearCommunicationDevice();
        } else {
            am.setSpeakerphoneOn(false);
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
            int wanted = on ? AudioDeviceInfo.TYPE_BUILTIN_SPEAKER : AudioDeviceInfo.TYPE_BUILTIN_EARPIECE;
            AudioDeviceInfo target = null;
            List<AudioDeviceInfo> devices = am.getAvailableCommunicationDevices();
            for (AudioDeviceInfo d : devices) {
                if (d.getType() == wanted) { target = d; break; }
            }
            if (target != null) {
                ok = am.setCommunicationDevice(target);
            } else if (!on) {
                am.clearCommunicationDevice();
            } else {
                ok = false;
            }
        } else {
            am.setSpeakerphoneOn(on);
        }
        JSObject ret = new JSObject();
        ret.put("on", on);
        ret.put("ok", ok);
        call.resolve(ret);
    }

    @PluginMethod
    public void getState(PluginCall call) {
        AudioManager am = audio();
        boolean speaker;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            AudioDeviceInfo d = am.getCommunicationDevice();
            speaker = d != null && d.getType() == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER;
        } else {
            speaker = am.isSpeakerphoneOn();
        }
        JSObject ret = new JSObject();
        ret.put("speaker", speaker);
        ret.put("inCall", am.getMode() == AudioManager.MODE_IN_COMMUNICATION);
        call.resolve(ret);
    }
}
EOF
# 4. Android permissions (added once)
python3 - <<'EOF'
p = 'android/app/src/main/AndroidManifest.xml'
s = open(p).read()
perms = ['ACCESS_NETWORK_STATE', 'CAMERA', 'RECORD_AUDIO', 'MODIFY_AUDIO_SETTINGS', 'BLUETOOTH_CONNECT',
         'WAKE_LOCK', 'VIBRATE', 'POST_NOTIFICATIONS', 'USE_FULL_SCREEN_INTENT', 'FOREGROUND_SERVICE',
         'FOREGROUND_SERVICE_PHONE_CALL', 'FOREGROUND_SERVICE_MICROPHONE', 'FOREGROUND_SERVICE_CAMERA']
add = ''
for x in perms:
    if 'android.permission.' + x + '"' not in s:
        add += '    <uses-permission android:name="android.permission.%s" />\n' % x
for f in ['camera', 'microphone', 'telephony']:
    if 'android.hardware.' + f + '"' not in s:
        add += '    <uses-feature android:name="android.hardware.%s" android:required="false" />\n' % f
s = s.replace('</manifest>', add + '</manifest>')
if 'showWhenLocked' not in s:
    s = s.replace('android:launchMode="singleTask"', 'android:launchMode="singleTask"\n            android:showWhenLocked="true"\n            android:turnScreenOn="true"')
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
# 6. Icons and splash screens from the live app (default icons are kept if this fails)
mkdir -p resources
if curl -fsSL -o resources/logo.png https://tama.base44.app/icon-maskable-512.png; then
  npx capacitor-assets generate --android --ios --iconBackgroundColor '#ffffff' --iconBackgroundColorDark '#ffffff' --splashBackgroundColor '#ffffff' --splashBackgroundColorDark '#ffffff' || echo "Icon generation failed, keeping the default icons"
else
  echo "Icon download failed, keeping the default icons"
fi
