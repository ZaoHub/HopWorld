# 在 Mac 上单独保护 Claude 桌面版

专用代理、出口核对、打开应用和系统断线保护由 HopWorld 主程序负责。保护默认关闭，无需安装虚拟定位插件。请先确认 Claude 桌面版的标识为 `com.anthropic.claudefordesktop`。独立启动的 Claude Code、网页和系统默认浏览器各自使用自己的网络设置。

## 首次使用

1. 完全退出 Claude。在「系统设置 → 隐私与安全性 → 定位服务」中关闭 Claude 的权限。按需要关闭「本地网络」权限，局域网集成可能受影响。启动弹窗提供设置入口，跃界不会代改授权。
2. 在「路由 → 规则代理 → 按应用代理」添加 Claude.app，保存并选择应用代理模式。只想让 Claude 走节点时，名单只保留 Claude。
3. 连接节点后，在「按应用代理」的 Claude 卡片点「启动设置…」，核对节点出口，打开「Claude 专用代理」。主程序会保存这项设置。
4. 如使用带签名扩展的构建，还可以勾选「启用系统断线保护」。提交时按提示批准 macOS 的系统扩展和网络过滤请求。启用后，即使跃界退出，系统过滤配置也会保留。普通构建没有这项能力。
5. 点「应用并打开 Claude」。变更专用代理时会重连分应用节点，等新出口确认后再自动打开。只想应用网络设置时点「仅应用保护设置」。提交前点「取消」会丢弃草稿。提交后停止打开应用不会撤销已生效的网络设置。

## 可选的地区设置

如需跟随节点地区，在「插件 → 虚拟定位」选中 Claude，开启「跟随这些应用的节点出口」。也可以从插件里的应用卡片进入同一个主程序弹窗。只有启用跟随的应用才会显示「虚拟定位插件 · 本次启动」。关闭或卸载插件不会关闭 Claude 专用代理，也不会取消系统过滤。

批量启动也会先显示弹窗，每个应用可以独立选择时区和语言。专用代理只对 Claude 生效，批量启动时会先核对它的出口。地区选项只针对本次启动，更换地区后请在启动弹窗中重新打开应用。从 Dock 启动不会获得本次的代理参数和地区变量。

当出口观测过期、节点发生切换、专用代理没有响应或两次出口 IP 不一致时，跃界会取消专用启动。多出口或双栈节点可能引起这种情况。已经选择系统过滤后，扩展和系统配置还需要同时可确认。关闭保护前请退出 Claude，在启动设置中关闭「Claude 专用代理」并确认。从名单移除 Claude 后，可以在按应用代理页的「管理 Claude 网络保护…」中关闭残留设置。移除当前专用代理需重新应用分应用连接。

「路由 → 隐私保护 → 系统 UDP 断线保护」与 Claude 专用代理共用系统过滤扩展。关闭专用代理只移除对应的 Claude 规则，单独添加的 UDP 规则仍然有效。要取消 UDP 拦截，请在「系统 UDP 断线保护」中找到对应路径并点「移除系统规则」。最后一条规则移除后系统过滤配置会停用，扩展本体仍保留。

## 哪些信息受到保护

| 范围 | 行为与限制 |
| --- | --- |
| 专用代理 | sing-box 只在 `127.0.0.1` 监听。专用入口仅将 TCP 目标端口 443 交给节点，拒绝私网 IP、localhost、.local 和 .home.arpa 等目标。域名最终在远端解析时，无法保证结果属于公网。此端口没有客户端认证，其他本机程序也可能使用它。请勿在不可信的共享 Mac 上依赖这个端口作为安全边界。 |
| 分应用 TUN | 专用代理会接管系统共享 DNS，节点域名保留引导解析。额外拒绝可匹配 Claude 包内进程进入 TUN 的非 DNS UDP。DNS 接管也会影响其他应用。TUN 停止时专用入口随之消失，绕过代理的库、已建立的连接、独立进程及重连间隙仍有直连风险。 |
| 系统过滤扩展 | 对系统交给过滤器的新出站套接字检查实际与负责进程的审计令牌、用户、包路径以及最多 12 层同用户父进程。命中时仅放行到专用端口的本机 TCP。未能归属的连接继续放行，系统服务代发、丢失父进程关系、未交给过滤器的流量和本机端口被其他进程占用均有限制。系统显示已启用只代表配置状态。 |
| 地区与硬件 | 传入时区、语言、代理环境变量和 Chromium 启动参数。应用可能忽略部分参数。启动设置不会改动 Core Location、隐藏物理接口或屏蔽应用读取本机地址。单独开启[Mac 定位](macos-plugin-architecture.md#mac-定位)会尝试将系统定位设为主节点出口。禁止定位后应用可能得不到坐标。网页的坐标模拟只适用于插件明确支持的浏览器会话。 |

## 构建系统过滤扩展

日常构建仍使用 `HopWorld.xcodeproj`。需要系统过滤时，在项目根目录运行以下命令生成单独工程。

```sh
xcodegen generate --spec project.privacy.yml
```

为开发签名准备 `Configs/Signing.local.xcconfig`。若已有本地配置，请合并并保留原有值。以下占位符需要替换为有权限的团队和唯一前缀。

```xcconfig
HOPWORLD_DEVELOPMENT_TEAM = YOURTEAMID
HOPWORLD_BUNDLE_PREFIX = com.example.hopworld
HOPWORLD_CODE_SIGN_STYLE = Automatic
HOPWORLD_CODE_SIGN_IDENTITY = Apple Development
HOPWORLD_CODE_SIGNING_REQUIRED = YES
HOPWORLD_SYSTEM_VPN = NO
```

在 `HopWorldPrivacy.xcodeproj` 选择 HopWorld 方案，确认主程序有 System Extension 安装权限，主程序与扩展均有 Network Extensions 的 Content Filter 权限和匹配的描述文件。扩展的 Mach 服务名须以其 App Group 为前缀。此工程使用分应用 TUN，不启用额外的系统 VPN 权限。分发时按签名方式调整权限，Developer ID 构建将 `HOPWORLD_FILTER_CAPABILITY` 设为 `content-filter-provider-systemextension`，核对最终签名、描述文件并完成公证。将签名的应用放入「应用程序」后再请求启用。可参阅 [Apple 部署说明](https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment)、[网络扩展权限](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.networking.networkextension)和 [Apple 对 Mach 服务与 App Group 的说明](https://developer.apple.com/forums/thread/776759)。

## 验证范围

在 HopWorld 测试方案中配置 `HOPWORLD_TEST_SING_BOX` 为本地 sing-box 路径，`HOPWORLD_TEST_XRAY` 为测试用的 xray 路径。运行 ClaudePrivacyTests、ApplicationProxyTests、ApplicationProxyModePolicyTests 和 LocationRouteTests。回环测试用带密码的本机 SOCKS 服务模拟节点，验证专用入口、路由、拒绝规则和停止后的请求。不会启动 Claude 或接管真实网卡。

签名版本仍需实机验收。在可控网络中分别测试新启动、断开、重连、退出跃界及停用过滤，核对 Claude 主进程、Helper 和包外子进程的 IPv4、IPv6、UDP、DNS 与局域网流量。同时确认未选应用的连接不被误拦。若存在无法归属的直连，或无法确认扩展已运行，请勿将其视作完整隔离。
