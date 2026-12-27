# ChatCinema

![tvOS 17+](https://img.shields.io/badge/tvOS-17%2B_%2F_26%2B-111110?style=flat-square&labelColor=F4F1EA) ![SwiftUI and SceneKit](https://img.shields.io/badge/UI-SWIFTUI_%2B_SCENEKIT_4K-111110?style=flat-square&labelColor=F4F1EA) ![Python standard library](https://img.shields.io/badge/BACKEND-PYTHON_STDLIB-111110?style=flat-square&labelColor=F4F1EA) ![Version](https://img.shields.io/badge/PLATE_I-v2.0.0--b23-111110?style=flat-square&labelColor=F4F1EA) ![License](https://img.shields.io/badge/LICENSE-MIT-111110?style=flat-square&labelColor=F4F1EA)

**把客厅的 Apple TV 变成一颗可以翻阅的地球。**  
**Turn your living-room Apple TV into a native 4K atlas you navigate with the remote.**

[English Overview](#english-overview) · [1080p 演示视频 / Video](#walkthrough-video) · [快速启动 / Quick Start](#quick-start)

![ChatCinema 4K Woodcut Bento Showcase — PLATE I](assets/bento-4k-showcase.png)

![Engraved celestial globe rotating across Global War Room, Folklore Atlas, and On This Day](assets/world-pulse-globe-demo.gif)

<sub>动态预览采用古典星图黑白木刻地球与大圆航线合成（棉宣纸白 <code>#F4F1EA</code> × 松烟重墨 <code>#0E0E0D</code>；WebP 与 SVG 原件保留于 <code>assets/</code>）。</sub>

<a id="walkthrough-video"></a>
## 1080p 完整演示视频 · Walkthrough Video

[![Play ChatCinema v2.0.0-b23 1080p Woodcut Walkthrough MP4](assets/video-poster-1080p.png)](https://github.com/yari911/chatcinema/releases/download/v2.0.0-b23/chatcinema-v2-walkthrough.mp4)

点击海报播放或下载 Release 视频：[`chatcinema-v2-walkthrough.mp4` (`v2.0.0-b23`, 1080p H.264, `faststart`)](https://github.com/yari911/chatcinema/releases/download/v2.0.0-b23/chatcinema-v2-walkthrough.mp4)。

<details>
<summary>可选：如何在 GitHub README 中启用内联播放器（user-attachments）</summary>

打开仓库 `README.md` 网页编辑页，将 Release 中的 `chatcinema-v2-walkthrough.mp4` 直接拖入上方视频段落即可替换为原生内联播放器，无需将大体积 `.mp4` 提交进 Git 历史。

</details>

## 家庭自主架构 · Home-Autonomous Architecture

![ChatCinema woodcut architecture flow — Edge Node to Apple TV 4K](assets/edge-appletv-flow-2x.png)

<sub>无损矢量木刻版（深/浅双主题）：[`assets/edge-appletv-flow-dark.svg`](assets/edge-appletv-flow-dark.svg) · [`assets/edge-appletv-flow-light.svg`](assets/edge-appletv-flow-light.svg)</sub>

在家庭局域网内运行单个 Python 标准库采集服务即可（无需 Docker、Redis 或无头浏览器）。默认每 `720s` 刷新，外部媒体严格遵循域名白名单与 `500 MiB` 磁盘 LRU 配额，历史短片按需调用 FFmpeg 转码。客户端与边缘服务之间仅通过局域网主机名（如 `cinema-edge.local:18880`）通信。

## 三大原生频道 · Three Native Channels

| 频道 / Channel | 4K 木刻展板 / Plate | 核心能力 / Highlights |
| --- | --- | --- |
| **I. 全球战情**<br>Global War Room | [war_room_4k.jpg](docs/screenshots/war_room_4k.jpg) | 52 条中文快讯分栏筛选、13 处战略海峡咽喉、29 条海底主干光缆、32 条跨洋大圆航线、USGS 实时强震与底部 11 项行情带。 |
| **II. 怪谈与异象**<br>Folklore & UAP Atlas | [mystery_atlas_4k.jpg](docs/screenshots/mystery_atlas_4k.jpg) | 91 篇精选地标卷宗优先展示，配维基实景图与 18 条主题连线；独立实时筛选汇集 NASA CNEOS 火球与 NOAA 地磁 Kp 遥测。 |
| **III. 历史同日**<br>On This Day | [history_today_4k.jpg](docs/screenshots/history_today_4k.jpg) | 中英文 Wikimedia 史事按日漫游、公有领域档案片循环播放与老照片 Ken Burns 推镜；250+ 历史地名词典优先匹配标题主语与长词。 |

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

```bash
cp -n Config/example.config.json Config/local.config.json
python3 Server/world_pulse_server.py --host 127.0.0.1 --port 18880
```

在另一终端核验：

```bash
curl -fsS http://127.0.0.1:18880/api/v2/status
curl -fsS 'http://127.0.0.1:18880/api/v2/history-today?month=12&day=22'
```

构建公开版 tvOS 客户端与运行回归测试：

```bash
bash NativeClient/Build/build-native-tvos.sh
bash NativeClient/Build/build-oss-app.sh
python3 -m pytest -q Server/tests NativeClient/Build/test_universal.py
swift test --package-path NativeClient
```

## License

MIT License — Copyright (c) 2026 Jin Chen (`yari911`). Top Shelf uses generic Earth artwork; never commit private photos, credentials, signing assets, or IPA packages.
