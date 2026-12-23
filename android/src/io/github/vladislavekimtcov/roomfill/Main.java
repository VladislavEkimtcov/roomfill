package io.github.vladislavekimtcov.roomfill;

import android.Manifest;
import android.annotation.SuppressLint;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.DialogInterface;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Gravity;
import android.view.View;
import android.view.WindowManager;
import android.webkit.JavascriptInterface;
import android.webkit.RenderProcessGoneDetail;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Button;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.TextView;

import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.net.URL;
import java.util.Scanner;

/** The dashboard's own phone page, plus what a browser won't give a plain http page: the microphone. */
public final class Main extends Activity {
    private static final int BG = 0xFF0D1014, FG = 0xFFD6DDE6, DIM = 0xFF7D8794;
    private static final String HOW = "On the PC, open Roomfill and press P. Scan the code with the camera, then tap \"Open in the Roomfill app\".";

    private final Handler ui = new Handler(Looper.getMainLooper());
    private final Runnable retry = new Runnable() {
        @Override public void run() {
            load();
        }
    };
    private SharedPreferences prefs;
    private WebView web;
    private LinearLayout panel;
    private TextView title, text;
    private Link link;
    private Mic mic;
    private boolean failed, visible;

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().setStatusBarColor(BG);
        getWindow().setNavigationBarColor(BG);
        if ((getApplicationInfo().flags & ApplicationInfo.FLAG_DEBUGGABLE) != 0) WebView.setWebContentsDebuggingEnabled(true);      // DEBUG=1 ./build.sh
        prefs = getSharedPreferences("pc", MODE_PRIVATE);
        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(BG);
        web = webView();
        root.addView(web);
        panel = panel();
        root.addView(panel);
        setContentView(root);
        if (prefs.contains("key")) link = new Link(prefs.getString("host", ""), prefs.getInt("port", 0), prefs.getString("key", ""));
        if (!opened(getIntent())) load();
    }

    @Override protected void onNewIntent(Intent i) {
        super.onNewIntent(i);
        opened(i);
    }

    @Override protected void onResume() {
        super.onResume();
        visible = true;
        web.onResume();
        if (failed) load();
    }

    @Override protected void onPause() {
        super.onPause();
        visible = false;
        ui.removeCallbacks(retry);
        stopMic();       // Android mutes it in the background anyway, which would spoil a measurement unnoticed
        web.onPause();
    }

    @Override protected void onDestroy() {
        stopMic();
        ui.removeCallbacksAndMessages(null);
        web.destroy();
        super.onDestroy();
    }

    // ---- pairing

    private boolean opened(Intent i) {
        Uri u = i == null ? null : i.getData();
        if (u == null || (i.getFlags() & Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0) return false;
        i.setData(null);
        return offer(u.toString());
    }

    private boolean offer(String s) {
        final Link l = Link.parse(s);
        if (l == null) {
            if (link == null) show("Not a Roomfill link", HOW, true);
            return false;
        }
        if (link != null && link.host.equals(l.host) && link.port == l.port) {
            pair(l);
            return true;
        }
        new AlertDialog.Builder(this)
                .setTitle("Connect to this PC?")
                .setMessage(l.host + "\n\nOnly if you just scanned the code on your own PC.")
                .setPositiveButton("Connect", new DialogInterface.OnClickListener() {
                    @Override public void onClick(DialogInterface d, int which) {
                        pair(l);
                    }
                })
                .setNegativeButton("Cancel", null)
                .show();
        return false;
    }

    private void pair(final Link l) {
        ui.removeCallbacks(retry);
        show("Connecting...", l.host, false);
        new Thread(new Runnable() {
            @Override public void run() {
                String key = null, why = "";
                try {
                    HttpURLConnection c = (HttpURLConnection) new URL(l.origin() + "/api/pair").openConnection();
                    c.setConnectTimeout(5000);
                    c.setReadTimeout(5000);
                    c.setRequestMethod("POST");
                    c.setDoOutput(true);
                    c.setFixedLengthStreamingMode(0);
                    c.setRequestProperty("X-Roomfill-Token", l.token);
                    c.getOutputStream().close();
                    int code = c.getResponseCode();
                    if (code == 200) {
                        try (InputStream in = c.getInputStream(); Scanner s = new Scanner(in, "UTF-8").useDelimiter("\\A")) {
                            key = Link.key(s.hasNext() ? s.next() : "");
                        }
                    }
                    why = code == 403 ? "This code is out of date. Scan the one on the PC's screen now." : "The PC answered " + code + ".";
                    c.disconnect();
                } catch (IOException e) {
                    why = "No answer from " + l.host + ". Is the phone on the same Wi-Fi?";
                }
                final String k = key, w = why;
                ui.post(new Runnable() {
                    @Override public void run() {
                        if (isDestroyed()) return;
                        if (k == null) {
                            show("Could not connect", w, true);
                            return;
                        }
                        link = new Link(l.host, l.port, k);
                        prefs.edit().putString("host", l.host).putInt("port", l.port).putString("key", k).apply();
                        load();
                    }
                });
            }
        }, "pair").start();
    }

    // ---- the page

    private void load() {
        ui.removeCallbacks(retry);
        failed = false;
        if (link == null) {
            show("Connect to your PC", HOW, true);
            return;
        }
        if (web.getVisibility() != View.VISIBLE && title.length() == 0) show("Connecting...", link.host, false);
        final Link l = link;
        // Windows drops what a closed port gets, and the WebView would wait for that for a minute
        new Thread(new Runnable() {
            @Override public void run() {
                boolean up = false;
                try (Socket s = new Socket()) {
                    s.connect(new InetSocketAddress(l.host, l.port), 1500);
                    up = true;
                } catch (IOException e) {
                    // up stays false
                }
                final boolean ok = up;
                ui.post(new Runnable() {
                    @Override public void run() {
                        if (isDestroyed() || l != link) return;
                        if (ok) web.loadUrl(l.page());
                        else waiting();
                    }
                });
            }
        }, "knock").start();
    }

    private void waiting() {
        failed = true;
        show("Waiting for the PC", "No answer from " + link.host + ".\n\nOpen Roomfill on the PC (press W there if the phone page is off). This connects by itself.", false);
        ui.removeCallbacks(retry);
        if (visible) ui.postDelayed(retry, 2000);
    }

    @SuppressLint({"SetJavaScriptEnabled", "AddJavascriptInterface"})
    private WebView webView() {
        WebView w = new WebView(this);
        w.setBackgroundColor(BG);
        w.setVisibility(View.INVISIBLE);
        w.getSettings().setJavaScriptEnabled(true);
        w.getSettings().setAllowFileAccess(false);
        w.getSettings().setAllowContentAccess(false);
        w.addJavascriptInterface(new Bridge(), "RoomfillApp");
        w.setWebViewClient(new WebViewClient() {
            @Override public boolean shouldOverrideUrlLoading(WebView v, WebResourceRequest r) {
                return link == null || !r.getUrl().toString().startsWith(link.origin() + "/");      // nothing else gets the microphone
            }

            @Override public void onReceivedError(WebView v, WebResourceRequest r, WebResourceError e) {
                if (!r.isForMainFrame()) return;
                waiting();
            }

            @Override public void onReceivedHttpError(WebView v, WebResourceRequest r, WebResourceResponse e) {
                if (!r.isForMainFrame()) return;
                failed = true;
                if (e.getStatusCode() == 403) show("Pair again", "The PC no longer knows this phone.\n\n" + HOW, true);
                else show("Waiting for the PC", "It answered " + e.getStatusCode() + ".", false);
            }

            /** Android may take the page's process away while the app is in the background. */
            public boolean onRenderProcessGone(WebView v, RenderProcessGoneDetail d) {
                recreate();
                return true;
            }

            @Override public void onPageFinished(WebView v, String url) {
                if (failed || link == null) return;
                panel.setVisibility(View.GONE);
                web.setVisibility(View.VISIBLE);
            }
        });
        return w;
    }

    private void js(final String call) {
        ui.post(new Runnable() {
            @Override public void run() {
                if (!isDestroyed()) web.evaluateJavascript(call, null);
            }
        });
    }

    /** What the page may ask for. Runs on a WebView thread. */
    private final class Bridge {
        @JavascriptInterface public void micStart() {
            ui.post(new Runnable() {
                @Override public void run() {
                    if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) startMic();
                    else requestPermissions(new String[] {Manifest.permission.RECORD_AUDIO}, 1);
                }
            });
        }

        @JavascriptInterface public void micStop() {
            ui.post(new Runnable() {
                @Override public void run() {
                    stopMic();
                }
            });
        }
    }

    // ---- the microphone

    @Override public void onRequestPermissionsResult(int code, String[] names, int[] got) {
        if (got.length > 0 && got[0] == PackageManager.PERMISSION_GRANTED) startMic();
        else js("rfMicOff('The room check needs the microphone. Allow it in the app\\'s settings.')");
    }

    private void startMic() {
        if (mic != null) return;
        final Mic[] self = new Mic[1];
        self[0] = mic = new Mic(new Mic.Out() {
            @Override public void on(int rate, String processing) {
                js("rfMicOn(" + rate + "," + processing.isEmpty() + ",'" + processing + "')");
            }

            @Override public void pcm(String base64) {
                js("rfMicPcm('" + base64 + "')");
            }

            @Override public void off(final String why) {
                ui.post(new Runnable() {
                    @Override public void run() {
                        if (mic != self[0]) return;      // stopped on purpose: the page already knows
                        mic = null;
                        getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
                        js("rfMicOff('" + why.replaceAll("[\\\\'\\n\\r]", " ") + "')");
                    }
                });
            }
        });
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        mic.start(getApplicationContext());
    }

    private void stopMic() {
        if (mic == null) return;
        mic.stop();
        mic = null;
        getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        if (!isDestroyed()) web.evaluateJavascript("window.rfMicOff&&rfMicOff('')", null);
    }

    // ---- the screen without a page

    private void show(String head, String body, boolean paste) {
        web.setVisibility(View.INVISIBLE);
        title.setText(head);
        text.setText(body);
        for (int i = 2; i < panel.getChildCount(); i++) panel.getChildAt(i).setVisibility(paste ? View.VISIBLE : View.GONE);
        panel.setVisibility(View.VISIBLE);
    }

    private LinearLayout panel() {
        int pad = Math.round(28 * getResources().getDisplayMetrics().density);
        LinearLayout p = new LinearLayout(this);
        p.setOrientation(LinearLayout.VERTICAL);
        p.setGravity(Gravity.CENTER_VERTICAL);
        p.setPadding(pad, pad, pad, pad);
        title = new TextView(this);
        title.setTextColor(FG);
        title.setTextSize(24);
        p.addView(title);
        text = new TextView(this);
        text.setTextColor(DIM);
        text.setTextSize(16);
        text.setPadding(0, pad / 2, 0, pad);
        p.addView(text);
        final EditText box = new EditText(this);
        box.setHint("or paste the link here");
        box.setTextColor(FG);
        box.setHintTextColor(DIM);
        box.setSingleLine(true);
        p.addView(box);
        Button go = new Button(this);
        go.setText("Connect");
        go.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) {
                String s = box.getText().toString();
                if (Link.parse(s) == null) box.setError("Looks like http://10.0.0.15:47621/?t=...");
                else offer(s);
            }
        });
        p.addView(go);
        return p;
    }
}
