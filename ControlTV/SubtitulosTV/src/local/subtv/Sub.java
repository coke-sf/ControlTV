package local.subtv;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.PixelFormat;
import android.graphics.Typeface;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.SystemClock;
import android.text.Html;
import android.util.DisplayMetrics;
import android.util.Log;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.WindowManager;
import android.widget.TextView;

import java.io.File;
import java.io.FileInputStream;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Servicio que muestra un .srt encima de lo que se esté viendo.
 * Órdenes (am start-foreground-service -n local.subtv/.Sub -a ...):
 *   local.subtv.LOAD   --es file <ruta> [--el ms <inicio>]   carga y empieza a correr
 *   local.subtv.TOGGLE / PLAY / PAUSE
 *   local.subtv.SHIFT  --el ms <+/- milisegundos>             adelanta / atrasa
 *   local.subtv.SEEK   --el ms <posición>                     salta a un tiempo
 *   local.subtv.STOP                                          quita los subtítulos
 */
public class Sub extends Service {
    static final String TAG = "SubtitulosTV";

    static final class Cue { long a, b; CharSequence text; }

    private final Handler h = new Handler(Looper.getMainLooper());
    private WindowManager wm;
    private TextView line, osd;
    private View lineHost, osdHost;
    private List<Cue> cues = new ArrayList<>();
    private boolean playing = false;
    private long anchor = 0;   // elapsedRealtime cuando la posición era 0 (si corre)
    private long pausedAt = 0; // posición cuando está en pausa
    private int shown = -2;

    private final Runnable tick = new Runnable() {
        @Override public void run() {
            long t = SystemClock.elapsedRealtime();
            // TV en reposo: los subtítulos se cierran (no deben reaparecer al encenderla).
            if (pm != null && !pm.isInteractive()) { Log.i(TAG, "pantalla apagada: cierro"); stopSelf(); return; }
            if (t - lastFgCheck >= 500) { lastFgCheck = t; checkForeground(); }
            if (t - lastAudioCheck >= 100) { lastAudioCheck = t; checkAudio(); }
            render();
            h.postDelayed(this, 50);
        }
    };
    private android.os.PowerManager pm;
    private final android.content.BroadcastReceiver screenOff = new android.content.BroadcastReceiver() {
        @Override public void onReceive(android.content.Context c, Intent i) {
            Log.i(TAG, "SCREEN_OFF: cierro");
            stopSelf();
        }
    };
    private boolean screenOffRegistered = false;
    private final Runnable hideOsd = new Runnable() {
        @Override public void run() { if (osd != null) osd.setVisibility(View.GONE); }
    };

    @Override public IBinder onBind(Intent i) { return null; }

