package pro.redlinefix.subtitry;

import android.Manifest;
import android.app.Activity;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowManager;
import android.webkit.PermissionRequest;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;

import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Приложение деда: значок на рабочем столе открывает страницу субтитров сразу в его комнате,
 * без ссылок и браузера. Внутри та же страница, что на сайте: крупный текст и кнопка
 * «Позвонить внуку». Комната запоминается один раз при установке.
 */
public class MainActivity extends Activity {
    private static final String HOST = "redlinefixgit.github.io";
    private static final String BASE = "https://redlinefixgit.github.io/subtitry/";
    private static final Pattern ROOM = Pattern.compile("(?<![0-9a-fA-F])([0-9a-fA-F]{24})(?![0-9a-fA-F])");
    private static final int REQ_MEDIA = 1;
    private static final long STALE_MS = 6L * 60 * 60 * 1000;

    private SharedPreferences prefs;
    private WebView web;
    private PermissionRequest pendingRequest;
    private long loadedAt;
    private final Handler handler = new Handler(Looper.getMainLooper());

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        prefs = getSharedPreferences("subtitry", MODE_PRIVATE);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        takeRoomFrom(getIntent());
        if (room() == null) showSetup(null); else showWeb();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        String before = room();
        takeRoomFrom(intent);
        String now = room();
        if (now != null && !now.equals(before)) showWeb();
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (web != null) {
            web.onResume();
            // Страница на сайте обновляется; раз в несколько часов берём свежую.
            if (loadedAt > 0 && System.currentTimeMillis() - loadedAt > STALE_MS) load();
        }
    }

    @Override
    protected void onDestroy() {
        if (web != null) { web.destroy(); web = null; }
        super.onDestroy();
    }

    @Override
    public void onBackPressed() {
        // «Назад» не закрывает разговор, а сворачивает приложение.
        moveTaskToBack(true);
    }

    // ---------- Комната ----------

    private String room() {
        return prefs.getString("room", null);
    }

    private static String findRoom(String text) {
        if (text == null) return null;
        Matcher m = ROOM.matcher(text);
        return m.find() ? m.group(1).toLowerCase() : null;
    }

    private void takeRoomFrom(Intent intent) {
        if (intent == null || intent.getData() == null) return;
        String found = findRoom(intent.getData().toString());
        if (found != null) prefs.edit().putString("room", found).apply();
    }

    // ---------- Первый запуск ----------

    private int dp(int v) {
        return (int) TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics());
    }

    private TextView text(String s, int sp, int color) {
        TextView t = new TextView(this);
        t.setText(s);
        t.setTextSize(TypedValue.COMPLEX_UNIT_SP, sp);
        t.setTextColor(color);
        t.setLineSpacing(0, 1.2f);
        return t;
    }

    private void showSetup(String error) {
        web = null;
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setBackgroundColor(Color.parseColor("#FFFDF7"));
        box.setPadding(dp(24), dp(56), dp(24), dp(24));
        box.setGravity(Gravity.TOP);

        LinearLayout.LayoutParams gap = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        gap.topMargin = dp(18);

        TextView title = text("Субтитры", 34, Color.parseColor("#111111"));
        title.setTypeface(title.getTypeface(), android.graphics.Typeface.BOLD);
        box.addView(title);
        box.addView(text("Скопируйте ссылку, которую прислал внук, и нажмите кнопку. Это нужно сделать один раз.", 20, Color.parseColor("#111111")), gap);

        Button paste = new Button(this);
        paste.setText("Вставить ссылку");
        paste.setTextSize(TypedValue.COMPLEX_UNIT_SP, 22);
        paste.setAllCaps(false);
        paste.setMinHeight(dp(72));
        box.addView(paste, gap);

        final EditText field = new EditText(this);
        field.setHint("или введите ссылку здесь");
        field.setTextSize(TypedValue.COMPLEX_UNIT_SP, 18);
        field.setSingleLine(false);
        field.setMinLines(2);
        box.addView(field, gap);

        Button done = new Button(this);
        done.setText("Готово");
        done.setTextSize(TypedValue.COMPLEX_UNIT_SP, 20);
        done.setAllCaps(false);
        done.setMinHeight(dp(60));
        box.addView(done, gap);

        final TextView note = text(error == null ? "" : error, 18, Color.parseColor("#C2261D"));
        box.addView(note, gap);

        paste.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) {
                ClipboardManager cb = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
                ClipData clip = cb == null ? null : cb.getPrimaryClip();
                CharSequence got = clip != null && clip.getItemCount() > 0 ? clip.getItemAt(0).coerceToText(MainActivity.this) : null;
                if (got == null || got.length() == 0) { note.setText("В буфере пусто. Сначала скопируйте ссылку от внука."); return; }
                field.setText(got);
                accept(got.toString(), note);
            }
        });
        done.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) { accept(field.getText().toString(), note); }
        });
        setContentView(box);
    }

    private void accept(String text, TextView note) {
        String found = findRoom(text);
        if (found == null) { note.setText("Это не похоже на ссылку от внука. В ней должен быть длинный код после знака #."); return; }
        prefs.edit().putString("room", found).apply();
        showWeb();
    }

    // ---------- Страница ----------

    private void showWeb() {
        if (web != null) { web.destroy(); }
        web = new WebView(this);
        web.setBackgroundColor(Color.parseColor("#FFFDF7"));
        WebSettings s = web.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setDatabaseEnabled(true);
        s.setMediaPlaybackRequiresUserGesture(false);
        s.setUserAgentString(s.getUserAgentString() + " SubtitryApp/1");
        web.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                Uri url = request.getUrl();
                if (HOST.equals(url.getHost())) return false;
                // Чужие ссылки внутри приложения не открываем.
                try { startActivity(new Intent(Intent.ACTION_VIEW, url)); } catch (Exception ignored) { }
                return true;
            }

            @Override
            public void onReceivedError(WebView view, WebResourceRequest request, WebResourceError error) {
                // Нет сети при запуске: пробуем снова, пока страница не откроется.
                if (request.isForMainFrame()) handler.postDelayed(new Runnable() {
                    @Override public void run() { if (web != null) load(); }
                }, 4000);
            }
        });
        web.setWebChromeClient(new WebChromeClient() {
            @Override
            public void onPermissionRequest(final PermissionRequest request) {
                runOnUiThread(new Runnable() {
                    @Override public void run() {
                        if (!HOST.equals(request.getOrigin().getHost())) { request.deny(); return; }
                        if (hasMedia()) { request.grant(request.getResources()); return; }
                        pendingRequest = request;
                        askMedia();
                    }
                });
            }
        });
        setContentView(web);
        load();
        // Разрешения просим сразу, чтобы первый звонок не начинался с вопросов.
        if (!hasMedia()) askMedia();
    }

    private void load() {
        String r = room();
        if (web == null || r == null) return;
        loadedAt = System.currentTimeMillis();
        web.loadUrl(BASE + "?app=android#" + r);
    }

    private boolean hasMedia() {
        return checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
                && checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED;
    }

    private void askMedia() {
        requestPermissions(new String[]{Manifest.permission.CAMERA, Manifest.permission.RECORD_AUDIO}, REQ_MEDIA);
    }

    @Override
    public void onRequestPermissionsResult(int code, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(code, permissions, results);
        if (code != REQ_MEDIA || pendingRequest == null) return;
        PermissionRequest request = pendingRequest;
        pendingRequest = null;
        // Микрофона достаточно для разговора без видео; страница сама перейдёт на звук, если камеры нет.
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) request.grant(request.getResources());
        else request.deny();
    }
}
