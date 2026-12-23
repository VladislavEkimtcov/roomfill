package io.github.vladislavekimtcov.roomfill;

import android.content.Context;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioRecord;
import android.media.MediaRecorder;
import android.media.audiofx.AcousticEchoCanceler;
import android.media.audiofx.AudioEffect;
import android.media.audiofx.AutomaticGainControl;
import android.media.audiofx.NoiseSuppressor;
import android.util.Base64;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;

/** 48 kHz mono float from the microphone, with nothing done to it, in 40 ms pieces. */
final class Mic {
    interface Out {
        void on(int rate, String processing);
        void pcm(String base64);
        /** why is "" when it was asked to stop. */
        void off(String why);
    }

    private static final int RATE = 48000;
    private static final int PIECE = RATE / 25;

    private final Out out;
    private volatile boolean stop;

    Mic(Out out) {
        this.out = out;
    }

    void start(final Context c) {
        new Thread(new Runnable() {
            @Override public void run() {
                record(c);
            }
        }, "mic").start();
    }

    void stop() {
        stop = true;
    }

    private void record(Context c) {
        AudioManager am = (AudioManager) c.getSystemService(Context.AUDIO_SERVICE);
        // VOICE_RECOGNITION is the next best: Android asks phones to keep gain control and noise suppression off there
        boolean raw = "true".equals(am.getProperty(AudioManager.PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED));
        AudioRecord r = null;
        String why = "";
        try {
            r = new AudioRecord.Builder()
                    .setAudioSource(raw ? MediaRecorder.AudioSource.UNPROCESSED : MediaRecorder.AudioSource.VOICE_RECOGNITION)
                    .setAudioFormat(new AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_FLOAT)
                            .setSampleRate(RATE).setChannelMask(AudioFormat.CHANNEL_IN_MONO).build())
                    .setBufferSizeInBytes(RATE * 4)
                    .build();
            String on = raw ? "" : processing(r.getAudioSessionId());
            r.startRecording();
            if (r.getRecordingState() != AudioRecord.RECORDSTATE_RECORDING) throw new IllegalStateException("another app is using it");
            out.on(r.getSampleRate(), on);
            float[] f = new float[PIECE];
            ByteBuffer b = ByteBuffer.allocate(PIECE * 4).order(ByteOrder.LITTLE_ENDIAN);
            int quiet = 0;
            while (!stop) {
                int n = r.read(f, 0, PIECE, AudioRecord.READ_BLOCKING);
                if (n < 0) throw new IllegalStateException("it stopped (" + n + ")");
                b.clear();
                boolean silent = true;
                for (int i = 0; i < n; i++) {
                    b.putFloat(f[i]);
                    if (f[i] != 0f) silent = false;
                }
                // a switched-off microphone records exact zeros; a quiet room never does
                quiet = silent ? quiet + n : 0;
                if (quiet > 2 * RATE) throw new IllegalStateException("only silence. Is microphone access off in Quick Settings?");
                if (n > 0) out.pcm(Base64.encodeToString(b.array(), 0, n * 4, Base64.NO_WRAP));
            }
        } catch (RuntimeException e) {
            why = "Microphone: " + e.getMessage();
        } finally {
            if (r != null) r.release();
        }
        out.off(why);
    }

    /** Switches the phone's own processing off; the names of what stays on. */
    private static String processing(int session) {
        String left = "";
        if (AcousticEchoCanceler.isAvailable()) left += off(AcousticEchoCanceler.create(session), "echoCancellation ");
        if (NoiseSuppressor.isAvailable()) left += off(NoiseSuppressor.create(session), "noiseSuppression ");
        if (AutomaticGainControl.isAvailable()) left += off(AutomaticGainControl.create(session), "autoGainControl ");
        return left.trim();
    }

    private static String off(AudioEffect e, String name) {
        if (e == null) return "";
        e.setEnabled(false);
        return e.getEnabled() ? name : "";
    }
}