    @Override public int onStartCommand(Intent in, int flags, int id) {
        // (TCL bloquea startForeground: el servicio vive porque tiene una ventana visible encima.)
        String act = in == null ? null : in.getAction();
        if (act == null) return START_NOT_STICKY;
        // Una orden del usuario mientras está en otra app: esa pasa a ser el reproductor.
        if (away && !"local.subtv.STOP".equals(act) && !"local.subtv.STATE".equals(act)
                && !"local.subtv.LOAD".equals(act)) {
            String fg = foreground();
            if (fg != null && !fg.equals(launcher())) { player = fg; setAway(false); }
        }
        try {
            switch (act) {
                case "local.subtv.LOAD": {
                    String f = in.getStringExtra("file");
                    if (f == null) f = "sub.srt";
                    File file = f.startsWith("/") ? new File(f) : new File(getFilesDir(), f);
                    cues = parse(readUtf8(file));
                    ensureViews();
                    // El reproductor es la app que está al frente ahora (o la próxima, si está el inicio).
                    String fg = foreground();
                    player = (fg == null || fg.equals(launcher())) ? null : fg;
                    away = false;
                    Log.i(TAG, "reproductor: " + player);
                    playing = false; pausedAt = Math.max(0, in.getLongExtra("ms", 0)); shown = -2;
                    userPaused = false; checkAudio(); apply();
                    flash(cues.isEmpty() ? "El archivo no tiene subtítulos" : "Subtítulos ▶  " + fmt(pos()));
                    break;
                }
                case "local.subtv.TOGGLE": setPlaying(userPaused); break;
                case "local.subtv.PLAY": setPlaying(true); break;
                case "local.subtv.PAUSE": setPlaying(false); break;
                case "local.subtv.SHIFT": {
                    long d = in.getLongExtra("ms", 0);
                    // Adelantar los subtítulos = mostrarlos antes = posición mayor.
                    seek(pos() + d);
                    flash((d > 0 ? "Subtítulos +" : "Subtítulos −") + secs(Math.abs(d)) + "   (" + fmt(pos()) + ")");
                    break;
                }
                case "local.subtv.SEEK":
                    seek(in.getLongExtra("ms", 0));
                    flash((playing ? "▶ " : "⏸ ") + fmt(pos()));
                    break;
                case "local.subtv.CALZAR":
                    calzar = !calzar; pick = 0; lastHint = null;
                    if (!calzar) flash("Calzador cerrado");
                    break;
                case "local.subtv.PICK":
                    if (!calzar) { calzar = true; pick = 0; }
                    pick += in.getIntExtra("d", 1);
                    lastHint = null;
                    break;
                case "local.subtv.MARK": {
                    int c = candidate();
                    if (c < 0) { flash("No quedan frases para calzar"); break; }
                    long before = pos();
                    seek(cues.get(c).a);
                    calzar = false;
                    long d = pos() - before;
                    flash("Calzado ✓  (" + (d >= 0 ? "+" : "−") + secs(Math.abs(d)) + ")");
                    break;
                }
                case "local.subtv.STATE": {
                    // Para Control TV: posición actual (ms) y si hay subtítulos cargados.
                    java.io.FileOutputStream o = new java.io.FileOutputStream(new File(getFilesDir(), "state"));
                    o.write((pos() + " " + cues.size() + " " + (playing ? 1 : 0) + "\n").getBytes(StandardCharsets.UTF_8));
                    o.close();
                    break;
                }
                case "local.subtv.MSG": {
                    String t = in.getStringExtra("t");
                    if (t != null) { ensureViews(); flash(t.replace('_', ' ')); }
                    break;
                }
                case "local.subtv.STOP":
                    stopSelf();
                    break;
            }
        } catch (Exception e) {
            Log.e(TAG, "orden " + act, e);
            if (osd != null) flash("Error: " + e.getMessage());
        }
        return START_NOT_STICKY;
    }

    @Override public void onDestroy() {
        h.removeCallbacksAndMessages(null);
        if (screenOffRegistered) { try { unregisterReceiver(screenOff); } catch (Exception ignored) {} screenOffRegistered = false; }
        if (wm != null) {
            if (lineHost != null) try { wm.removeView(lineHost); } catch (Exception ignored) {}
            if (osdHost != null) try { wm.removeView(osdHost); } catch (Exception ignored) {}
        }
        super.onDestroy();
    }

    // ---- tiempo ----
    // Los subtítulos corren solo si hay sonido de video/música en la TV (se pausan solos
    // cuando se pausa la película o se queda cargando) y el usuario no los pausó a mano.
    private boolean userPaused = false;
    private boolean audioOn = true;
    private android.media.AudioManager am;
    private long lastAudioCheck = 0;

