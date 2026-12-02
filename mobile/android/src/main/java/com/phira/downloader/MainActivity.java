package com.phira.downloader;

import android.annotation.SuppressLint;
import android.app.Activity;
import android.content.ContentResolver;
import android.content.ContentValues;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.Insets;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.provider.MediaStore;
import android.util.Log;
import android.view.Window;
import android.view.WindowInsets;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.FrameLayout;
import android.widget.Toast;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLDecoder;

public class MainActivity extends Activity {
    static {
        System.loadLibrary("phira_downloader");
    }

    private static native int nativeStartServer(
            String dataDir,
            String caBundlePath,
            int port,
            int workers,
            int chunks
    );

    private WebView webView;

    @SuppressLint("SetJavaScriptEnabled")
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        Window win = getWindow();
        win.setStatusBarColor(Color.parseColor("#0B0F17"));
        win.setNavigationBarColor(Color.parseColor("#0B0F17"));

        File dataDir = new File(getFilesDir(), "phira-data");
        if (!dataDir.exists()) {
            //noinspection ResultOfMethodCallIgnored
            dataDir.mkdirs();
        }
        String caPath = ensureCaBundle();
        int port = nativeStartServer(dataDir.getAbsolutePath(), caPath, 18080, 4, 4);
        Log.i("PhiraDownloader", "Zig backend started on port " + port);

        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.parseColor("#0B0F17"));

        webView = new WebView(this);
        webView.setBackgroundColor(Color.parseColor("#0B0F17"));
        root.addView(webView, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
        ));

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            root.setOnApplyWindowInsetsListener((v, insets) -> {
                Insets bars = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                v.setPadding(bars.left, bars.top, bars.right, bars.bottom);
                return insets;
            });
        }
        setContentView(root);

        WebSettings ws = webView.getSettings();
        ws.setJavaScriptEnabled(true);
        ws.setDomStorageEnabled(true);
        ws.setMediaPlaybackRequiresUserGesture(false);
        ws.setMixedContentMode(WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE);

        webView.setWebChromeClient(new WebChromeClient());
        webView.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                Uri uri = request.getUrl();
                String host = uri.getHost();
                if (host != null && !host.equals("127.0.0.1") && !host.equals("localhost")) {
                    startActivity(new Intent(Intent.ACTION_VIEW, uri));
                    return true;
                }
                return false;
            }
        });

        webView.setDownloadListener((url, userAgent, contentDisposition, mimeType, contentLength) ->
                downloadToPublicFolder(url, contentDisposition, mimeType));

        if (port > 0) {
            webView.loadUrl("http://127.0.0.1:" + port + "/");
        } else {
            webView.loadData(
                    "<html><body style='background:#0b0f17;color:#f87171;padding:24px'><h2>Zig 后端启动失败 (" + port + ")</h2></body></html>",
                    "text/html",
                    "utf-8"
            );
        }
    }

    private String ensureCaBundle() {
        File out = new File(getFilesDir(), "cacert.pem");
        if (out.exists() && out.length() > 1024) {
            return out.getAbsolutePath();
        }
        try (InputStream in = getAssets().open("cacert.pem");
             OutputStream os = new FileOutputStream(out)) {
            byte[] buf = new byte[16384];
            int n;
            while ((n = in.read(buf)) > 0) {
                os.write(buf, 0, n);
            }
            return out.getAbsolutePath();
        } catch (IOException ignored) {
            return null;
        }
    }

    private void downloadToPublicFolder(String fileUrl, String contentDisposition, String mimeType) {
        final String fileName = extractFileName(fileUrl, contentDisposition);
        runOnUiThread(() -> Toast.makeText(this, "正在导出: " + fileName, Toast.LENGTH_SHORT).show());

        new Thread(() -> {
            HttpURLConnection conn = null;
            try {
                conn = (HttpURLConnection) new URL(fileUrl).openConnection();
                conn.setConnectTimeout(10000);
                conn.setReadTimeout(60000);
                conn.connect();

                String mime = (mimeType != null && !mimeType.isEmpty()) ? mimeType : "application/octet-stream";
                try (InputStream in = conn.getInputStream()) {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        ContentValues cv = new ContentValues();
                        cv.put(MediaStore.Downloads.DISPLAY_NAME, fileName);
                        cv.put(MediaStore.Downloads.MIME_TYPE, mime);
                        cv.put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/PhiraDownloader");
                        ContentResolver resolver = getContentResolver();
                        Uri uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, cv);
                        if (uri == null) throw new IOException("MediaStore insert failed");
                        try (OutputStream out = resolver.openOutputStream(uri)) {
                            if (out == null) throw new IOException("openOutputStream failed");
                            copyStream(in, out);
                        }
                    } else {
                        File dlDir = new File(
                                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
                                "PhiraDownloader"
                        );
                        if (!dlDir.exists()) {
                            //noinspection ResultOfMethodCallIgnored
                            dlDir.mkdirs();
                        }
                        File dest = new File(dlDir, fileName);
                        try (OutputStream out = new FileOutputStream(dest)) {
                            copyStream(in, out);
                        }
                    }
                }
                runOnUiThread(() -> Toast.makeText(
                        this,
                        "已保存到 Download/PhiraDownloader/" + fileName,
                        Toast.LENGTH_LONG
                ).show());
            } catch (Exception e) {
                runOnUiThread(() -> Toast.makeText(
                        this,
                        "导出失败: " + e.getMessage(),
                        Toast.LENGTH_LONG
                ).show());
            } finally {
                if (conn != null) conn.disconnect();
            }
        }).start();
    }

    private static void copyStream(InputStream in, OutputStream out) throws IOException {
        byte[] buf = new byte[32768];
        int n;
        while ((n = in.read(buf)) > 0) {
            out.write(buf, 0, n);
        }
    }

    private static String extractFileName(String url, String contentDisposition) {
        if (contentDisposition != null) {
            int idx = contentDisposition.indexOf("filename*=UTF-8''");
            if (idx >= 0) {
                String raw = contentDisposition.substring(idx + 17).trim();
                int semi = raw.indexOf(';');
                if (semi >= 0) raw = raw.substring(0, semi);
                try {
                    return URLDecoder.decode(raw, "UTF-8");
                } catch (Exception ignored) {}
            }
        }
        String path = Uri.parse(url).getLastPathSegment();
        return (path != null && !path.isEmpty()) ? path : "phira-download.pez";
    }

    @Override
    public void onBackPressed() {
        if (webView != null && webView.canGoBack()) {
            webView.goBack();
        } else {
            super.onBackPressed();
        }
    }
}
