# iPhone 显卡看板

使用 SwiftUI，支持 iOS 16 及以上，工程无需第三方依赖。

- **显卡总览**显示利用率、显存、温度、功耗和进程所属用户。图形进程可展开查看。
- **我的任务**列出服务器登录账号正在运行的任务及数量。每张卡片直接显示任务名、GPU 和当前轮次 / 总轮数，按步训练时显示当前步数 / 总步数。展开任务详情可查看阶段计划、损失、速度和验证指标。App 记住上次打开的页面。连接中断或采样过期时隐藏详情。
- App 在前台每隔约 5 秒读取一次现有的 `/api/status`，也可下拉刷新。地址保存在本机。
- **显卡提醒**会在某张卡的利用率连续超过 3 分钟为 0% 时显示卡号。手机只统计本次前台观测的时长，回到前台后重新计时。锁屏推送由 Mac 独立检测，计时不受手机状态影响。

详见[训练进度与日志格式](../collector/README.md)和[Mac 锁屏推送设置](../mac/README.md)。

## 在 Mac 安装到 iPhone

在 Mac 终端进入仓库根目录后打开工程。

```bash
open ios/GPUBoard.xcodeproj
```

1. 在 Xcode 选择 `GPUBoard` target，在 **Signing & Capabilities** 中使用自动签名并选择自己的 Team。如果 Bundle Identifier 已被注册，改成自己的唯一标识。
2. 连接 iPhone，在 Xcode 选择这台 iPhone 作为运行目标，再按 **⌘R**。按提示完成配对或启用开发者模式。也可以先选 iPhone 模拟器预览。[Apple 安装与运行说明](https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices)
3. 先按[采集器说明](../collector/README.md)启动服务，确保 Mac 与 iPhone 已通过受信任的网络连通。在 App 的连接设置里填入此前用手机访问网页看板的完整地址，例如 `http://100.68.10.20:8765`。把示例 IP 替换成 Mac 的 Tailscale IP，也可以使用完整的 `.ts.net` 域名。如果 iOS 询问是否允许访问本地网络，选择允许。

连接路径为 iPhone App → Tailscale → Mac 看板 → SSH → GPU 服务器。若 Mac 看板在线但 App 显示等待服务器采样，在 Mac 检查看板终端及 `ssh gpu-server hostname` 的输出。请把 `gpu-server` 替换为实际 SSH 别名。若提示接口不匹配，更新 Mac 上的 `monitor_web_thermal.py` 后重启看板。

调试版首次启动可以通过 Xcode 的环境变量 `GPUBOARD_INITIAL_ADDRESS` 指定看板地址。该值通过同一套地址校验后才会保存，后续部署不会覆盖手动修改的地址。未指定地址时可在右上角齿轮里填写。

使用免费的个人团队时，开发描述文件[有效期为 7 天](https://developer.apple.com/help/account/basics/about-your-developer-account)。到期后，连接并解锁原手机，使用同一团队和 Bundle Identifier 重新构建并覆盖安装。无需删除原 App。

在 Xcode 中按 **⌘U**，或在仓库根目录运行 `make test-ios`，检查地址校验、任务过滤、进度和独立计时。
