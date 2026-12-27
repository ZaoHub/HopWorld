# 跃界 · WebRTC 保护

给日常 Chrome 窗口使用的可选扩展。仅请求 `privacy` 权限，不读取网页、修改代理或发送网络请求。

## 使用

1. 将整个 `HopWorld-WebRTC` 文件夹保留在固定位置。用需要保护的 Chrome 配置打开 `chrome://extensions/`，开启「开发者模式」。
2. 点击「加载已解压的扩展程序」，选择包含 `manifest.json` 的这个文件夹。
3. 从工具栏的扩展菜单打开「跃界 · WebRTC 保护」，点击「限制非代理 UDP」。看到「已限制非代理 UDP」和「由跃界扩展管理」后，刷新需要保护的网页，重新建立通话。
4. 需要撤销时点击「恢复原设置」。扩展仅清除自己设置的覆盖值。若设置由其他扩展或浏览器策略管理，请检查对应设置。卸载本扩展也会移除它的覆盖值。

## 适用范围

扩展通过 [Chrome 隐私接口](https://developer.chrome.com/docs/extensions/reference/api/privacy) 设置 `webRTCIPHandlingPolicy` 为 `disable_non_proxied_udp`。配置独立于跃界的 TUN 和虚拟定位，断开代理或退出跃界后仍保留。它作用于当前浏览器的普通配置，其他配置需分别设置。无痕窗口可能有单独的策略。

WebRTC 无法通过代理使用 UDP 时可能改用 TCP，部分音视频通话会变慢或无法连接。弹窗显示浏览器返回的策略，不能据此确认实际出口。该设置不负责拦截直连 TCP、控制 DNS、隐藏所有网卡地址或在断线时阻止网页联网。
