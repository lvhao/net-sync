package com.lvhao.netsync;

import android.content.Context;
import android.os.Build;
import android.provider.Settings;
import android.util.Log;

import java.io.BufferedReader;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * 跨网络传输：把随 APK 打包的 tailcat 可执行文件作为子进程运行，
 * 在本机回环上开一个转发端口，指向 Mac 的同步端口。
 *
 * tailcat 只用 Tailscale 的开源数据平面（WireGuard + NAT 穿透 + DERP），
 * 不需要 Tailscale 账号，也不改系统路由或 DNS。
 */
public final class TailcatTunnel {

    private static final String TAG = "NetSyncTailcat";
    private static final Pattern FORWARD_LINE =
            Pattern.compile("forwarding\\s+127\\.0\\.0\\.1:(\\d+)");

    private static volatile Context appContext;
    private static volatile Process process;
    private static volatile String runningAddr;
    private static volatile int runningRemotePort;
    private static volatile int localPort;
    private static final ArrayDeque<String> lastLines = new ArrayDeque<>();

    private TailcatTunnel() {}

    public static void init(Context context) {
        if (appContext == null) appContext = context.getApplicationContext();
    }

    /** 当前安装包是否带有 arm64 的 tailcat 组件。 */
    public static boolean isSupported() {
        return binary() != null;
    }

    /** tailcat 正在监听的本地回环端口；未运行时为 0。 */
    public static int localPort() {
        return localPort;
    }

