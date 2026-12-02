# phira-downloader

轻量级、精简结构的 **Phira 谱面多线程下载器**。采用纯 **Zig 0.16** 后端（零外部依赖）+ 内嵌单文件 Web UI，支持桌面端（Linux / macOS / Windows）以及移动端（**iOS `.ipa`** / **Android `.apk`**）。

## 功能特性

- **纯 Zig 后端 & 精简结构**：零第三方依赖，内嵌静态前端，桌面端单文件开箱即用，移动端通过极简 WebView + Zig 原生库（Static `.a` / JNI `.so`）驱动
- **两级多线程下载**：
  - 任务级并发下载池（可配 1–16 个并发下载任务）
  - 单文件 HTTP Range 多线程分片下载（自动解析 Phira CDN 303 重定向，可配 1–16 分片线程，带实时速度/进度、断点重试与取消）
- **账号登录与自动续期**：支持 Phira 邮箱密码登录 / Token 登录、本地会话持久化（`session.json`）及 HTTP 401 自动 Refresh Token
- **分区与多维筛选**：
  - 榜单分类：`全部` / `上架 (Ranked)` / `特殊 (Special)` / `未上架 (Unstable)` / `热门 (Popular)`
  - 谱面分区：`常规 (regular)` / `整活 (troll)` / `纯配置 (plain)` / `观赏 (visual)`
  - 支持关键词搜索、`#ID` 直达、标签包含/排除、评分范围、排序、审核状态与上传者筛选
- **谱面详情页**：高清曲绘、内置音频预览播放、谱师/曲师/画师信息、简介、上传者信息及 Top 15 排行榜（普通 / 课题 Std 切换）
- **下载后打包与清理 (ZIP / 自动删除)**：内置零依赖 ZIP 打包器，支持将选中或全部已下载谱面打包为：
  - **PEZ 合集包**（`.pez` + `manifest.json`）
  - **Phira 批量导出兼容包**（`.zip` + `export.json`）
  - 支持**导出/下载后自动删除本地副本**、**打包完成后自动删除源谱面**以及**批量删除已下载谱面**
- **移动端支持**：
  - **iOS (`.ipa`)**：ARM64 原生 Zig 静态库（strip 瘦身）+ `WKWebView` + 系统分享/文件 App 共享（支持 TrollStore / AltStore / SideStore / Sideloadly 侧载）
  - **Android (`.apk`)**：`arm64-v8a` / `armeabi-v7a` / `x86_64` 三架构 Zig JNI 动态库（`ReleaseSmall` + `strip` 默认瘦身、16KB 页对齐、ARMv9 MTE 兼容）+ 原生 `WebView` + 自动导出至 `Download/PhiraDownloader/`

## 目录结构

```text
phira-downloader/
├── .github/workflows/ci.yml   # 测试、桌面 5 平台 + Android APK + iOS IPA 构建与 Release CI/CD
├── build.zig                  # Zig 构建（CLI、单测、lib-ios、lib-android）
├── build.zig.zon              # 包清单（无外部依赖）
├── src/
│   ├── main.zig               # CLI 入口
│   ├── server.zig             # 多线程 HTTP/1.1 服务与 REST API 路由
│   ├── ffi.zig                # iOS / Android C ABI 入口与 Android DNS 适配
│   ├── phira.zig              # Phira API 客户端（登录/续期/分区/详情/排行榜/CDN）
│   ├── downloader.zig         # 并发下载线程池 + Range 分片多线程下载器
│   ├── store.zig              # 会话与本地谱面索引持久化
│   ├── zip.zig                # 零依赖标准 ZIP 打包器（CRC-32 + Store）
│   └── web/
│       └── index.html         # 单文件内嵌 Web UI
├── mobile/
│   ├── ios/                   # 极简 Swift UIKit + WKWebView 壳
│   └── android/               # 极简 Android WebView + JNI 壳
├── LICENSE
└── README.md
```

## 快速开始

### 从源码构建（需要 Zig 0.16.0）

```bash
zig build -Doptimize=ReleaseSafe
./zig-out/bin/phira-downloader
```

启动后浏览器访问：`http://127.0.0.1:8080`

### 命令行参数

```text
--host <ip>          监听地址（默认 127.0.0.1）
-p, --port <port>    监听端口（默认 8080）
-d, --dir <path>     数据与谱面保存目录（默认 data）
--ca-bundle <pem>    自定义 CA 证书路径（可选）
-w, --workers <n>    并发谱面下载数 1-16（默认 4）
-c, --chunks <n>     单文件分片下载线程数 1-16（默认 4）
-v, --version        查看版本
-h, --help           查看帮助
```

### 运行单元测试

```bash
zig build test
```

## License

[MIT](LICENSE)
