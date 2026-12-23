# ChatCinema 2.0.0-b22 (Full-Stack Autonomous Apple TV App)

**ChatCinema** 是一个面向 Apple TV（tvOS 17+）的原生 **SwiftUI + SceneKit 4K 实时态势地球 & 私人影院** 全栈项目，内置零依赖 Python 3.9+ 本地自治边缘采集服务，无需 Docker、Redis、Chromium 或付费 API Key，局域网开箱即用。

**ChatCinema** is a native **tvOS (SwiftUI + SceneKit) 4K World Pulse Globe, Folklore/UFO Atlas & Private Cinema** full-stack project paired with a zero-dependency pure-stdlib Python 3.9+ autonomous collector server — no Docker, Redis, Chromium, or paid API keys required.

## 4K 渲染预览 / Mac Catalyst previews

### 1. 🌍 全球实时战情（Global War Room · 10-Foot 3-Column Bento）
![Global War Room 4K](docs/screenshots/war_room_4k.jpg)

### 2. 👻 怪谈与异象地图（Mystery & UFO Atlas · Curated Dossiers First）
![Mystery & UFO Atlas 4K](docs/screenshots/mystery_atlas_4k.jpg)

### 3. ⏳ 历史同日（Multimodal History Today · Bronze Astrolabe Globe）
![Multimodal History Today 4K](docs/screenshots/history_today_4k.jpg)

## 2.0.0-b22 核心升级 / What's New in b22

- **卷宗阅读**：740pt 阅读卡保留 25pt 正文与 32–34pt 双行标题。有图时首屏约六行，无图时正文自动扩展。焦点与翻页操作沿用上版。
- **历史落点**：依次查找事件标题、主词条和摘要。标题中的乌克兰不会因摘要提及俄罗斯而被重新定位。旧缓存按新规则刷新。

- **客厅 3 米视距 10-Foot 大字号重排**：顶栏重构为简洁双行（`23pt Bold` 频道切换 / `21pt Bold` 筛选胶囊），右栏拓宽至 `740pt`（全球战情左栏 `520pt` / 右栏 `500pt`），标题 `32–34pt Bold`、正文 `25pt`（`lineSpacing(5)`）、目录行 `23pt`、底栏 `21pt`。
- **根治 tvOS Siri Remote 焦点死锁**：引入显式 `@FocusState` 拓扑、`.focusSection()` 分区、`▼ 下方向键` 越过 3D 地球直达右侧目录/新闻列表、地球右下角 `🎯 选入目录 →` 桥接胶囊、`ScrollViewReader` 居中跟随，以及高对比纯白光标高亮（`4pt` 主题描边 + `8pt` 左侧指示条）清晰区分遥控器光标与当前已选中项。
- **怪谈卷宗置顶去噪 & 地理词典长词优先**：精选 91 篇图文卷宗在默认/区域筛选下置顶展示（仅「🛸 实时 UFO/天象」将 LIVE 流置顶），移除冗余直采声明与黄色免责框；`geolocate_text` 升级为关键词长度降序优先 + 英文词边界匹配（精准区分 `罗马尼亚`/`罗马`、`印度尼西亚`/`印度`、`元大都`/`大都市`）。

## 核心架构 / Architecture

```
chatcinema/
├── NativeClient/                # tvOS SwiftUI + SceneKit 4K client & SwiftPM core tests
│   ├── WorldPulseCore.swift     # Models, great-circle math, UTC solar terminator, NativeAppConfig
│   ├── WorldPulseView.swift     # 3-channel 10-foot Bento UI, @FocusState routing & matte .lambert 4K Earth
│   ├── NativeApp.swift          # Home hub, Infuse x-callback-url handoff & settings
│   ├── NativeClientController.swift
│   └── Resources/               # Pre-baked 4096x2048 night diffuse, specular & city lights maps
├── Server/                      # Zero-dependency Python 3.9+ autonomous edge backend
│   ├── home_world_collector.py  # News RSS, Sina+Binance markets, USGS quakes, NASA fireballs, NOAA Kp, Wikimedia OnThisDay & SSRF-guarded media cache
│   ├── world_pulse_server.py    # Multi-threaded HTTP server (ETag/304, gzip, HEAD, Range 206 media proxy)
│   ├── data/
│   │   ├── world_geography_base.json     # 29 submarine cables, 13 chokepoints, 32 arcs, 57 hubs
│   │   ├── world_history_cities.json     # 260+ historical cities, dynasties & regions
│   │   └── mystery_atlas_dossiers.json   # 91 curated dossiers + 18 geodesic ley lines
│   └── tests/                   # pytest unit & HTTP endpoint tests
├── Config/
│   └── example.config.json      # Copy to Config/local.config.json (gitignored) to customize
├── TopShelf/                    # tvOS Top Shelf extension (static bundled artwork only)
├── docs/screenshots/            # EXIF-free 4K screenshots
└── scripts/                     # 4K Earth texture baker & synthetic fixture generator
```

