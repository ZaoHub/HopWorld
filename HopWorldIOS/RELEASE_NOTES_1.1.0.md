# 跃界 iOS 1.1.0

相对 1.0.1 的更新。最低目标系统仍是 iOS 13.0。主 App 与 VPN 扩展的版本均为 1.1.0（构建号 7）。

2026-11-28 打包的 `HopWorld-iOS-1.1.0-TrollStore.ipa` 已通过真机架构构建、ad-hoc 签名和 IPA 完整性检查。这个安装包尚未在手机上安装验证。

SHA-256：`bd1f8f615ef798b5f975f48b8033154128a0ee67d24df4911eba66938e972ed3`

## 新增

- **订阅流量监控**：按订阅查看用量；可设配额与预警；节点可设流量倍率。
- **HopWorld-Router（HW-NET-1）**：在设置中配对 Router，同步策略并查看相关状态。目前为控制面接入，连接仍走原有系统 VPN。

## 改进

- 增强应用稳定性。

## 安装

本版本提供用于 TrollStore 的 IPA。请确认设备和系统版本受 [TrollStore](https://github.com/opa334/TrollStore) 支持，通过 TrollStore 覆盖安装。此包不需要每七天使用个人 Apple ID 重新签名。

首次连接时按系统提示允许添加 VPN 配置。

## 已知限制

- iOS 13 是构建目标，但尚未在 iOS 13 设备上测试。当前构建环境为 Xcode 27，编译时临时关闭了 SDK 最低部署版本诊断。
- iOS 的系统 VPN 不支持像 macOS 客户端那样按应用设置代理。
- HopWorld-Router 目前仅接入控制面，网关隧道尚未接入。
