# ChatCinema

![tvOS 17+](https://img.shields.io/badge/tvOS-17%2B%20%2F%2026%2B-222222) ![SwiftUI and SceneKit](https://img.shields.io/badge/SwiftUI%20%2B%20SceneKit-Native%204K-315170) ![Python standard library](https://img.shields.io/badge/Python%20stdlib-Zero%20Docker-285D54) ![Version](https://img.shields.io/badge/Version-2.0.0--b23-765337) ![License](https://img.shields.io/badge/License-MIT-4B5563)

**把客厅的 Apple TV 变成一颗可以翻阅的地球。**  
**Turn your living-room Apple TV into a native 4K atlas you navigate with the remote.**

[English Overview](#english-overview) · [1080p 演示视频 / Video](#walkthrough-video) · [快速启动 / Quick Start](#quick-start)

![ChatCinema 4K Bento Showcase](assets/bento-4k-showcase.png)

<p align="center">
  <picture>
    <source type="image/webp" srcset="assets/world-pulse-globe-demo.webp" />
    <img src="assets/world-pulse-globe-demo.gif" alt="Rotating 4K night-lights globe cycling across Global War Room, Folklore Atlas, and On This Day" width="760" />
  </picture>
</p>

<sub>动态预览由地球夜景贴图与大圆航线合成示意；上方 Bento 为 Mac Catalyst 同版 SwiftUI + SceneKit 4K 渲染实图。<br>Motion study composited from the bundled night-lights Earth texture and illustrative great-circle arcs. Bento tiles show real 3840 × 2160 Mac Catalyst renders.</sub>

<a id="walkthrough-video"></a>
## 1080p 完整演示视频 · Walkthrough Video

[![Play ChatCinema v2.0.0-b23 1080p Walkthrough MP4](assets/video-poster-1080p.png)](https://github.com/yari911/chatcinema/releases/download/v2.0.0-b23/chatcinema-v2-walkthrough.mp4)

点击海报播放或下载 Release 视频：[`chatcinema-v2-walkthrough.mp4` (`v2.0.0-b23`, 1080p H.264, `faststart`)](https://github.com/yari911/chatcinema/releases/download/v2.0.0-b23/chatcinema-v2-walkthrough.mp4)。

<details>
<summary>可选：如何在 GitHub README 中启用内联播放器（user-attachments）</summary>

GitHub 会自动将拖拽上传到 README 网页编辑器的 MP4 转换为内联 `<video>` 播放器（`https://github.com/user-attachments/assets/...`），同时避免将大体积 `.mp4` 提交进 Git 历史。  
打开仓库 `README.md` 网页编辑页，将 Release 中的 `chatcinema-v2-walkthrough.mp4` 直接拖入上方视频段落即可替换为原生内联播放器。

</details>

## 家庭自主架构 · Home-Autonomous Architecture

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/edge-appletv-flow-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="assets/edge-appletv-flow-light.svg" />
    <img alt="ChatCinema zero-Docker Python stdlib collector to native Apple TV 4K data flow" src="assets/edge-appletv-flow-dark.svg" width="100%" />
  </picture>
</p>

在家庭局域网内运行单个 Python 标准库采集服务即可（无需 Docker、Redis 或无头浏览器）。默认每 `720s` 刷新，外部媒体严格遵循域名白名单与 `500 MiB` 磁盘 LRU 配额，历史短片按需调用 FFmpeg 转码。客户端与边缘服务之间仅通过局域网主机名（如 `cinema-edge.local:18880`）通信。

## 三大原生频道 · Three Native Channels

| 频道 / Channel | 实图 / 4K Preview | 核心能力 / Highlights |
| --- | --- | --- |
| **🌍 全球战情**<br>Global War Room | [war_room_4k.jpg](docs/screenshots/war_room_4k.jpg) | 52 条中文快讯分栏筛选、13 处战略海峡咽喉、29 条海底主干光缆、32 条跨洋大圆航线、USGS 实时强震与底部 11 项行情带。 |
| **👻 怪谈与异象**<br>Folklore & UAP Atlas | [mystery_atlas_4k.jpg](docs/screenshots/mystery_atlas_4k.jpg) | 91 篇精选地标卷宗优先展示，配维基实景图与 18 条主题连线；独立实时筛选汇集 NASA CNEOS 火球与 NOAA 地磁 Kp 遥测。 |
| **⏳ 历史同日**<br>On This Day | [history_today_4k.jpg](docs/screenshots/history_today_4k.jpg) | 中英文 Wikimedia 史事按日漫游、公有领域档案片循环播放与老照片 Ken Burns 推镜；250+ 历史地名词典优先匹配标题主语与长词。 |

## 从沙发读到屏幕 · 10-Foot Design

| 维度 | `v2.0.0-b23` 设计取舍 |
| --- | --- |
| 三米视距阅读 | 740pt 卡片，32–34pt 双行标题，25pt 正文。172pt 媒体窗下保留 206pt 阅读区，无媒体时自动将空间还给正文。 |
| 遥控器焦点直达 | 顶栏按向下方向键借助 `@FocusState` 与 `.focusSection()` 跳过 3D 地球直接落入目录列表；翻页与卷首均有独立焦点。 |
| 本地原生渲染 | SwiftUI 排版 + SceneKit 哑光夜景地球，仅接收轻量化 JSON 与缓存媒体，无需浏览器画面串流。 |
| 公开净室基线 | 默认使用通用 `EarthTopShelf` 资产与脱敏 `cinema-edge.local:18880` 配置，不包含私人签名脚本或个人照片。 |

<a id="english-overview"></a>
## English Overview

ChatCinema is a native Apple TV app for exploring current events, folklore, and history on a single 4K globe.

- **Global War Room** pairs translated Chinese headlines with a matte night globe, USGS earthquakes, submarine cables, strategic chokepoints, and a market ticker.
- **Folklore & UAP Atlas** keeps 91 curated dossiers and landmark photographs separate from live NASA CNEOS fireballs and NOAA geomagnetic Kp readings.
- **On This Day** blends bilingual Wikimedia entries, public-domain archival clips, and Ken Burns pans across historic stills with a 250+ place-name geocoder.
- **Zero-Docker Edge Collector**: a single Python stdlib service refreshes snapshots on a timer and serves validated media through a `500 MiB` LRU cache.

<a id="quick-start"></a>
## 五分钟启动 · Quick Start

### 1 · 启动本地采集服务 / Run the Collector

```bash
cp -n Config/example.config.json Config/local.config.json
python3 Server/world_pulse_server.py --host 127.0.0.1 --port 18880
```

在另一终端核验：

```bash
curl -fsS http://127.0.0.1:18880/api/v2/status
curl -fsS 'http://127.0.0.1:18880/api/v2/history-today?month=12&day=22'
```

真机部署时绑定到受信局域网接口，并在 Xcode Scheme 中配置 `CHATCINEMA_EDGE_URL`（如 `http://cinema-edge.local:18880`），切勿暴露公网。

### 2 · 构建公开版 tvOS 客户端 / Build the tvOS App

在装有完整 Xcode、tvOS SDK、CMake、gperf 与 GNU coreutils 的 Mac 上执行：

```bash
bash NativeClient/Build/build-native-tvos.sh
bash NativeClient/Build/build-oss-app.sh
open NativeClient/Build/native-work/native-app/ChatCinema.xcodeproj
```

为主程序与 Top Shelf Extension 分别配置你的签名团队与唯一 Bundle ID，选择已配对 Apple TV 并点击 **Run**。

### 3 · 运行测试 / Tests

```bash
python3 -m pytest -q Server/tests NativeClient/Build/test_universal.py
swift test --package-path NativeClient
```

## License

MIT License — Copyright (c) 2026 Jin Chen (`yari911`). Top Shelf uses generic Earth artwork; never commit private photos, credentials, signing assets, or IPA packages.