## 三大实时频道 / Three 4K Channels

1. **🌍 全球实时战情（World Pulse War Room）**：三栏 Bento 布局（左栏 `520pt` 多源中文实时快讯瀑布流 + 中舱零高光 4K 暗夜 3D 战术地球/`32` 飞线/`29` 光缆 + 右栏 `500pt` 焦点详情/`13` 战略海峡咽喉/`12` 全球 24h 强震 + 底栏 `21pt` 全球股指/黄金/原油/BTC 行情带）。
2. **👻 怪谈与异象地图（Mystery & UFO Atlas）**：内置 `91` 篇多段落深度民俗/凶宅/解密卷宗（东南亚 `24`、日韩 `24`、世界各国 `23`、官方解密 `20`）+ 真实地标实景配图 + `18` 条神秘结界线，叠加本地直采 NASA CNEOS 火球空爆、NOAA SWPC 地磁指数（`Kp`）与全球实时 UFO/异闻 RSS。
3. **⏳ 历史同日（History Today · Multimodal Astrolabe）**：青铜星盘零高光 4K 3D 时空地球 + 跨世纪大圆连线（`chrono_arcs`）+ 任意日期漫游（`◀ 前一日 / 今日 / 后一日 ▶`），聚合 Wikimedia 中英文 OnThisDay 真实坐标史事，配套馆藏古画/现场老照片 Ken Burns 慢推镜与精选历史纪实短片（`AVPlayer` 无声循环 + 一键开声）以及本地 `500 MiB` LRU SSRF 白名单媒体缓存代理（`GET`/`HEAD` `/api/v2/media-proxy`，支持 `Range 206`）。

## 配置说明 / Configuration

复制模板并按需填写局域网地址或代理：

```bash
cp Config/example.config.json Config/local.config.json
```

支持优先级覆盖 / Resolution precedence:
- **Server (`Server/world_pulse_server.py`)**: `CHATCINEMA_CONFIG` / `CINEMA_LOCAL_PROXY` / `CHATCINEMA_BIND_HOST` / `CHATCINEMA_BIND_PORT` env vars → `Config/local.config.json` → `Config/example.config.json`.
- **tvOS Client (`NativeAppConfig`)**: `CHATCINEMA_EDGE_URL` / `CHATCINEMA_TARGET_CHAT` env vars → `Info.plist` keys (`ChatCinemaDefaultEdgeURL`, `ChatCinemaTargetChat`, optionally injected at build time via `CHATCINEMA_LOCAL_CONFIG`) → bundled `config.json` → defaults.

## 快速启动与测试 / Run & Test

```bash
# 1. Start standalone autonomous backend (default 127.0.0.1:18880)
python3 Server/world_pulse_server.py --host 127.0.0.1 --port 18880

# 2. Verify endpoints
curl -s http://127.0.0.1:18880/api/v2/status
curl -s http://127.0.0.1:18880/api/v2/world-pulse | head -c 300
curl -s http://127.0.0.1:18880/api/v2/mystery-atlas | head -c 300
curl -s "http://127.0.0.1:18880/api/v2/history-today?month=12&day=22" | head -c 300

# 3. Backend unit & HTTP tests
python3 -m pytest -q Server/tests

# 4. Swift core unit tests (macOS / Linux Swift 5.9+)
swift test --package-path NativeClient
```

## 安全约定 / Security Notes

- 严禁提交任何 `.ipa`、`.p12`、`.mobileprovision`、`.env`、私钥、Apple TeamID/UDID 或私人 `Config/local.config.json`。
- Top Shelf 扩展仅使用静态打包图片，不共享网络会话、缓存或凭据。