    /**
     * 确保到指定 tailcat 地址的转发进程在运行。
     * 本地端口由 tailcat 自行挑选（映射写成 0:远端端口），避免和残留进程抢端口。
     */
    public static synchronized void ensureRunning(String addr, int remotePort) throws IOException {
        if (addr == null || addr.isEmpty()) return;
        if (remotePort <= 0) remotePort = 8765;
        if (process != null && process.isAlive()
                && addr.equals(runningAddr) && remotePort == runningRemotePort
                && localPort > 0) {
            return;
        }
        stopLocked();
        cleanupOrphans();

        Context ctx = appContext;
        if (ctx == null) throw new IOException("跨网络组件尚未初始化");
        File bin = binary();
        if (bin == null) throw new IOException("此安装包不含跨网络组件（需要 arm64）");

        final CountDownLatch portReady = new CountDownLatch(1);
        ProcessBuilder builder = new ProcessBuilder(
                bin.getAbsolutePath(), "forward", addr, "0:" + remotePort);
        builder.redirectErrorStream(true);
        // Android 的 App 进程没有 HOME；Go 的 os.UserConfigDir 需要它。
        File home = new File(ctx.getFilesDir(), "tailcat-home");
        File config = new File(home, ".config");
        if (!config.isDirectory() && !config.mkdirs()) {
            throw new IOException("无法创建跨网络配置目录");
        }
        builder.environment().put("HOME", home.getAbsolutePath());
        builder.environment().put("XDG_CONFIG_HOME", config.getAbsolutePath());
        builder.environment().put("TMPDIR", ctx.getCacheDir().getAbsolutePath());
        builder.environment().put("TMP", ctx.getCacheDir().getAbsolutePath());
        // 部分网络（公司 Wi-Fi / 模拟器）只允许走系统 HTTP 代理；
        // tailcat 的 DERP 连接支持 HTTPS_PROXY。
        String proxy = null;
        try {
            proxy = Settings.Global.getString(ctx.getContentResolver(), Settings.Global.HTTP_PROXY);
        } catch (Exception ignored) {
        }
        if (proxy != null && !proxy.isEmpty() && !proxy.equals(":0")) {
            if (!proxy.contains("://")) proxy = "http://" + proxy;
            builder.environment().put("HTTPS_PROXY", proxy);
            builder.environment().put("HTTP_PROXY", proxy);
        }
        Process started = builder.start();
        process = started;
        runningAddr = addr;
        runningRemotePort = remotePort;
        localPort = 0;
        synchronized (lastLines) { lastLines.clear(); }

        Thread reader = new Thread(() -> {
            try (BufferedReader in = new BufferedReader(new InputStreamReader(
                    started.getInputStream(), StandardCharsets.UTF_8))) {
                String line;
                while ((line = in.readLine()) != null) {
                    remember(line);
                    Log.i(TAG, redact(line));
                    Matcher m = FORWARD_LINE.matcher(line);
                    if (m.find()) {
                        if (process == started) {
                            localPort = Integer.parseInt(m.group(1));
                        }
                        portReady.countDown();
                    }
                }
            } catch (Exception e) {
                Log.w(TAG, "tailcat reader stopped: " + e.getMessage());
            } finally {
                portReady.countDown();
            }
        }, "tailcat-reader");
        reader.setDaemon(true);
        reader.start();

        try {
            if (!portReady.await(15, TimeUnit.SECONDS)) {
                stopLocked();
                throw new IOException("跨网络组件启动超时");
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            stopLocked();
            throw new IOException("跨网络组件启动被中断");
        }
        if (!started.isAlive() || localPort <= 0) {
            String detail = lastError();
            stopLocked();
            throw new IOException(detail.isEmpty() ? "跨网络组件启动失败" : detail);
        }

        // 端口已经在监听，但隧道握手是懒加载的：发一个不需要令牌的
        // /api/pair 请求，等 Mac 真正回应，顺便把隧道预热。
        long deadline = System.currentTimeMillis() + 5000;
        boolean listening = false;
        while (System.currentTimeMillis() < deadline) {
            try (Socket socket = new Socket()) {
                socket.connect(new InetSocketAddress("127.0.0.1", localPort), 300);
                listening = true;
                break;
            } catch (IOException e) {
                try {
                    Thread.sleep(100);
                } catch (InterruptedException ie) {
                    Thread.currentThread().interrupt();
                    break;
                }
            }
        }
        if (!listening || !probeForward(45000)) {
            stopLocked();
            throw new IOException("跨网络隧道未就绪，请检查网络后重试");
        }
    }

    /** 通过转发端口请求一次 /api/pair，收到任何 HTTP 响应即视为隧道已通。 */
    private static boolean probeForward(int timeoutMs) {
        int port = localPort;
        if (port <= 0) return false;
        try (Socket socket = new Socket()) {
            socket.connect(new InetSocketAddress("127.0.0.1", port), 3000);
            socket.setSoTimeout(timeoutMs);
            OutputStream out = socket.getOutputStream();
            out.write("GET /api/pair HTTP/1.0\r\nHost: netsync\r\n\r\n"
                    .getBytes(StandardCharsets.US_ASCII));
            out.flush();
            InputStream in = socket.getInputStream();
            byte[] buffer = new byte[64];
            return in.read(buffer) > 0;
        } catch (Exception e) {
            return false;
        }
    }

    public static synchronized void stop() {
        stopLocked();
    }

    private static void stopLocked() {
        Process old = process;
        process = null;
        runningAddr = null;
        runningRemotePort = 0;
        localPort = 0;
        if (old == null) return;
        old.destroy();
        try {
            if (!old.waitFor(2, TimeUnit.SECONDS)) old.destroyForcibly();
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            old.destroyForcibly();
        }
    }

    private static File binary() {
        Context ctx = appContext;
        if (ctx == null) return null;
        File file = new File(ctx.getApplicationInfo().nativeLibraryDir, "libtailcat.so");
        if (!file.isFile()) return null;
        if (!file.canExecute()) file.setExecutable(true);
        return file.canExecute() ? file : null;
    }

    /** 应用被强杀后子进程可能残留；只清理自己的、同 UID 的转发进程。 */
    private static void cleanupOrphans() {
        File proc = new File("/proc");
        String[] entries = proc.list();
        if (entries == null) return;
        int self = android.os.Process.myPid();
        for (String entry : entries) {
            if (!entry.matches("\\d+")) continue;
            int pid;
            try {
                pid = Integer.parseInt(entry);
            } catch (NumberFormatException e) {
                continue;
            }
            if (pid == self) continue;
            String cmdline = readCmdline(entry);
            if (cmdline.contains("libtailcat.so") && cmdline.contains("forward")) {
                try {
                    android.os.Process.killProcess(pid);
                } catch (Exception ignored) {
                }
            }
        }
    }

    private static String readCmdline(String pid) {
        File file = new File("/proc/" + pid + "/cmdline");
        try (FileInputStream in = new FileInputStream(file)) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buffer = new byte[512];
            int n;
            while ((n = in.read(buffer)) > 0) out.write(buffer, 0, n);
            return new String(out.toByteArray(), StandardCharsets.UTF_8).replace('\0', ' ');
        } catch (Exception e) {
            return "";
        }
    }

    private static void remember(String line) {
        synchronized (lastLines) {
            lastLines.addLast(line);
            while (lastLines.size() > 8) lastLines.removeFirst();
        }
    }

    private static String lastError() {
        synchronized (lastLines) {
            for (String line : lastLines) {
                String text = redact(line).trim();
                if (text.startsWith("tailcat:") || text.contains("error")
                        || text.contains("failed") || text.contains("listen")) {
                    return text;
                }
            }
            if (!lastLines.isEmpty()) return redact(lastLines.peekLast()).trim();
        }
        return "";
    }

    private static String redact(String text) {
        if (Build.VERSION.SDK_INT >= 24) {
            return text.replaceAll("tc[A-Za-z0-9_-]{16,}", "tc…");
        }
        return text;
    }
}
