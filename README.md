<p align="center">
  <img src="ios/GPUBoard/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="92" alt="GPUBoard 风扇图标">
</p>

<h1 align="center">GPUBoard · 显卡看板</h1>

<p align="center">
  在 iPhone 和浏览器查看显卡状态与训练进度。显卡持续空闲时，由 Mac 推送锁屏提醒。
</p>

<p align="center">
  <a href="collector/README.md">连接服务器</a> ·
  <a href="ios/README.md">安装 iPhone App</a> ·
  <a href="mac/README.md">配置 Bark 提醒</a>
</p>

<p align="center">
  <img src="docs/images/gpus.png" width="290" alt="iPhone 显卡总览，展示利用率、显存、温度与进程">
  &nbsp;&nbsp;
  <img src="docs/images/tasks.png" width="290" alt="iPhone 我的任务，同时展示 36 / 50 轮和 12,600 / 30,000 步">
</p>
<p align="center"><sub>iPhone 模拟器截图 · 使用仓库内的模拟数据</sub></p>

## 先看效果

在仓库根目录运行以下命令，只需 Python 3 标准库。

```bash
python3 collector/preview.py
```

打开终端打印的地址即可查看两项示例训练。预览只监听本机，自动选择端口，无需 GPU、SSH 或 Bark。按 Ctrl+C 停止。

## 三个常用场景

| 想知道什么 | 在哪里看 |
| --- | --- |
| 哪张卡正在计算，谁在使用显存？ | 「显卡总览」按卡号显示利用率、显存、温度、功耗和计算进程。读取失败的卡保留原位。 |
| 我一共在跑几个任务，训练到哪里了？ | 「我的任务」列出运行中的任务，直接显示当前轮数或步数与目标值。展开可看阶段、损失和预计剩余时间。 |
| 离开电脑后，怎样知道有卡空出来了？ | Mac 分卡计时。任一卡利用率连续超过 180 秒为 0% 时，通过 Bark 发送一次提醒。恢复计算后可再次触发。 |

0% 只表示采样时没有检测到 GPU 运算，显存可能仍被占用。缺失样本和断线不会计入空闲时长。

## 连接真实设备

1. **启动采集器**。在 Mac 上将下方的 `gpu-server` 换成已配置的 SSH 别名。服务器需要 Linux、Python 3 和可用的 `nvidia-smi`。

   ```bash
   python3 collector/monitor_web_thermal.py --host gpu-server
   ```

   默认在 Mac 上访问 [显卡总览](http://127.0.0.1:8765/) 或 [我的任务](http://127.0.0.1:8765/tasks)。连接手机前，先阅读[网络与配置说明](collector/README.md)。「我的任务」按服务器上的 SSH 登录账号筛选。

2. **连接 iPhone**。用 Xcode 打开 [iOS 工程](ios/GPUBoard.xcodeproj)，设置签名后运行。按[安装说明](ios/README.md)填入手机可以访问的 Mac 看板地址。

3. **开启锁屏提醒**。在 Mac 上运行 `make build-mac`，打开生成的 `mac/build/显卡提醒.app`，按照[提醒设置](mac/README.md)绑定 Bark。保持 Mac 唤醒，采集器和提醒程序同时运行。手机上的 GPUBoard 可以退出。

## 项目结构

| 目录 | 内容 | 运行环境 |
| --- | --- | --- |
| [collector](collector/) | SSH 采集、训练日志解析、Web 看板、JSON 接口、离线预览 | Python 3 标准库 |
| [ios](ios/) | SwiftUI 看板、启动动画、图标、共享的空闲计时逻辑 | iOS 16 及以上 |
| [mac](mac/) | 菜单栏提醒、钥匙串、Bark 推送、构建脚本 | macOS 13 及以上 |
| [docs/images](docs/images/) | 使用模拟数据拍摄的界面截图 | PNG |

## 验证改动

在仓库根目录执行 `make` 可查看命令清单。测试使用模拟的 GPU 数据和 Bark 响应，无需推送密钥。

```bash
make test-collector  # 只运行 Python 测试
make test            # Python 与 Mac 提醒测试
make test-ios        # Xcode 与 iPhone 17 模拟器
```

其他模拟器可用 `make test-ios IOS_DESTINATION='platform=iOS Simulator,name=iPhone 16'` 指定。Mac 的构建与测试脚本会读取 iOS 目录中的共享代码和图标，请保留完整仓库结构。

## 数据与隐私

看板通过 SSH 读取状态，Mac 提供网页和 `/api/status`。该 HTTP 接口没有登录验证，会显示进程用户名和训练信息，请仅向受信任的设备开放。SSH 私钥保留在本机，Bark 密钥由 Mac 钥匙串管理。实际连接配置、签名材料、日志和构建产物均不随仓库分发。
