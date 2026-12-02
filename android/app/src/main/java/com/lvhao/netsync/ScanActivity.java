package com.lvhao.netsync;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.os.Bundle;
import android.util.Log;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.TextView;
import android.widget.Toast;

import androidx.annotation.NonNull;
import androidx.camera.core.CameraSelector;
import androidx.camera.core.ImageAnalysis;
import androidx.camera.core.ImageProxy;
import androidx.camera.core.Preview;
import androidx.camera.lifecycle.ProcessCameraProvider;
import androidx.camera.view.PreviewView;
import androidx.core.content.ContextCompat;
import androidx.lifecycle.Lifecycle;
import androidx.lifecycle.LifecycleOwner;
import androidx.lifecycle.LifecycleRegistry;

import com.google.common.util.concurrent.ListenableFuture;
import com.google.zxing.BarcodeFormat;
import com.google.zxing.BinaryBitmap;
import com.google.zxing.DecodeHintType;
import com.google.zxing.MultiFormatReader;
import com.google.zxing.PlanarYUVLuminanceSource;
import com.google.zxing.Result;
import com.google.zxing.common.HybridBinarizer;

import org.json.JSONException;
import org.json.JSONObject;

import java.util.Collections;
import java.util.EnumMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * 扫码配对。
 *
 * 用 CameraX（主流做法）：
 *  - PreviewView 负责预览，scaleType=fillCenter 自动等比裁切，不会拉伸；
 *  - ImageAnalysis 提供已旋转到显示方向的 YUV 帧，ZXing 不需要再自己算旋转。
 */
public class ScanActivity extends Activity {

    private static final String TAG = "NetSyncScan";

    private PreviewView preview;
    private TextView hint;
    private TextView paste;
    private ExecutorService analysisExecutor;
    private ProcessCameraProvider cameraProvider;
    private final MultiFormatReader zxing = new MultiFormatReader();
    private volatile boolean decoding;
    private volatile boolean done;
    private int frameCount;
    private final CameraLifecycle cameraLifecycle = new CameraLifecycle();

    /** 普通 Activity 不是 LifecycleOwner，这里用一个轻量适配器把生命周期转给 CameraX。 */
    private static final class CameraLifecycle implements LifecycleOwner {
        private final LifecycleRegistry registry = new LifecycleRegistry(this);

        @NonNull
        @Override
        public Lifecycle getLifecycle() {
            return registry;
        }

        void move(Lifecycle.Event event) {
            if (registry.getCurrentState() == Lifecycle.State.DESTROYED) return;
            registry.handleLifecycleEvent(event);
        }
    }

    public static void start(Activity from, int requestCode) {
        from.startActivityForResult(new Intent(from, ScanActivity.class), requestCode);
    }

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        setContentView(R.layout.activity_scan);
        preview = findViewById(R.id.preview);
        hint = findViewById(R.id.hint);
        paste = findViewById(R.id.paste);
        paste.setOnClickListener(v -> showPasteDialog());
        analysisExecutor = Executors.newSingleThreadExecutor();
        cameraLifecycle.move(Lifecycle.Event.ON_CREATE);

        Map<DecodeHintType, Object> hints = new EnumMap<>(DecodeHintType.class);
        hints.put(DecodeHintType.POSSIBLE_FORMATS, Collections.singletonList(BarcodeFormat.QR_CODE));
        hints.put(DecodeHintType.TRY_HARDER, Boolean.TRUE);
        zxing.setHints(hints);

