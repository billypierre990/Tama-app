package com.billypierre.tama;

import android.os.Bundle;

import com.getcapacitor.BridgeActivity;

public class MainActivity extends BridgeActivity {
    @Override
    public void onCreate(Bundle savedInstanceState) {
        // Tama's own native pieces (speaker / earpiece for calls).
        registerPlugin(TamaAudioPlugin.class);
        super.onCreate(savedInstanceState);
        // Call audio and the partner's video start without an extra tap.
        if (getBridge() != null && getBridge().getWebView() != null) {
            getBridge().getWebView().getSettings().setMediaPlaybackRequiresUserGesture(false);
        }
    }
}
