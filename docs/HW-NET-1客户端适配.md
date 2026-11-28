# HopWorld 的 HW-NET-1 客户端适配

本阶段接入 HopWorld-Router 的设备配对、策略同步和服务端出口探测。入口在 macOS「应用设置 → HopWorld-Router」及 iOS「设置 → HopWorld-Router」。

## 连接与代码路径

- macOS 的本地连接继续由 `AppState` 和 `ConnectionManager` 管理。系统代理、macOS Packet Tunnel 与特权 TUN 仍使用原有路径。现有网络健康中心包含「节点、应用、记录、评分」四页。本次在「节点」和「记录」页新增 Router 策略、探测与同步记录。
- iOS 的首页连接按钮继续通过 `IOSLibrary` 和 `IOSTunnelController` 操作既有 Packet Tunnel。Router 控制面跟随应用前台生命周期运行。
- `HopWorldShared/RouterIntegration` 负责控制面。设置页调用 `RouterIntegration`，再由 `RouterAPIClient` 经 HTTPS 访问设备 API。设备密钥、令牌、授权来源、最后两个策略快照和 ETag 保存在系统钥匙串中。客户端核对设备归属、授权模式、有效期和修订号。较旧或内容变更的同版本策略会被拒绝。

## 接口

客户端使用 `/api/v1/net` 前缀访问 `POST /devices/enroll`、`GET /devices/me`、`GET /regions`、`GET /egress-pools`、`GET /policies/active`、`PUT /devices/me/selection`、`POST /devices/me/heartbeat`、`POST /diagnostics/egress` 及 `DELETE /devices/{id}`。配对上送用户输入的一次性码、设备名称、Curve25519 公钥和能力声明。探测要求正常 TLS 验证，以及未认证的设备 API 返回规范的 `UNAUTHORIZED`。首次同步时检查 `schema_version`。

生效策略和错误包采用双端规范给定的 JSON。附件只列出了其他接口的用途，当前以 `device_id`、`access_token`、`expires_at`、`allowed_modes` 作为配对响应字段，并以 `regions`、`egress_pools` 为列表封装。地区选择的响应预期返回新修订策略和 ETag。配对、列表、心跳及探测的具体载荷应在服务端实现后进行双端合同验证。当前规范未定义刷新令牌接口，令牌到期后需要重新配对。

安全字段按已知契约解析。客户端不会将 Router 管理员凭据或系统 Cookie 发送到设备 API，也不会跟随重定向。自签名部署需先在系统中显式信任经核对的证书或 CA。

## 平台与真实流量验收

macOS 默认构建使用临时签名，缺少数据保护钥匙串授权时使用系统登录钥匙串。现有 Mac Packet Tunnel 建立系统 HTTP 代理，特权 TUN 由监督器回收路由。现有 WireGuard 出站配置位于代理核心内，无法安装 Router 授予的主机隧道地址并持续执行断线阻断。

iOS 的 Libbox 配置使用本地 TUN 地址，原有节点配置通过 App Group 传给扩展。后续 Router VPN 需要扩展通过具有相应签名授权的钥匙串读取私钥、独立处理策略到期和撤销，并复用唯一的 Packet Tunnel。任意第三方应用的 per-app VPN 需要设备管理能力。参见[Apple 的 VPN 路由说明](https://developer.apple.com/documentation/networkextension/routing-your-vpn-network-traffic)。

此次界面将已同步策略、Router 的服务端探测和客户端实测出口分别呈现。真实的 WireGuard 租约、实际连通、DNS 与 IPv4/IPv6 防漏、断线阻断和回滚须在具备设备 API、已授权出口及有效 VPN 签名的测试环境中验收。

## 验证与回滚

macOS 的 10 项合同和策略缓存测试已通过。593 项完整回归中 583 项通过、9 项跳过，1 项节点筛选计数失败。该用例在修改前的 `e505b56` 同样失败。

iPhone 16 Pro 的 iOS 18.5 模拟器通过本地 HTTPS 测试服务验证了证书信任、配对、钥匙串恢复、ETag 304、地区选择、探测地区不符提醒和设备注销。测试服务只提供控制面响应。共享 Router 源码通过 iOS 13 目标类型检查。Xcode 27.1 的整包设备架构构建临时使用 iOS 15.0 及关闭签名，工程的 iOS 13.0 设置仍可供支持该版本的工具链使用。

```sh
xcodebuild -project HopWorld.xcodeproj -scheme HopWorld -destination 'platform=macOS' \
  -only-testing:HopWorldTests/RouterContractTests -only-testing:HopWorldTests/RouterPolicyStoreTests test
xcodebuild -project HopWorld.xcodeproj -scheme HopWorldIOS -destination 'generic/platform=iOS Simulator' build
```

需要停用时，在该入口注销设备。Router 暂时离线时可以移除本机配对，再由 Router 管理员撤销服务端授权。源码回滚可用 `git restore -p` 仅选择 Router 相关改动，再移除新的 `HopWorldShared/RouterIntegration` 与 Router 测试文件。有本地开发改动时保留其他差异。
