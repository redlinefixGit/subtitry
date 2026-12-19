package pro.redlinefix.subtitry;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraManager;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.VibrationEffect;
import android.os.Vibrator;
import android.provider.Settings;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowManager;
import android.webkit.JavascriptInterface;
import android.webkit.PermissionRequest;
import android.webkit.RenderProcessGoneDetail;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Button;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

import org.json.JSONArray;

import java.util.ArrayList;
import java.util.List;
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
    private static final long RETRY_MS = 4000;

    private static final int BG = Color.parseColor("#FFFDF7");
    private static final int INK = Color.parseColor("#111111");
    private static final int MUTE = Color.parseColor("#6B6B6B");
    private static final int GREEN = Color.parseColor("#11823B");
    private static final int RED = Color.parseColor("#C2261D");
    private static final int SOFT = Color.parseColor("#F3EFE3");

    private SharedPreferences prefs;
    private FrameLayout root;
    private WebView web;
    private View offline;
    private PermissionRequest pendingRequest;
    private boolean asking;
    private boolean pageOk;
    private long loadedAt;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private boolean ringing;
    private boolean torchOn;
    private long ringUntil;
    private final Runnable ringTick = new Runnable() {
        @Override public void run() { ringStep(); }
    };
    private final Runnable retry = new Runnable() {
        @Override public void run() { if (web != null) load(); }
    };

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        prefs = getSharedPreferences("subtitry", MODE_PRIVATE);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        getWindow().setStatusBarColor(BG);
        getWindow().getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR);
        root = new FrameLayout(this);
        root.setBackgroundColor(BG);
        setContentView(root);
        // Ссылку из запуска читаем только при первом создании: после пересоздания окна
        // старая ссылка не должна снова менять комнату.
        if (state == null) takeRoomFrom(getIntent());
        if (room() == null) showSetup(null); else showWeb();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        String before = room();
        takeRoomFrom(intent);
        String now = room();
        if (now != null && (!now.equals(before) || web == null)) showWeb();
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (web == null) return;
        web.onResume();
        // Страница на сайте обновляется; раз в несколько часов берём свежую,
        // но только когда нет ни звонка, ни вызова.
        if (pageOk && loadedAt > 0 && System.currentTimeMillis() - loadedAt > STALE_MS) {
            web.evaluateJavascript("(window.subsBusy ? subsBusy() : true)", value -> {
                if ("false".equals(value)) load();
            });
        }
    }

    @Override
    protected void onDestroy() {
        stopRing();
        handler.removeCallbacksAndMessages(null);
        if (pendingRequest != null) { pendingRequest.deny(); pendingRequest = null; }
        if (web != null) { web.destroy(); web = null; }
        super.onDestroy();
    }

    @Override
    public void onBackPressed() {
        // «Назад» не закрывает разговор, а сворачивает приложение.
        moveTaskToBack(true);
    }

    private boolean debuggable() {
        return (getApplicationInfo().flags & ApplicationInfo.FLAG_DEBUGGABLE) != 0;
    }

    // ---------- Комната ----------

    /** Комната деда: та, что вставили вручную, иначе вшитая при сборке. */
    private String room() {
        String r = prefs.getString("room", null);
        if (r != null) return r;
        String baked = getString(R.string.baked_room);
        return baked.matches("[0-9a-f]{24}") ? baked : null;
    }

    private static String findRoom(String text) {
        if (text == null) return null;
        Matcher m = ROOM.matcher(text);
        return m.find() ? m.group(1).toLowerCase() : null;
    }

    private void takeRoomFrom(Intent intent) {
        if (intent == null) return;
        // Только для проверки в эмуляторе: отладочная сборка может открыть страницу с этого компьютера.
        if (debuggable()) {
            String base = intent.getStringExtra("base");
            if (base != null && base.startsWith("http://localhost:")) prefs.edit().putString("base", base).apply();
        }
        if (intent.getData() == null) return;
        String found = findRoom(intent.getData().toString());
        if (found != null) prefs.edit().putString("room", found).apply();
        intent.setData(null);
    }

    private String base() {
        String b = debuggable() ? prefs.getString("base", null) : null;
        return b != null ? b : BASE;
    }

    private boolean ourHost(Uri url) {
        if (url == null) return false;
        if (HOST.equals(url.getHost())) return true;
        return debuggable() && "localhost".equals(url.getHost());
    }

    // ---------- Внешний вид ----------

    private int dp(float v) {
        return Math.round(TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics()));
    }

    private TextView text(String s, int sp, int color, boolean bold) {
        TextView t = new TextView(this);
        t.setText(s);
        t.setTextSize(TypedValue.COMPLEX_UNIT_SP, sp);
        t.setTextColor(color);
        t.setLineSpacing(0, 1.15f);
        if (bold) t.setTypeface(Typeface.create("sans-serif-medium", Typeface.BOLD));
        return t;
    }

    private GradientDrawable round(int color, float radiusDp) {
        GradientDrawable d = new GradientDrawable();
        d.setColor(color);
        d.setCornerRadius(dp(radiusDp));
        return d;
    }

    private Button bigButton(String s, int bg, int fg) {
        Button b = new Button(this);
        b.setText(s);
        b.setAllCaps(false);
        b.setTextSize(TypedValue.COMPLEX_UNIT_SP, 24);
        b.setTextColor(fg);
        b.setTypeface(Typeface.create("sans-serif-medium", Typeface.BOLD));
        b.setBackground(round(bg, 22));
        b.setMinHeight(dp(76));
        b.setStateListAnimator(null);
        return b;
    }

    private LinearLayout.LayoutParams below(int topDp) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(topDp);
        return lp;
    }

    // ---------- Первый запуск ----------

    private void showSetup(String error) {
        destroyWeb();
        root.removeAllViews();
        ScrollView scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(24), dp(40), dp(24), dp(32));
        scroll.addView(box);

        box.addView(text("Субтитры", 36, INK, true));
        box.addView(text("Здесь вы будете читать, что говорит внук, и сможете ему позвонить.", 21, INK, false), below(14));

        TextView how = text("Один раз: скопируйте ссылку, которую прислал внук, и нажмите зелёную кнопку.", 19, MUTE, false);
        box.addView(how, below(18));

        Button paste = bigButton("Вставить ссылку", GREEN, Color.WHITE);
        box.addView(paste, below(28));

        final TextView note = text(error == null ? "" : error, 19, RED, false);
        box.addView(note, below(16));

        TextView manual = text("Или введите ссылку вручную:", 17, MUTE, false);
        box.addView(manual, below(28));
        final EditText field = new EditText(this);
        field.setHint("https://…#…");
        field.setTextSize(TypedValue.COMPLEX_UNIT_SP, 18);
        field.setMinLines(2);
        field.setPadding(dp(16), dp(14), dp(16), dp(14));
        field.setBackground(round(SOFT, 14));
        box.addView(field, below(8));
        Button done = bigButton("Готово", SOFT, INK);
        done.setTextSize(TypedValue.COMPLEX_UNIT_SP, 20);
        done.setMinHeight(dp(60));
        box.addView(done, below(12));

        paste.setOnClickListener(v -> {
            ClipboardManager cb = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
            ClipData clip = cb == null ? null : cb.getPrimaryClip();
            CharSequence got = clip != null && clip.getItemCount() > 0 ? clip.getItemAt(0).coerceToText(MainActivity.this) : null;
            if (got == null || got.length() == 0) { note.setText("В буфере пусто. Сначала скопируйте ссылку от внука: нажмите на неё и держите, затем «Копировать»."); return; }
            field.setText(got);
            accept(got.toString(), note);
        });
        done.setOnClickListener(v -> accept(field.getText().toString(), note));
        root.addView(scroll);
    }

    private void accept(String text, TextView note) {
        String found = findRoom(text);
        if (found == null) { note.setText("Это не похоже на ссылку от внука. В ней должен быть длинный код после знака #."); return; }
        prefs.edit().putString("room", found).apply();
        showWeb();
    }

    // ---------- Страница ----------

    private void destroyWeb() {
        stopRing();
        handler.removeCallbacks(retry);
        if (pendingRequest != null) { pendingRequest.deny(); pendingRequest = null; }
        if (web != null) {
            root.removeView(web);
            web.destroy();
            web = null;
        }
    }

    private void showWeb() {
        destroyWeb();
        root.removeAllViews();
        if (debuggable()) WebView.setWebContentsDebuggingEnabled(true);
        web = new WebView(this);
        web.setBackgroundColor(BG);
        WebSettings s = web.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setMediaPlaybackRequiresUserGesture(false);
        s.setTextZoom(100);   // крупность текста задаёт страница, системный масштаб шрифта её не ломает
        s.setUserAgentString(s.getUserAgentString() + " SubtitryApp/1");
        web.addJavascriptInterface(new Bridge(), "SubtitryAndroid");
        web.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                Uri url = request.getUrl();
                if (ourHost(url)) return false;
                // Чужие ссылки внутри приложения не открываем.
                try { startActivity(new Intent(Intent.ACTION_VIEW, url)); } catch (Exception ignored) { }
                return true;
            }

            @Override
            public void onPageFinished(WebView view, String url) {
                if (view != web) return;
                if (pageOk) hideOffline();
            }

            @Override
            public void onReceivedError(WebView view, WebResourceRequest request, WebResourceError error) {
                if (view != web || !request.isForMainFrame()) return;
                failed();
            }

            @Override
            public void onReceivedHttpError(WebView view, WebResourceRequest request, WebResourceResponse response) {
                if (view != web || !request.isForMainFrame()) return;
                failed();
            }

            @Override
            public boolean onRenderProcessGone(WebView view, RenderProcessGoneDetail detail) {
                // Движок страницы упал или его выгрузила система: создаём страницу заново,
                // а не даём упасть всему приложению.
                if (view == web) { web = null; root.removeView(view); }
                view.destroy();
                handler.postDelayed(() -> { if (!isFinishing() && room() != null) showWeb(); }, 300);
                return true;
            }
        });
        web.setWebChromeClient(new WebChromeClient() {
            @Override
            public void onPermissionRequest(final PermissionRequest request) {
                runOnUiThread(() -> handlePermission(request));
            }

            @Override
            public void onPermissionRequestCanceled(PermissionRequest request) {
                if (request == pendingRequest) pendingRequest = null;
            }
        });
        root.addView(web, new FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        load();
        // Разрешения просим сразу, чтобы первый звонок не начинался с вопросов.
        List<String> missing = missingPermissions();
        if (!missing.isEmpty() && !asking) { asking = true; requestPermissions(missing.toArray(new String[0]), REQ_MEDIA); }
    }

    private void load() {
        String r = room();
        if (web == null || r == null) return;
        handler.removeCallbacks(retry);
        pageOk = true;
        loadedAt = System.currentTimeMillis();
        web.loadUrl(base() + "?app=android#" + r);
    }

    private void failed() {
        pageOk = false;
        showOffline();
        handler.removeCallbacks(retry);
        handler.postDelayed(retry, RETRY_MS);
    }

    private void showOffline() {
        if (offline != null) return;
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setGravity(Gravity.CENTER);
        box.setBackgroundColor(BG);
        box.setPadding(dp(32), dp(32), dp(32), dp(32));
        box.setClickable(true);
        TextView t = text("Нет интернета", 32, INK, true);
        t.setGravity(Gravity.CENTER);
        box.addView(t);
        TextView s = text("Проверяю снова каждые несколько секунд. Как только связь появится, экран откроется сам.", 20, MUTE, false);
        s.setGravity(Gravity.CENTER);
        box.addView(s, below(16));
        offline = box;
        root.addView(box, new FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
    }

    private void hideOffline() {
        if (offline == null) return;
        root.removeView(offline);
        offline = null;
    }

    // ---------- Звонок: вибрация и вспышка ----------
    // Дед не слышит звонка, поэтому входящий — это сильная вибрация и мигающая вспышка.

    private final class Bridge {
        @JavascriptInterface
        public void vibrate(String pattern) {
            handler.post(() -> vibratePattern(pattern));
        }

        @JavascriptInterface
        public void ring(boolean on) {
            handler.post(() -> { if (on) startRing(); else stopRing(); });
        }
    }

    private Vibrator vibrator() {
        return (Vibrator) getSystemService(Context.VIBRATOR_SERVICE);
    }

    private void vibratePattern(String json) {
        try {
            JSONArray a = new JSONArray(json);
            if (a.length() == 0) return;
            long[] p = new long[a.length() + 1];
            p[0] = 0;
            for (int i = 0; i < a.length(); i++) p[i + 1] = Math.max(0, Math.min(3000, a.getLong(i)));
            Vibrator v = vibrator();
            if (v == null) return;
            if (Build.VERSION.SDK_INT >= 26) v.vibrate(VibrationEffect.createWaveform(p, -1)); else v.vibrate(p, -1);
        } catch (Exception ignored) { }
    }

    private void startRing() {
        ringUntil = System.currentTimeMillis() + 60000;
        if (ringing) return;
        ringing = true;
        handler.post(ringTick);
    }

    private void stopRing() {
        ringing = false;
        handler.removeCallbacks(ringTick);
        torch(false);
        Vibrator v = vibrator();
        if (v != null) try { v.cancel(); } catch (Exception ignored) { }
    }

    private void ringStep() {
        if (!ringing || System.currentTimeMillis() > ringUntil) { stopRing(); return; }
        torch(!torchOn);
        if (torchOn) vibratePattern("[450]");
        handler.postDelayed(ringTick, 500);
    }

    private void torch(boolean on) {
        if (on == torchOn) return;
        torchOn = on;
        if (Build.VERSION.SDK_INT < 23) return;
        try {
            CameraManager cm = (CameraManager) getSystemService(Context.CAMERA_SERVICE);
            if (cm == null) return;
            for (String id : cm.getCameraIdList()) {
                Boolean flash = cm.getCameraCharacteristics(id).get(CameraCharacteristics.FLASH_INFO_AVAILABLE);
                Integer facing = cm.getCameraCharacteristics(id).get(CameraCharacteristics.LENS_FACING);
                if (Boolean.TRUE.equals(flash) && facing != null && facing == CameraCharacteristics.LENS_FACING_BACK) { cm.setTorchMode(id, on); return; }
            }
        } catch (Exception ignored) { }
    }

    // ---------- Камера и микрофон ----------

    private boolean granted(String p) {
        return checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED;
    }

    private List<String> missingPermissions() {
        List<String> m = new ArrayList<>();
        if (!granted(Manifest.permission.RECORD_AUDIO)) m.add(Manifest.permission.RECORD_AUDIO);
        if (!granted(Manifest.permission.CAMERA)) m.add(Manifest.permission.CAMERA);
        return m;
    }

    private void handlePermission(PermissionRequest request) {
        if (!ourHost(request.getOrigin())) { request.deny(); return; }
        List<String> needed = new ArrayList<>();
        for (String r : request.getResources()) {
            if (PermissionRequest.RESOURCE_AUDIO_CAPTURE.equals(r) && !granted(Manifest.permission.RECORD_AUDIO)) needed.add(Manifest.permission.RECORD_AUDIO);
            if (PermissionRequest.RESOURCE_VIDEO_CAPTURE.equals(r) && !granted(Manifest.permission.CAMERA)) needed.add(Manifest.permission.CAMERA);
        }
        if (needed.isEmpty()) { answer(request); return; }
        // Ответ на прежний запрос отдаём сразу, новый ждёт решения в системном окне.
        if (pendingRequest != null) answer(pendingRequest);
        pendingRequest = request;
        if (asking) return;   // системное окно уже открыто: ответим, когда человек решит
        asking = true;
        requestPermissions(needed.toArray(new String[0]), REQ_MEDIA);
    }

    /** Отдаём странице только то, что разрешено в системе. */
    private void answer(PermissionRequest request) {
        List<String> ok = new ArrayList<>();
        for (String r : request.getResources()) {
            if (PermissionRequest.RESOURCE_AUDIO_CAPTURE.equals(r) && granted(Manifest.permission.RECORD_AUDIO)) ok.add(r);
            if (PermissionRequest.RESOURCE_VIDEO_CAPTURE.equals(r) && granted(Manifest.permission.CAMERA)) ok.add(r);
        }
        if (ok.isEmpty()) request.deny(); else request.grant(ok.toArray(new String[0]));
    }

    @Override
    public void onRequestPermissionsResult(int code, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(code, permissions, results);
        if (code != REQ_MEDIA) return;
        asking = false;
        if (pendingRequest != null) { PermissionRequest r = pendingRequest; pendingRequest = null; answer(r); }
        // Микрофон запрещён насовсем: система больше не спросит, ведём в настройки.
        if (!granted(Manifest.permission.RECORD_AUDIO) && !shouldShowRequestPermissionRationale(Manifest.permission.RECORD_AUDIO)
                && permissions.length > 0) {
            showSettingsHelp();
        }
    }

    private void showSettingsHelp() {
        if (isFinishing()) return;
        new AlertDialog.Builder(this)
                .setTitle("Нужен микрофон")
                .setMessage("Без микрофона и камеры не получится звонить внуку. Откройте настройки, выберите «Разрешения» и включите «Микрофон» и «Камеру».")
                .setPositiveButton("Открыть настройки", (d, w) -> {
                    try {
                        startActivity(new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", getPackageName(), null)));
                    } catch (Exception ignored) { }
                })
                .setNegativeButton("Позже", null)
                .show();
    }
}