    private long pos() { return playing ? SystemClock.elapsedRealtime() - anchor : pausedAt; }
    private void seek(long p) {
        if (p < 0) p = 0;
        if (playing) anchor = SystemClock.elapsedRealtime() - p; else pausedAt = p;
        shown = -2;
    }
    private void apply() {
        boolean eff = !userPaused && audioOn && !away;
        if (eff == playing) return;
        long now = pos();
        playing = eff;
        if (eff) anchor = SystemClock.elapsedRealtime() - now; else pausedAt = now;
    }
    private void checkAudio() {
        if (am == null) am = (android.media.AudioManager) getSystemService(AUDIO_SERVICE);
        boolean m = am.isMusicActive();
        if (m != audioOn) { audioOn = m; apply(); }
    }
    private void setPlaying(boolean p) {
        userPaused = !p;
        checkAudio();
        apply();
        String extra = (!userPaused && !audioOn) ? "  (esperando el sonido del video)" : "";
        flash((userPaused ? "⏸ " : "▶ ") + fmt(pos()) + extra);
    }

    // ---- app al frente ----
    // Los subtítulos solo se ven sobre el reproductor donde se cargaron. Si se abre otra app
    // (YouTube, el inicio…) se ocultan y el tiempo se detiene; al volver, siguen donde iban.
    // Usa las estadísticas de uso (permiso GET_USAGE_STATS que da Control TV por ADB);
    // sin ese permiso no se sabe qué app está al frente y los subtítulos se quedan visibles.
    private String player = null;   // paquete del reproductor; null = aún no se sabe
    private boolean away = false;
    private long lastFgCheck = 0, fgSince = 0;
    private String fgCache = null, launcherPkg = null;

