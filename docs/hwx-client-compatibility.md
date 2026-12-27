# HopWorld-Exchange 兼容性

| 项目 | macOS 3.0.0 |
| --- | --- |
| 插件 | [HopWorld-Exchange 0.2.0](https://github.com/ZaoHub/HopWorld-Exchange/releases/tag/v0.2.0) |
| 系统与架构 | macOS 13 及以上，Apple Silicon 和 Intel 各有独立服务文件 |
| 接口 | 插件 API 1.0，要求服务声明 `exchange.policy.v1` |
| 连接 | 复用跃界已有连接管理器。短期节点失败时不会自动改用普通订阅 |
| 安装 | 侧栏「插件」，安装后手动启用。[操作说明](hwx-client-lifecycle.md) |

0.2.0 的原始发行清单将最低主程序版本和当时最高测试版本均标为 2.1.1。主程序还会检查平台、接口与权限。使用 3.0.0 的测试程序和 0.2.0 正式附件在 Apple Silicon 上复测了清单校验、安装、启动、策略检查和撤权。平台响应使用模拟数据，未验证实际登录、平台兑换或 Intel 实机运行。

[集成与测试说明](hwx-client-integration-audit.md)
