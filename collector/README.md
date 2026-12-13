# 采集器与网页看板

在仓库根目录执行以下命令。Mac 与远端 Linux 服务器需要 Python 3，服务器需提供 `/proc` 和 `nvidia-smi`。采集器使用 Python 标准库和已有 SSH 连接。远端无需安装常驻服务。

## 离线预览

```bash
make preview
```

终端会打印指向 `/tasks` 的临时地址。该服务只在本机运行，使用模拟数据。切换到「显卡总览」可看到四张示例卡片。iOS 模拟器可以填入同一地址的主机和端口，去掉末尾的 `/tasks`。按 Ctrl+C 退出。

## 连接 GPU 服务器

先将 `gpu-server` 替换为自己的 SSH 别名。以下命令会先检查非交互连接，再读取一次真实数据。最后一条命令持续运行，默认每 5 秒刷新。

```bash
ssh -o BatchMode=yes gpu-server 'python3 --version && nvidia-smi -L'
python3 collector/monitor_web_thermal.py --host gpu-server --once
python3 collector/monitor_web_thermal.py --host gpu-server
```

用 `--local` 可直接在 GPU 服务器上运行采集器。不要在正式服务已占用 8765 端口时再启动第二个同端口实例。

| 路径 | 返回内容 |
| --- | --- |
| `/` | 显卡总览和服务器资源 |
| `/tasks` | 运行任务、进度和阶段详情 |
| `/api/status` | 最近一次采样，含 `connected`、`snapshot_age` 和 `data` |

## 保存本机设置

把 [settings.example.json](settings.example.json) 复制为同目录中的 `settings.local.json`，填入自己的 SSH 别名。`output` 用于已有批次任务，填写服务器上的绝对目录。留空时，只依据 GPU 进程及关联的训练记录查找任务。

```json
{
  "host": "gpu-server",
  "output": ""
}
```

此后可直接运行 `python3 collector/monitor_web_thermal.py`。命令行的 `--host` 和 `--output` 优先于配置文件。配置文件只接受这两个字符串字段，Git 已忽略本机配置。不要在其中放置 SSH 密码、私钥或 Bark 密钥。

## 手机和 Mac 同时访问

默认只监听 `127.0.0.1:8765`，可供本机浏览器和[菜单栏提醒](../mac/README.md)使用。若只需要手机访问，可将 `--bind` 设为 Mac 的 Tailscale 地址。只绑定该地址时，本机提醒程序将无法通过回环地址连接。

要同时使用回环地址和手机访问，可在**已限制入站访问的受信任网络**中运行以下命令。

```bash
python3 collector/monitor_web_thermal.py --host gpu-server --bind 0.0.0.0
```

`0.0.0.0` 监听所有 IPv4 接口。看板没有登录验证，请限制 8765 端口的访问范围，勿直接暴露到公网。手机应填写 Mac 可达的实际地址，不要填写 `0.0.0.0` 或 `127.0.0.1`。详见 [iPhone 设置](../ios/README.md)。

## 训练进度

采集器依据 GPU 计算进程识别登录账号正在运行的任务，同一进程使用多张卡时合并显示。训练程序切换阶段时，如果 `plan.json` 记录了连续恢复的流程，卡片显示全程进度，详情另显示本阶段进度。只有所有任务的单位相同、当前值和总数都有效时才合计进度。

新项目可用 `--run-name` 命名任务，并用 `--output-dir` 指向独立的训练输出目录。采集器可读取该目录中的 `progress.json`、`status.json`、`trainer_state.json`、`metrics.jsonl`、`results.csv`、`train.log` 等，以及进程重定向到普通文件的训练日志。也支持 `--epochs`、`--iterations`、`--max-steps` 等总数参数。计数使用训练程序写出的值。

例如按轮训练的任务可以在输出目录更新 `progress.json`，内容为 `{"current_epoch":7,"total_epochs":30}`。按步训练可写入 `{"global_step":4200,"max_steps":30000}`。建议先写临时文件再原子替换。只有终端输出且未保存进度的任务仍会列出，未知值显示为「—」，不会猜测轮数。进度记录超过 90 秒没有更新时显示提示。

采集器只在允许的用户目录中读取归属匹配的普通文件，不读取终端或管道。「我的任务」使用远端采集进程所属的 Linux 账号。通过 SSH 连接时请使用训练账号，直接运行时请用该账号执行 `--local`。网页和 iPhone 通过返回的 `detail_user` 字段筛选，缺少该字段时隐藏任务详情。

## 离线测试

在仓库根目录运行 `make test-collector`，检查卡号映射、进度解析、断线与缺失数据、本机配置和模拟数据。测试直接使用本仓库的采集器。

[返回 GPUBoard](../README.md)