    private String launcher() {
        if (launcherPkg == null) {
            Intent i = new Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME);
            android.content.pm.ResolveInfo r = getPackageManager().resolveActivity(i, 0);
            launcherPkg = (r == null || r.activityInfo == null) ? "" : r.activityInfo.packageName;
        }
        return launcherPkg;
    }

    /** Paquete de la última actividad que pasó al frente, o null si no hay permiso / datos. */
    private String foreground() {
        try {
            android.app.usage.UsageStatsManager u =
                (android.app.usage.UsageStatsManager) getSystemService(USAGE_STATS_SERVICE);
            long now = System.currentTimeMillis();
            long from = fgCache == null ? now - 6 * 3600_000L : fgSince;
            android.app.usage.UsageEvents ev = u.queryEvents(from, now);
            android.app.usage.UsageEvents.Event e = new android.app.usage.UsageEvents.Event();
            while (ev.hasNextEvent()) {
                ev.getNextEvent(e);
                if (e.getEventType() == android.app.usage.UsageEvents.Event.ACTIVITY_RESUMED
                        && !getPackageName().equals(e.getPackageName())) {
                    fgCache = e.getPackageName();
                    fgSince = e.getTimeStamp();
                }
            }
        } catch (Exception ex) { Log.w(TAG, "foreground", ex); }
        return fgCache;
    }

    private void checkForeground() {
        String fg = foreground();
        if (fg == null) return;
        if (player == null) {
            if (!fg.equals(launcher())) { player = fg; Log.i(TAG, "reproductor: " + player); }
            return;
        }
        setAway(!fg.equals(player));
    }

    private void setAway(boolean a) {
        if (a == away) return;
        away = a;
        Log.i(TAG, a ? "otra app al frente: oculto" : "volvió el reproductor: muestro");
        apply();
        shown = -2;
        if (a && osd != null) { h.removeCallbacks(hideOsd); osd.setVisibility(View.GONE); calzar = false; }
    }

    // ---- calzador ----
    private boolean calzar = false;
    private int pick = 0;          // corrimiento elegido con ⌥↑/⌥↓ respecto de la próxima frase
    private String lastHint = null;

    /** Índice de la frase a calzar: la próxima que aún no empieza, corrida por `pick`. */
    private int candidate() {
        if (cues.isEmpty()) return -1;
        long p = pos();
        int next = cues.size();
        for (int i = 0; i < cues.size(); i++) if (cues.get(i).a > p) { next = i; break; }
        int c = next + pick;
        if (c < 0) { pick -= c; c = 0; }
        if (c >= cues.size()) { pick -= c - (cues.size() - 1); c = cues.size() - 1; }
        return c;
    }

    private void renderHint() {
        int c = candidate();
        String hint = c < 0 ? "No hay frases" : cues.get(c).text.toString().replace('\n', ' ');
        if (hint.length() > 90) hint = hint.substring(0, 87) + "…";
        String key = c + "|" + hint;
        if (key.equals(lastHint)) return;
        lastHint = key;
        osd.setText(Html.fromHtml("<b>CALZADOR</b> · frase " + (c + 1) + " de " + cues.size()
            + "<br><font color='#FFD54F'>«" + Html.escapeHtml(hint) + "»</font>"
            + "<br><small>⌘Enter cuando la escuchen · ⌥↑ ⌥↓ otra frase · ⌘K salir</small>",
            Html.FROM_HTML_MODE_LEGACY));
        osd.setVisibility(View.VISIBLE);
        h.removeCallbacks(hideOsd);
    }

    // ---- dibujo ----
    private void render() {
        if (line == null) return;
        if (calzar) renderHint();
        long p = pos();
        int idx = -1;
        // Búsqueda binaria del último subtítulo que empieza antes de p.
        int lo = 0, hi = cues.size() - 1;
        while (lo <= hi) {
            int m = (lo + hi) >>> 1;
            if (cues.get(m).a <= p) { idx = m; lo = m + 1; } else hi = m - 1;
        }
        if (idx >= 0 && cues.get(idx).b <= p) idx = -1;
        if (away) idx = -1;
        if (idx == shown) return;
        shown = idx;
        // La ventana nunca se oculta (solo queda vacía y transparente): si Android la ve invisible,
        // considera que la app no se usa y la congela, y los subtítulos dejan de aparecer.
        if (idx < 0) { line.setText(" "); line.setBackgroundColor(0x00000000); }
        else { line.setText(cues.get(idx).text); line.setBackgroundColor(0x99000000); }
        line.setVisibility(View.VISIBLE);
    }

    private void flash(String s) {
        if (osd == null) return;
        osd.setText(s);
        osd.setVisibility(View.VISIBLE);
        h.removeCallbacks(hideOsd);
        h.postDelayed(hideOsd, 2500);
    }

    private void ensureViews() {
        if (line != null) return;
        wm = (WindowManager) getSystemService(WINDOW_SERVICE);
        DisplayMetrics dm = new DisplayMetrics();
        wm.getDefaultDisplay().getRealMetrics(dm);
        int H = Math.min(dm.heightPixels, dm.widthPixels);

        line = new TextView(this);
        line.setTextColor(Color.WHITE);
        line.setTypeface(Typeface.DEFAULT_BOLD);
        line.setTextSize(TypedValue.COMPLEX_UNIT_PX, H * 0.030f);
        line.setGravity(Gravity.CENTER_HORIZONTAL);
        line.setShadowLayer(H * 0.006f, 0, 0, Color.BLACK);
        line.setBackgroundColor(0x99000000);
        int pad = (int) (H * 0.012f);
        line.setPadding(pad * 2, pad / 2, pad * 2, pad / 2);
        line.setVisibility(View.VISIBLE);
        WindowManager.LayoutParams lp = params();
        lp.gravity = Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL;
        lp.y = (int) (H * 0.07f);
        lineHost = line;
        wm.addView(line, lp);

        osd = new TextView(this);
        osd.setTextColor(Color.WHITE);
        osd.setTextSize(TypedValue.COMPLEX_UNIT_PX, H * 0.030f);
        osd.setBackgroundColor(0xCC000000);
        osd.setPadding(pad * 2, pad, pad * 2, pad);
        osd.setVisibility(View.GONE);
        WindowManager.LayoutParams lo = params();
        lo.gravity = Gravity.TOP | Gravity.END;
        lo.x = (int) (H * 0.04f); lo.y = (int) (H * 0.04f);
        osdHost = osd;
        wm.addView(osd, lo);

        pm = (android.os.PowerManager) getSystemService(POWER_SERVICE);
        if (!screenOffRegistered) {
            registerReceiver(screenOff, new android.content.IntentFilter(Intent.ACTION_SCREEN_OFF));
            screenOffRegistered = true;
        }

        h.removeCallbacks(tick);
        h.post(tick);
    }

    private static WindowManager.LayoutParams params() {
        return new WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT, WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            // Sin FLAG_NOT_TOUCHABLE: Android la volvería 80 % transparente. NOT_FOCUSABLE deja el control a la app de abajo.
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT);
    }

    private void goForeground() {
        NotificationManager nm = getSystemService(NotificationManager.class);
        nm.createNotificationChannel(new NotificationChannel("sub", "Subtítulos", NotificationManager.IMPORTANCE_MIN));
        Notification n = new Notification.Builder(this, "sub")
            .setContentTitle("Subtítulos TV").setSmallIcon(android.R.drawable.ic_media_play).build();
        startForeground(1, n);
    }

    // ---- SRT ----
    static String readUtf8(File f) throws Exception {
        try (InputStream in = new FileInputStream(f)) {
            byte[] b = new byte[(int) f.length()];
            int off = 0, r;
            while (off < b.length && (r = in.read(b, off, b.length - off)) > 0) off += r;
            return new String(b, 0, off, StandardCharsets.UTF_8);
        }
    }

    static final Pattern TIME = Pattern.compile(
        "(\\d+):(\\d{1,2}):(\\d{1,2})[,.](\\d{1,3})\\s*-->\\s*(\\d+):(\\d{1,2}):(\\d{1,2})[,.](\\d{1,3})");

    static List<Cue> parse(String s) {
        s = s.replace("﻿", "").replace("\r\n", "\n").replace('\r', '\n');
        List<Cue> out = new ArrayList<>();
        String[] lines = s.split("\n", -1);
        for (int i = 0; i < lines.length; i++) {
            Matcher m = TIME.matcher(lines[i]);
            if (!m.find()) continue;
            StringBuilder t = new StringBuilder();
            int j = i + 1;
            for (; j < lines.length && !lines[j].trim().isEmpty(); j++) {
                if (TIME.matcher(lines[j]).find()) break;
                if (t.length() > 0) t.append('\n');
                t.append(lines[j].trim());
            }
            Cue c = new Cue();
            c.a = ms(m, 1); c.b = ms(m, 5);
            String txt = t.toString().replaceAll("\\{\\\\[^}]*\\}", "");   // {\an8} y similares
            txt = txt.replace("&", "&amp;").replaceAll("<(?!/?(i|b|u|font)\\b)", "&lt;").replace("\n", "<br>");
            c.text = Html.fromHtml(txt, Html.FROM_HTML_MODE_LEGACY);
            if (c.b > c.a && c.text.toString().trim().length() > 0) out.add(c);
            i = j - 1;
        }
        out.sort((x, y) -> Long.compare(x.a, y.a));
        return out;
    }

    static long ms(Matcher m, int g) {
        String frac = m.group(g + 3);
        while (frac.length() < 3) frac += "0";
        return ((Long.parseLong(m.group(g)) * 60 + Long.parseLong(m.group(g + 1))) * 60
            + Long.parseLong(m.group(g + 2))) * 1000 + Long.parseLong(frac);
    }

    static String fmt(long ms) {
        long s = ms / 1000;
        return s >= 3600 ? String.format("%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String.format("%d:%02d", s / 60, s % 60);
    }
    static String secs(long ms) {
        return (ms % 1000 == 0 ? String.valueOf(ms / 1000) : String.format("%.1f", ms / 1000.0)).replace('.', ',') + " s";
    }
}
