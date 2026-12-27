# 跃界 macOS 更新日志

[下载跃界](https://zaohub.github.io/HopWorld/#download) · [安装与使用](README.md) · [全部发布记录](https://github.com/ZaoHub/HopWorld/releases)

## [3.0.0](https://github.com/ZaoHub/HopWorld/releases/tag/v3.0.0) · 2026-12-28

### 每个应用可以使用自己的节点

- 在「路由 → 规则代理 → 按应用代理」启用「仅指定应用（TUN）」，为每个应用选择跟随主节点、固定节点或独立优选。独立优选按该应用的测试结果排名，可限定地区。
- 在「测试中心 → 应用连通」复测当前线路，查看候选排名和结果有效期。窗口底栏分别展示各应用的出口、延迟和已观察到的流量。只有探测通过且观察到应用流量后，状态才会变绿。
- 保存时若提示「仅切换此应用」，其他应用可继续使用原线路。切换接管方式时需要重连 TUN，已有连接可能中断。
- 应用卡片新增启动设置。可以核对 Claude 桌面版专用代理的出口，并在启用定位跟随后为支持的应用传入时区和语言。

### 插件中心

- 在侧栏「插件」查看更新说明、按权限安装、启用、停用和卸载。主程序检查清单签名、文件摘要、架构及所需能力。插件单独发布。
- [HopWorld-Location 2.0.0](https://github.com/ZaoHub/HopWorld-Location/releases/tag/v2.0.0) 支持主节点、独立应用线路和指定坐标。可分别核对系统位置、浏览器回执与出口地区。Mac 定位影响整台 Mac，需要单独确认和管理员授权。
- [HopWorld-Exchange 0.2.0](https://github.com/ZaoHub/HopWorld-Exchange/releases/tag/v0.2.0) 提供报价、余额与短期节点租约检查。需自行配置服务并登录。启用插件不会自动兑换，临时节点不写入订阅。

### 连接、检测与用量

- 改进订阅更新后的节点匹配、网络切换与睡眠唤醒后的线路复验。连接恢复后重新观察应用流量。
- 增加 WebRTC 线路检查与可选的 Chrome 扩展。限制非代理 UDP 可能影响语音或视频通话，可在扩展里恢复原设置。
- 修正 Codex 空闲期间的五小时额度分期，按本机历史展示模型与 Token 统计。调整 Codex、Cursor 和 Claude 用量读取与刷新。
- 插件优先通过 GitHub API 下载发行附件，遇到限流等情况时尝试公开下载地址。

### 升级前请留意

- 支持 macOS 13 及以上。DMG 按 Apple Silicon 和 Intel 分发，采用 ad-hoc 签名，未做 Apple 公证。上游内核按需安装。
- 从旧版定位插件升级时，请先恢复原系统定位，再更新主程序和插件。首次启用 2.0.0 时重新选择跟随应用和浏览器坐标。若显示「需要恢复」，请先完成恢复。
- 公开版支持系统代理和 TUN。系统 VPN、系统过滤扩展需要另外配置签名和权限。Safari 扩展还受签名、浏览器和网站授权限制。请分别验证应用出口和实际定位。

## [2.1.0](https://github.com/ZaoHub/HopWorld/releases/tag/v2.1.0) · 2026-11-28

增加订阅流量、配额提醒和应用归属统计。支持与 HopWorld-Router 配对并同步策略。Hysteria2 增加 salamander 混淆与端口跳跃。国家页可批量选择和删除节点。

## [2.0.1](https://github.com/ZaoHub/HopWorld/releases/tag/v2.0.1) · 2026-11-18

增加菜单栏软路由连接与断开操作，协调定时测试和订阅更新，修正图标及侧边栏显示。

## [2.0.0](https://github.com/ZaoHub/HopWorld/releases/tag/v2.0.0) · 2026-11-12

新增局域网软路由，使用独立的 Xray 提供 HTTP 与 SOCKS5 代理，可按组测试与自动换线。

## 1.x

| 版本 | 日期 | 主要变化 |
| --- | --- | --- |
| [1.0.3](https://github.com/ZaoHub/HopWorld/releases/tag/v1.0.3) | 2026-11-07 | 支持禁用订阅，修复本机测速，更新协议说明 |
| [1.0.2](https://github.com/ZaoHub/HopWorld/releases/tag/v1.0.2) | 2026-11-06 | 改进第三方订阅兼容性，增加测速实验室和重置到期提醒 |
| [1.0.1](https://github.com/ZaoHub/HopWorld/releases/tag/v1.0.1) | 2026-11-01 | 增加 Claude 用量卡片、临时文件清理和自行签名的系统 VPN 入口 |
| [1.0.0](https://github.com/ZaoHub/HopWorld/releases/tag/v1.0.0) | 2026-10-31 | 首次发布 macOS 开源安装包 |
