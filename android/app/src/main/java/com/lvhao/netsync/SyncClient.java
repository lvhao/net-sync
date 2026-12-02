package com.lvhao.netsync;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.BufferedInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.InetSocketAddress;
import java.net.Proxy;
import java.net.Socket;
import java.net.URL;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;

/** 与 Mac 端 NetSync 服务通信。 */
public class SyncClient {

    public static class RemoteFile {
        public String path;
        public long size;
        public long mtime;
        public String hash;
    }

    public static class RemoteFolder {
        public String id;
        public String name;
        public boolean exists;
    }

    private final Config cfg;

    private static volatile String activeMode = "";
    private static volatile String activeTunnel = "";
    private static volatile long activeAt = 0;
    private static final long TRANSPORT_TTL = 30_000;

    public SyncClient(Config cfg) {
        this.cfg = cfg;
    }

    /** 当前是否走跨网络隧道，供界面展示。 */
    public static boolean isRemoteActive() {
        return "remote".equals(activeMode);
    }

    /** 重新配对后清掉传输选择，下一次请求重新判断。 */
    public static void resetTransport() {
        activeMode = "";
        activeTunnel = "";
        activeAt = 0;
    }

    private static void invalidateTransport() {
        activeAt = 0;
    }

    /**
     * 同一套配对信息里可能同时有局域网地址和隧道地址：
     * 先快速探测局域网，不通再拉起 tailcat；结果缓存 30 秒。
     */
    private String chooseBase() throws IOException {
        String tunnel = cfg.tunnel == null ? "" : cfg.tunnel;
        if (tunnel.isEmpty()) {
            activeMode = "lan";
            return cfg.lanBaseUrl();
        }
        long now = System.currentTimeMillis();
        boolean cached = tunnel.equals(activeTunnel) && now - activeAt < TRANSPORT_TTL;
        if (cached && "remote".equals(activeMode)) {
            TailcatTunnel.ensureRunning(tunnel, cfg.port);
            return remoteBase();
        }
        if (!cached || "lan".equals(activeMode)) {
            if (lanReachable()) {
                activeMode = "lan";
                activeTunnel = tunnel;
                activeAt = now;
                return cfg.lanBaseUrl();
            }
        }
        TailcatTunnel.ensureRunning(tunnel, cfg.port);
        activeMode = "remote";
        activeTunnel = tunnel;
        activeAt = now;
        return remoteBase();
    }

    private String remoteBase() throws IOException {
        int local = TailcatTunnel.localPort();
        if (local <= 0) throw new IOException("跨网络隧道未就绪");
        return "http://127.0.0.1:" + local;
    }

    private boolean lanReachable() {
        if (cfg.host.isEmpty() || cfg.host.equals("127.0.0.1") || cfg.host.equals("::1")) {
            return false;
        }
        try (Socket socket = new Socket()) {
            socket.connect(new InetSocketAddress(cfg.host, cfg.port), 1500);
            return true;
        } catch (IOException e) {
            return false;
        }
    }

    private HttpURLConnection open(String path, String method) throws IOException {
        String base = chooseBase();
        boolean remote = "remote".equals(activeMode);
        URL url = new URL(base + path);
        // 直连 Mac 或本机 tailcat 转发端口，必须绕开系统 HTTP 代理
        // （跨网络时 tailcat 子进程自己会用 HTTPS_PROXY）。
        HttpURLConnection c = (HttpURLConnection) url.openConnection(Proxy.NO_PROXY);
        c.setRequestMethod(method);
        c.setRequestProperty("X-Sync-Token", cfg.token);
        c.setRequestProperty("X-Device-Id", cfg.deviceId);
        c.setRequestProperty("X-Device-Name", cfg.deviceName);
        c.setConnectTimeout(remote ? 20000 : 8000);
        c.setReadTimeout(180000);
        return c;
    }

    private static String enc(String p) throws IOException {
        return URLEncoder.encode(p, "UTF-8").replace("+", "%20");
    }

    private String read(InputStream in) throws IOException {
        ByteArrayOutputStream bos = new ByteArrayOutputStream();
        byte[] buf = new byte[8192];
        int n;
        while ((n = in.read(buf)) > 0) bos.write(buf, 0, n);
        return new String(bos.toByteArray(), StandardCharsets.UTF_8);
    }