        if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA)
                != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[]{Manifest.permission.CAMERA}, 7);
        } else {
            startCamera();
        }
    }

    private void startCamera() {
        final ListenableFuture<ProcessCameraProvider> future =
                ProcessCameraProvider.getInstance(this);
        future.addListener(() -> {
            try {
                cameraProvider = future.get();
                bindUseCases();
            } catch (Exception e) {
                Log.e(TAG, "camera provider failed", e);
                toast("相机启动失败：" + e.getMessage());
            }
        }, ContextCompat.getMainExecutor(this));
    }

    private void bindUseCases() {
        if (cameraProvider == null) return;
        cameraProvider.unbindAll();

        Preview previewUseCase = new Preview.Builder().build();
        previewUseCase.setSurfaceProvider(preview.getSurfaceProvider());

        ImageAnalysis analysis = new ImageAnalysis.Builder()
                .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                .setOutputImageFormat(ImageAnalysis.OUTPUT_IMAGE_FORMAT_YUV_420_888)
                .build();
        analysis.setAnalyzer(analysisExecutor, this::analyze);

        try {
            cameraProvider.bindToLifecycle(cameraLifecycle,
                    CameraSelector.DEFAULT_BACK_CAMERA, previewUseCase, analysis);
            hint.setText("把电脑上的二维码放进取景框…");
            Log.i(TAG, "camera bound, hasCamera=" + previewUseCase.getResolutionInfo());
        } catch (Exception e) {
            Log.e(TAG, "bind failed", e);
            hint.setText("无法打开相机：" + e.getMessage());
            toast("无法打开后置相机：" + e.getMessage());
        }
    }

    private void analyze(@NonNull ImageProxy image) {
        if (decoding || done) {
            image.close();
            return;
        }
        decoding = true;
        try {
            byte[] data = toLuma(image);
            if (data == null) return;

            int w = image.getWidth();
            int h = image.getHeight();

            // ImageAnalysis 默认给的是传感器方向的原始帧（通常是横躺的），
            // 必须按 rotationDegrees 转正，否则 ZXing 看到的是躺倒的二维码。
            int degrees = image.getImageInfo().getRotationDegrees();
            if (frameCount++ % 30 == 0) {
                Log.i(TAG, "frame " + frameCount + " " + w + "x" + h + " rot=" + degrees);
            }
            if (degrees == 90 || degrees == 270) {
                data = rotateLuma(data, w, h, degrees);
                int tmp = w;
                w = h;
                h = tmp;
            } else if (degrees == 180) {
                data = rotateLuma(data, w, h, 180);
            }

            if (!tryDecode(data, w, h)) {
                // 兜底：万一方向判断有偏差，再试一次转 90°
                byte[] alt = rotateLuma(data, w, h, 90);
                tryDecode(alt, h, w);
            }
        } finally {
            decoding = false;
            image.close();
        }
    }

    private boolean tryDecode(byte[] luma, int w, int h) {
        PlanarYUVLuminanceSource src =
                new PlanarYUVLuminanceSource(luma, w, h, 0, 0, w, h, false);
        try {
            Result result = zxing.decodeWithState(new BinaryBitmap(new HybridBinarizer(src)));
            if (result != null) {
                Log.i(TAG, "decoded: " + result.getText());
                handle(result.getText());
                return true;
            }
        } catch (Exception ignored) {
            // 这一帧没识别到，继续下一帧
        } finally {
            zxing.reset();
        }
        return false;
    }

    /** 按 90/180/270 度顺时针旋转灰度图。 */
    private byte[] rotateLuma(byte[] src, int w, int h, int degrees) {
        byte[] out;
        if (degrees == 90) {
            out = new byte[src.length];
            for (int y = 0; y < w; y++) {
                for (int x = 0; x < h; x++) {
                    out[y * h + x] = src[(h - 1 - x) * w + y];
                }
            }
            return out;
        }
        if (degrees == 270) {
            out = new byte[src.length];
            for (int y = 0; y < w; y++) {
                for (int x = 0; x < h; x++) {
                    out[y * h + x] = src[x * w + (w - 1 - y)];
                }
            }
            return out;
        }
        if (degrees == 180) {
            out = new byte[src.length];
            for (int i = 0; i < src.length; i++) out[i] = src[src.length - 1 - i];
            return out;
        }
        return src;
    }

    /** 把 ImageProxy 的 Y 平面拷成紧凑数组（处理 rowStride 填充）。 */
    private byte[] toLuma(ImageProxy image) {
        if (image.getPlanes().length == 0) return null;
        java.nio.ByteBuffer buffer = image.getPlanes()[0].getBuffer();
        int rowStride = image.getPlanes()[0].getRowStride();
        int pixelStride = image.getPlanes()[0].getPixelStride();
        int w = image.getWidth();
        int h = image.getHeight();
        byte[] out = new byte[w * h];

        if (pixelStride == 1 && rowStride == w) {
            buffer.get(out, 0, Math.min(out.length, buffer.remaining()));
            return out;
        }

        byte[] row = new byte[rowStride];
        for (int y = 0; y < h; y++) {
            int len = Math.min(rowStride, buffer.remaining());
            if (len <= 0) break;
            buffer.get(row, 0, len);
            for (int x = 0; x < w; x++) {
                int idx = x * pixelStride;
                if (idx >= len) break;
                out[y * w + x] = row[idx];
            }
        }
        return out;
    }

    /** 扫码结果：既支持旧的 JSON 码，也支持现在的 http://host:port/pair 链接。 */
    private void handle(String raw) {
        if (done) return;
        final String payload = raw.trim();

        // 直接嵌在二维码里的配对信息（v2 局域网 / v3 跨网络 / v4 两者都有）
        if (payload.startsWith("{")) {
            try {
                applyPairingInfo(new JSONObject(payload));
            } catch (Exception ignored) {
                Log.d(TAG, "ignored QR: " + payload);
            }
            return;
        }

        // 新格式：落地页链接，向电脑换回配对信息
        java.net.URL url;
        try {
            url = new java.net.URL(payload);
        } catch (Exception e) {
            Log.d(TAG, "ignored QR: " + payload);
            return;
        }
        String scheme = url.getProtocol();
        if (!"http".equals(scheme) && !"https".equals(scheme)) {
            Log.d(TAG, "ignored QR: " + payload);
            return;
        }
        final String host = url.getHost();
        final int port = url.getPort() > 0 ? url.getPort() : 8765;
        if (host == null || host.isEmpty()) return;

        // 新二维码把 token（以及开启跨网时的 tc）直接放在 URL 里，
        // 手机不在局域网也能靠扫码完成配对，不需要再访问电脑。
        String token = queryParam(url, "token");
        if (!token.isEmpty()) {
            try {
                JSONObject o = new JSONObject();
                o.put("token", token);
                o.put("host", host);
                int p = parsePort(queryParam(url, "port"), port);
                o.put("port", p);
                o.put("remotePort", p);
                String tc = queryParam(url, "tc");
                if (!tc.isEmpty()) o.put("tc", tc);
                String name = queryParam(url, "name");
                if (!name.isEmpty()) o.put("name", name);
                applyPairingInfo(o);
                return;
            } catch (Exception e) {
                Log.d(TAG, "embedded pairing failed: " + e.getMessage());
            }
        }

        done = true;
        hint.post(() -> hint.setText("已识别，正在连接电脑…"));
        new Thread(() -> fetchPairInfo(host, port)).start();
    }

    private static String queryParam(java.net.URL url, String key) {
        String query = url.getQuery();
        if (query == null || query.isEmpty()) return "";
        for (String part : query.split("&")) {
            int eq = part.indexOf('=');
            if (eq <= 0) continue;
            try {
                String k = java.net.URLDecoder.decode(part.substring(0, eq), "UTF-8");
                if (!key.equals(k)) continue;
                return java.net.URLDecoder.decode(part.substring(eq + 1), "UTF-8");
            } catch (Exception ignored) {
            }
        }
        return "";
    }

    private static int parsePort(String value, int fallback) {
        try {
            int p = Integer.parseInt(value);
            return p > 0 ? p : fallback;
        } catch (Exception e) {
            return fallback;
        }
    }

    /** 从 /api/pair 取回配对信息；局域网和跨网络一次拿全。 */
    private void fetchPairInfo(String host, int port) {
        java.net.HttpURLConnection c = null;
        try {
            java.net.URL u = new java.net.URL("http://" + host + ":" + port + "/api/pair");
            c = (java.net.HttpURLConnection) u.openConnection(java.net.Proxy.NO_PROXY);
            c.setConnectTimeout(6000);
            c.setReadTimeout(6000);
            int code = c.getResponseCode();
            if (code != 200) throw new java.io.IOException("HTTP " + code);
            java.io.ByteArrayOutputStream bos = new java.io.ByteArrayOutputStream();
            try (java.io.InputStream in = c.getInputStream()) {
                byte[] buf = new byte[4096];
                int n;
                while ((n = in.read(buf)) > 0) bos.write(buf, 0, n);
            }
            JSONObject o = new JSONObject(new String(bos.toByteArray(), "UTF-8"));
            if (o.optString("host", "").isEmpty()) o.put("host", host);
            if (o.optInt("port", 0) <= 0) o.put("port", port);
            applyPairingInfo(o);
        } catch (Exception e) {
            Log.w(TAG, "pair info failed: " + e.getMessage());
            done = false;
            runOnUiThread(() -> {
                hint.setText("连不上电脑，请确认窗口打开；也可以改用「粘贴配对链接」");
                toast("配对失败：" + e.getMessage());
            });
        } finally {
            if (c != null) c.disconnect();
        }
    }

    /**
     * v4 信息同时带局域网 host/port 和跨网络 tc；之后由 SyncClient
     * 自动选择直连还是隧道，用户不需要再选模式。
     */
    private void applyPairingInfo(JSONObject o) throws JSONException {
        String token = o.optString("token", "");
        String tunnel = o.optString("tc", "");
        String host = o.optString("host", "");
        int port = o.optInt("port", 0);
        int remotePort = o.optInt("remotePort", port > 0 ? port : 8765);
        if (port <= 0) port = remotePort;
        String name = o.optString("name", "电脑");

        if (token.isEmpty() || (host.isEmpty() && tunnel.isEmpty())) {
            throw new JSONException("incomplete pairing");
        }
        String hintText = "配对成功，正在读取文件夹…";
        if (!tunnel.isEmpty() && !TailcatTunnel.isSupported()) {
            // 32 位安装包没有 tailcat：有局域网地址就退回局域网，否则失败。
            if (host.isEmpty()) throw new JSONException("remote unsupported");
            tunnel = "";
        } else if (!tunnel.isEmpty()) {
            hintText = "配对成功，自动选择直连或跨网络…";
        }

        Config.applyPairing(this, host, port, token, tunnel, remotePort, name);
        SyncClient.resetTransport();
        done = true;
        final String doneHint = hintText;
        runOnUiThread(() -> {
            hint.setText(doneHint);
            setResult(RESULT_OK, new Intent());
            finish();
        });
    }

    /** 拿不到二维码时的兜底：粘贴配对链接或旧版配对 JSON。 */
    private void showPasteDialog() {
        final EditText input = new EditText(this);
        input.setHint("粘贴 http://…/pair?… 链接，或旧版配对信息");
        input.setTextSize(12);
        input.setMinLines(3);
        input.setGravity(Gravity.TOP | Gravity.START);
        int pad = Math.round(20 * getResources().getDisplayMetrics().density);
        FrameLayout box = new FrameLayout(this);
        box.setPadding(pad, pad / 2, pad, 0);
        box.addView(input, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        new AlertDialog.Builder(this)
                .setTitle("粘贴配对链接")
                .setView(box)
                .setNegativeButton("取消", null)
                .setPositiveButton("连接", (dialog, which) -> {
                    try {
                        String text = input.getText().toString().trim();
                        if (text.startsWith("{")) {
                            applyPairingInfo(new JSONObject(text));
                        } else {
                            done = false;
                            handle(text);
                        }
                    } catch (Exception e) {
                        toast("无法识别这段配对信息");
                    }
                })
                .show();
    }

    @Override
    public void onRequestPermissionsResult(int code, String[] p, int[] res) {
        if (code == 7 && res.length > 0 && res[0] == PackageManager.PERMISSION_GRANTED) {
            startCamera();
        } else if (code == 7) {
            toast("需要相机权限才能扫码");
            finish();
        }
    }

    @Override
    protected void onStart() {
        super.onStart();
        cameraLifecycle.move(Lifecycle.Event.ON_START);
    }

    @Override
    protected void onResume() {
        super.onResume();
        cameraLifecycle.move(Lifecycle.Event.ON_RESUME);
        if (cameraProvider == null
                && ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA)
                == PackageManager.PERMISSION_GRANTED) {
            startCamera();
        }
    }

    @Override
    protected void onPause() {
        cameraLifecycle.move(Lifecycle.Event.ON_PAUSE);
        super.onPause();
    }

    @Override
    protected void onStop() {
        cameraLifecycle.move(Lifecycle.Event.ON_STOP);
        super.onStop();
    }

    @Override
    protected void onDestroy() {
        if (cameraProvider != null) cameraProvider.unbindAll();
        cameraLifecycle.move(Lifecycle.Event.ON_DESTROY);
        analysisExecutor.shutdown();
        super.onDestroy();
    }

    private void toast(String s) {
        Log.w(TAG, s);
        runOnUiThread(() -> Toast.makeText(this, s, Toast.LENGTH_SHORT).show());
    }
}
