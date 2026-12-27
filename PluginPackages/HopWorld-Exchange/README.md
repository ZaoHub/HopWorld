# HopWorld-Exchange for macOS

[发行仓库](https://github.com/ZaoHub/HopWorld-Exchange/releases)只分发客户端插件。平台、身份服务和 Router 不随插件安装。iOS 继续使用签入应用的适配器。

## 使用

在包含 Exchange 目录项与发行公钥的 HopWorld 客户端中，打开「插件」，检查更新并选择 HopWorld-Exchange。逐项同意权限后安装，手动启用，再点击「打开 Exchange」。在插件内配置平台和身份服务地址。安装、启用和恢复都不会发起兑换。

旧版账户配置和本机凭据可继续使用。旧版的启用标记不会使独立插件自动安装或运行。停用会断开 Exchange 连接并尝试关闭远端租约。撤权会阻止新的平台请求并断开本机连接，远端租约可能仍存在。卸载清除本机插件状态和凭据，保留平台账户及余额。

## 运行边界

- 主程序只从固定 GitHub 仓库检查版本，通过发行公钥验证清单并核对附件摘要。启用需要完整授权、进程握手和对应能力。
- 独立服务使用 App Sandbox，通过继承的套接字接收单次询价、兑换和租约检查。输入限于期限、库存、报价状态、余额、额度与时间等判定所需字段。决策不会写入配置或快照。
- 主程序绘制原生界面，保管钥匙串凭据，执行 HTTPS 请求和网络连接。插件拿不到访问令牌、节点密码、平台 URL 或连接控制句柄。主程序在服务会话变化后丢弃旧请求的响应。
- 应用启动保护属于主程序。虚拟定位由 HopWorld-Location 独立管理。Exchange 无权读取其他应用的路由和位置。

## 打包与验证

在 HopWorld 仓库根目录执行以下命令。输出目录必须是新目录。

```sh
bash PluginPackages/HopWorld-Exchange/package.sh /tmp/exchange-assets
bash Scripts/Tests/test_plugins.sh
```

脚本为 arm64 和 x86_64 构建服务，嵌入应用标识并签名，然后生成 SBOM、摘要、清单与独立签名。将输出的公钥及其标识加入客户端的 `HOPWORLD_EXCHANGE_SIGNING_KEYS`。测试脚本使用独立测试密钥，不修改客户端的信任配置。

v0.2.0 使用一次性 Ed25519 清单签名和 ad hoc 服务签名，没有 Apple 公证。默认打包会生成新密钥，无法直接替换已发布版本。后续持续更新应通过 `EXCHANGE_SIGNING_KEY_FILE` 提供受保护的 32 字节原始 Ed25519 私钥，先将相应公钥随客户端发布。保留旧公钥以支持已装版本和回滚。配置 Apple 团队校验时，需同时使用对应的 Developer ID 签名和 Apple 公证。

发布前同步服务、清单与嵌入的版本号。在 GitHub Releases 选择与清单版本一致的标签，同时上传 `manifest.json`、`manifest.ed25519`、`licenses.txt`、`sbom.spdx.json`、`service-arm64` 和 `service-x86_64`。插件中心会忽略草稿和预发行版本。
