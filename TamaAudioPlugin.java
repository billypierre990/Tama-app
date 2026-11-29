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
 * Speaker or earpiece for Tama's calls. A web page can't pick the phone's
 * earpiece; this native piece can. Called from the web app as
 * window.Capacitor.Plugins.TamaAudio.setSpeaker({ on: true | false }).
 */
@CapacitorPlugin(name = "TamaAudio")
public class TamaAudioPlugin extends Plugin {

    private AudioManager audio() {
        return (AudioManager) getContext().getSystemService(Context.AUDIO_SERVICE);
    }

    /** Puts the phone's sound into "call" mode (earpiece-capable, echo cancelling). */
    @PluginMethod
    public void startCall(PluginCall call) {
        AudioManager am = audio();
        am.setMode(AudioManager.MODE_IN_COMMUNICATION);
        call.resolve();
    }

    /** Back to normal sound when the call ends. */
    @PluginMethod
    public void endCall(PluginCall call) {
        AudioManager am = audio();
        if (Build.VERSION.SDK_INT >= 31) am.clearCommunicationDevice();
        else am.setSpeakerphoneOn(false);
        am.setMode(AudioManager.MODE_NORMAL);
        call.resolve();
    }

    /** on = loudspeaker, off = earpiece (held to the ear). */
    @PluginMethod
    public void setSpeaker(PluginCall call) {
        boolean on = Boolean.TRUE.equals(call.getBoolean("on", true));
        AudioManager am = audio();
        am.setMode(AudioManager.MODE_IN_COMMUNICATION);
        boolean ok = false;
        if (Build.VERSION.SDK_INT >= 31) {
            int wanted = on ? AudioDeviceInfo.TYPE_BUILTIN_SPEAKER : AudioDeviceInfo.TYPE_BUILTIN_EARPIECE;
            List<AudioDeviceInfo> devices = am.getAvailableCommunicationDevices();
            for (AudioDeviceInfo d : devices) {
                if (d.getType() == wanted) {
                    ok = am.setCommunicationDevice(d);
                    break;
                }
            }
        }
        if (!ok) {
            am.setSpeakerphoneOn(on);
            ok = true;
        }
        JSObject ret = new JSObject();
        ret.put("speaker", on);
        ret.put("ok", ok);
        call.resolve(ret);
    }
}