    private JSONObject getJson(String path) throws IOException {
        HttpURLConnection c = open(path, "GET");
        try {
            int code = c.getResponseCode();
            if (code == 403) throw new IOException("配对已失效，请重新扫码");
            if (code == 423) throw new IOException("电脑端已暂停这台设备的同步");
            if (code != 200) throw new IOException("HTTP " + code);
            try {
                return new JSONObject(read(c.getInputStream()));
            } catch (JSONException e) {
                throw new IOException("返回格式错误", e);
            }
        } catch (IOException e) {
            invalidateTransport();
            throw e;
        } finally {
            c.disconnect();
        }
    }

    /** 验证连通性，返回 Mac 主机名。 */
    public String ping() throws IOException {
        return getJson("/api/ping").optString("name", "Mac");
    }

    public List<RemoteFolder> folders() throws IOException {
        JSONArray arr;
        try {
            arr = getJson("/api/folders").getJSONArray("folders");
        } catch (JSONException e) {
            throw new IOException("文件夹列表格式错误", e);
        }
        List<RemoteFolder> out = new ArrayList<>();
        try {
            for (int i = 0; i < arr.length(); i++) {
                JSONObject o = arr.getJSONObject(i);
                RemoteFolder f = new RemoteFolder();
                f.id = o.getString("id");
                f.name = o.optString("name", f.id);
                f.exists = o.optBoolean("exists", true);
                out.add(f);
            }
        } catch (JSONException e) {
            throw new IOException("文件夹列表格式错误", e);
        }
        return out;
    }

    public List<RemoteFile> manifest(String folderId) throws IOException {
        JSONArray arr;
        try {
            arr = getJson("/api/manifest?folder=" + enc(folderId)).getJSONArray("files");
        } catch (JSONException e) {
            throw new IOException("清单格式错误", e);
        }
        List<RemoteFile> out = new ArrayList<>();
        try {
            for (int i = 0; i < arr.length(); i++) {
                JSONObject o = arr.getJSONObject(i);
                RemoteFile f = new RemoteFile();
                f.path = o.getString("p");
                f.size = o.getLong("s");
                f.mtime = o.getLong("m");
                f.hash = o.getString("h");
                out.add(f);
            }
        } catch (JSONException e) {
            throw new IOException("清单格式错误", e);
        }
        return out;
    }

    public void download(String folderId, String path, File target) throws IOException {
        HttpURLConnection c = open("/api/file?folder=" + enc(folderId) + "&p=" + enc(path), "GET");
        try {
            int code = c.getResponseCode();
            if (code != 200) throw new IOException("下载失败 HTTP " + code);
            File parent = target.getParentFile();
            if (parent != null && !parent.exists() && !parent.mkdirs()) {
                throw new IOException("无法创建目录 " + parent);
            }
            File tmp = new File(target.getPath() + ".part");
            try (InputStream in = new BufferedInputStream(c.getInputStream());
                 OutputStream out = new FileOutputStream(tmp)) {
                byte[] buf = new byte[65536];
                int n;
                while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            }
            if (target.exists() && !target.delete()) throw new IOException("无法覆盖 " + target);
            if (!tmp.renameTo(target)) throw new IOException("无法写入 " + target);
        } catch (IOException e) {
            invalidateTransport();
            throw e;
        } finally {
            c.disconnect();
        }
    }

    public void upload(String folderId, String path, File source, long mtime) throws IOException {
        HttpURLConnection c = open("/api/file?folder=" + enc(folderId) + "&p=" + enc(path), "PUT");
        c.setDoOutput(true);
        c.setFixedLengthStreamingMode(source.length());
        c.setRequestProperty("Content-Type", "application/octet-stream");
        c.setRequestProperty("X-Mtime", String.valueOf(mtime));
        try {
            try (OutputStream out = c.getOutputStream();
                 InputStream in = new BufferedInputStream(new FileInputStream(source))) {
                byte[] buf = new byte[65536];
                int n;
                while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            }
            int code = c.getResponseCode();
            if (code != 200) throw new IOException("上传失败 HTTP " + code);
        } catch (IOException e) {
            invalidateTransport();
            throw e;
        } finally {
            c.disconnect();
        }
    }

    public void delete(String folderId, String path) throws IOException {
        HttpURLConnection c = open("/api/file?folder=" + enc(folderId) + "&p=" + enc(path), "DELETE");
        try {
            c.getResponseCode();
        } catch (IOException e) {
            invalidateTransport();
            throw e;
        } finally {
            c.disconnect();
        }
    }
}
