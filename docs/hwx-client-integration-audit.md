# HopWorld-Exchange 的 macOS 集成与测试

## 主程序和独立服务

- 主程序在 [project.yml](../project.yml) 中声明目录、仓库、权限与能力，通过 [PluginRelease.swift](../HopWorld/Services/Plugins/PluginRelease.swift) 校验签名和附件。插件 ID 为 `org.hopworld.exchange`。
- [ExchangeController.swift](../HopWorldShared/Exchange/ExchangeController.swift) 管理本机账户、报价和租约状态。[ExchangeHostAdapter.swift](../HopWorld/Services/Exchange/ExchangeHostAdapter.swift) 将临时节点交给跃界的连接管理器。
- [独立服务](../PluginPackages/HopWorld-Exchange/README.md) 检查期限、库存、余额和用量。平台请求与节点连接由主程序执行。停止插件或撤销权限后，旧会话的响应不能恢复连接。
- [权限与隐私](hwx-client-privacy.md) 说明了临时节点、凭据和用户数据的处理方式。

## 复测

运行 `bash Scripts/Tests/test_plugins.sh` 可以构建临时签名包并执行插件测试。若要复测正式包，请将同一版本的全部发行附件放在独立目录，将 `HOPWORLD_EXCHANGE_FIXTURE` 指向该目录，使用主程序内置的发行公钥，运行 [ExchangeClientTests](../HopWorldTests/ExchangeClientTests.swift) 中的 `testSignedExchangeReleaseAcrossPluginBoundary`。

测试覆盖授权不完整时拒绝安装、安装后停用、手动启用、过期和额度耗尽、报价与撤权。平台、凭据存储和连接请求使用测试替身。正式服务的登录、钥匙串授权和租约结算仍需在相应环境验证。
