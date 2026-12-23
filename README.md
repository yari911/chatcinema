# ChatCinema

![tvOS 17+](https://img.shields.io/badge/tvOS-17%2B%20%2F%2026%2B-222222) ![SwiftUI and SceneKit](https://img.shields.io/badge/SwiftUI%20%2B%20SceneKit-Native%204K-315170) ![Python standard library](https://img.shields.io/badge/Python%20stdlib-Zero%20Docker-285D54) ![Version](https://img.shields.io/badge/Version-2.0.0--b22-765337)

**把客厅的 Apple TV 变成一颗可以翻阅的地球。** 从今天的快讯，转到一座城市的传说，再回到历史上的同一天。

[English overview](#english-overview) · [快速启动 / Quick start](#quick-start)

![三个频道的夜间地球、脉冲航线与青铜星盘 / A rotating globe across three channels](docs/screenshots/earth_motion_preview.gif)

<sub>动画由 b22 界面渲染帧与地球纹理合成，飞线为示意。下方是 Mac Catalyst 上以同版 SwiftUI 和 SceneKit 渲染的 4K 预览，点击查看原图。<br>Motion study composited from b22 frames and globe textures. Select a Mac Catalyst render below for the full 3840 × 2160 image.</sub>

## 🌍 全球战情 · Global War Room

[![左侧中文快讯，中间暗夜地球，右侧海峡与地震 / News, globe and chokepoints](docs/screenshots/war_room_4k.jpg)](docs/screenshots/war_room_4k.jpg)

**从一条新闻找到它发生的地方。** 左栏按地缘、财经、科技筛选中文快讯，选中后地球转向对应坐标。右栏把战略海峡和 USGS 强震放在同一视野，底部保留市场行情。

这一帧收录 52 条快讯。地图覆盖 13 处海峡咽喉、29 条海底主干光缆和 32 条跨洋弧线，行情带可展示 11 项大宗商品与指数。哑光夜景保留城市灯光，避免镜面高光盖过地名。实时数量随上游更新。

## 👻 怪谈与异象 · Folklore & UAP Atlas

[![曼谷地标、六行怪谈正文和卷宗目录 / Bangkok landmark and the six-line reader](docs/screenshots/mystery_atlas_4k.jpg)](docs/screenshots/mystery_atlas_4k.jpg)

**从曼谷一座未完工的高楼读起。** 91 篇精选卷宗优先展示，配有维基地标实景与 18 条主题连线。另设实时异象筛选，汇集 NASA CNEOS 火球和 NOAA 地磁 Kp 数据。民间故事与观测记录分开展示，地图连线仅用于叙事。

## ⏳ 历史同日 · Multimodal On-This-Day

[![青铜星盘与罗马尼亚革命档案影像 / Bronze globe and archival footage](docs/screenshots/history_today_4k.jpg)](docs/screenshots/history_today_4k.jpg)

**选择 12 月 22 日，沿时空弧线回看 1989 年。** 中英文 Wikimedia 史事按日汇集，支持前后逐日漫游。匹配到公有领域档案片时在卡片内循环播放，照片使用 Ken Burns 缓慢推移，无媒体时正文上移。

地名词典含 250 多个历史地名与别称。b22 先看标题主语，再看标题、主词条与摘要，同一层优先长词。标题指向乌克兰时，摘要里的圣彼得堡不会抢走落点。国家级匹配可用首都作代表点，坐标不一定是事件的精确现场。

## 从沙发读到屏幕 · 10-foot design

| 设计 | b22 的取舍 |
| --- | --- |
| 三米阅读 | 740pt 卡片，32–34pt 双行标题，25pt 正文。172pt 媒体框下留出 206pt 阅读区，图示首屏可读六行。 |
| 遥控器 | 从顶部按下方向键，借助 `@FocusState` 与 `.focusSection()` 跨过地球，直达目录。下翻、上翻和卷首保留独立焦点。 |
| 本地渲染 | SwiftUI 排版，SceneKit 绘制 3D 地球。电视接收数据与媒体，不需要浏览器画面串流。 |

## 家庭自主架构 · Home-autonomous architecture

```text
RSS · USGS · CNEOS · NOAA · Wikimedia
                  ↓
       Python stdlib collector
       snapshots + media cache
                  ↓  HTTP /api/v2
        SwiftUI  +  SceneKit
          reader     globe
```

在家庭局域网内运行一个 Python 标准库采集服务即可。无需 Docker、Redis 或无头浏览器。默认每 720 秒刷新，外部媒体按来源白名单及地址规则检查，默认 LRU 配额 500 MiB。视频转码按需使用 FFmpeg。项目提供的空闲参考值约 0% CPU、38 MiB 内存，实际用量随平台与媒体处理变化。

<a id="english-overview"></a>
## English overview

ChatCinema is a native Apple TV app for exploring the world from the sofa. Use the remote to follow a headline, read a local legend or travel through a calendar of historical events.

* **Global War Room** pairs a multilingual news feed presented in Chinese with a matte night globe, USGS earthquakes and a market ticker. The example shows 52 stories. Its geographic layers cover 13 chokepoints, 29 submarine cables and 32 ocean arcs, alongside 11 market instruments.
* **Folklore & UAP Atlas** puts 91 curated dossiers and landmark photographs first. Eighteen illustrative lines trace the folklore layer. NASA CNEOS fireballs and NOAA Kp readings appear separately from legends.
* **On-This-Day** combines bilingual Wikimedia entries, selected public-domain film loops and slow pans across stills. Navigate by date. The geocoder checks the headline subject before the extract, using over 250 place names and aliases. Country pins are approximate.

**Built for a remote, not a mouse.** Press Down from the header to reach the list without stepping through the 3D scene. The 740pt reader fits a two-line heading and about six lines of 25pt text beneath a 172pt media window. Missing media gives the space back to the story.

The collector runs on a local host without containers, Redis or a headless browser. It serves snapshots and validated media through a 500 MiB LRU cache. SwiftUI and SceneKit render on the client. FFmpeg is optional for transcoding.

<a id="quick-start"></a>
## 五分钟启动后端 · Quick start

**1 · 本机试跑 / Start locally**
在仓库根目录使用 Python 3.10+。首次采集需要联网，完整原生构建另计时间。
Run from the repository root. Allow time for the first feed refresh and a separate native build.

```bash
cp -n Config/example.config.json Config/local.config.json
python3 Server/world_pulse_server.py --host 127.0.0.1 --port 18880
```

**2 · 另一终端验收 / Check from another terminal**

```bash
curl -fsS http://127.0.0.1:18880/api/v2/status
curl -fsS 'http://127.0.0.1:18880/api/v2/history-today?month=12&day=22'
```

[示例配置 / Example settings](Config/example.config.json) · `server.bind_host`、`bind_port` 和 `refresh_interval_sec` 控制监听与刷新。真机使用时，将服务绑定到受信局域网接口，并将客户端 `edge_base_url` 指向电视可访问的主机名。不要公开暴露服务。

For a physical TV, restart the collector bound to a trusted LAN interface. Point the client at that host using `CHATCINEMA_EDGE_URL` in the Xcode scheme. Loopback on the TV refers to the TV itself. Keep local settings and credentials out of Git.

**3 · 构建 tvOS / Build the public client**

在 Mac 上准备完整 Xcode、tvOS SDK 与模拟器运行时、CMake、gperf 和 GNU coreutils。以下公开版脚本先构建 TDLib，再生成可打开的工程并做无签名 Release 构建。
The public build helpers stage the Swift sources, resources and TDLib. Run them in a fresh checkout with the above tools installed.

```bash
bash NativeClient/Build/build-native-tvos.sh
bash NativeClient/Build/build-oss-app.sh
open NativeClient/Build/native-work/native-app/ChatCinema.xcodeproj
```

选择 ChatCinema scheme，为主程序及 Top Shelf 分别设置自己的签名团队与唯一标识，选择已配对的 Apple TV，按 **Run**。
Select the ChatCinema scheme, configure signing and unique bundle identifiers for both targets, select your paired Apple TV and choose **Run**.

**4 · 回归 / Tests**

```bash
python3 -m pytest -q Server/tests
swift test --package-path NativeClient
```

Top Shelf 使用通用地球图。请勿提交个人图片、凭据、会话、签名材料或安装包。
The public Top Shelf uses generic Earth artwork. Do not commit private photos, credentials, sessions, signing material or application packages.
