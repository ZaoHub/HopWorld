# HopWorld Plugin SDK

这个独立的 SwiftPM 包供各个 HopWorld 插件使用。它导出 `HopWorldPluginSDK`，包含 manifest、权限、IPC 消息和插件服务接口。每个业务插件保有自己的源码、版本、发行仓库和安装记录。

本地开发可以把 SwiftPM 依赖指向本目录。发布 SDK 时，以此目录为 SDK 仓库根目录创建 SemVer 标签。插件发行流水线应固定 SDK 标签或使用已锁定提交的本地检出。SDK 版本、IPC 协议版本、Host 版本和各插件版本独立管理。

Host 的插件目录只接受随主程序分发的条目。每个目录条目声明该插件的 ID、发行仓库、权限上限、原生 UI 路由和签名信任配置。

## 跃界 3.0.0 接入

在主应用的 `HopWorldPluginCatalog` 声明受信任的插件 ID、发布者、仓库、签名密钥、可用的原生路由和权限上限。维护 `project.yml` 以及对应的 Info.plist。已接入的插件可在这个边界内独立升级。

| 字段 | 作用 |
| --- | --- |
| requiredCapabilities | 主应用必须在插件签名清单与服务握手中看到的能力 |
| hostCapabilities | 允许当前插件使用的专用宿主适配能力 |
| requiredManifestPermissions | 安装包必须声明的权限，不等同于授予权限 |
| defaultPermissions | 由主应用预设且不能撤销的基础授权，必须同时被清单和目录允许 |
| managedPermissions | 由专用原生控件管理的授权，安装页不勾选，升级时保留原值 |
| requiresAllPermissions | 启用前要求用户同意全部权限，不能与前两项混用 |

服务使用 `requiredHostCapabilities` 声明必需的宿主能力，并写入签名清单。可选能力通过 `negotiate(_:)` 中的 `hostCapabilities` 判断。宿主默认提供 `config.revision.v1`、`policy.evaluate.v1` 和 `ui.panels.v1`。新能力不能绕过签名验证、权限检查或进程隔离。

### 无专用页面的插件

在目录和清单的 uiRoutes 中添加 `plugin.settings`，声明 `ui.register` 权限和 `ui.panels.v1` 能力。若此页面为必需功能，还需在清单和服务中要求 `ui.settings.v1`。用户启用插件并授权后，插件中心按顺序呈现控件。选项和标题只作为文本，不能下发命令、网页或脚本。

```swift
let controls = [
    PluginPanelDescriptor(id: "sync", kind: "toggle", title: "自动刷新"),
    PluginPanelDescriptor(id: "unit", kind: "choice", title: "容量单位", options: ["MB", "GB"]),
    PluginPanelDescriptor(id: "name", kind: "text", title: "名称"),
    PluginPanelDescriptor(id: "state", kind: "status", title: "状态")
]
let values = [
    PluginPanelDescriptor.capability: String(decoding: try JSONEncoder().encode(controls), as: UTF8.self),
    "settings.sync": "true", "settings.unit": "MB", "settings.name": "示例", "settings.state": "已连接"
]
```

服务仅接收改动的 `settings.<id>` 字段。一次保存使用同一修订号，状态只读。插件也要自行校验数据并原子保存。宿主拒绝重复 ID、非法选项和过期会话。运行示例位于 `Scripts/Tests/PluginFixture`。

### 连接事件

没有专用适配器的服务可在清单和握手中声明 `connection.events.v1`。授予 `connection.events.read` 后可获取主连接状态、匿名节点 ID 和路由范围。仅在连接就绪且另有 `network.egress.read` 授权时发送主出口观测。独立线路样本与本机应用路径不随通用事件发送。每个进程单独排队，重复更新只保留最新状态。插件应在收到撤权请求后立即清除相应状态。

### 回归

主应用仓库中的 `Scripts/Tests/test_plugins.sh` 构建测试夹具并运行集成测试。测试覆盖权限变化、更新、回滚、崩溃隔离、面板字段、过期修订号及签名包校验。
