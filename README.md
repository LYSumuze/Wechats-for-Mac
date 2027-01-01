# Wechats for Mac（微信副本管理）

一个 macOS 上的微信多开管理脚本：以官方微信为只读母本，生成多个**相互隔离**的微信副本，每个副本可自定义名称，独立登录账号，聊天数据互不影响。

- 单文件：`微信副本管理.command`（纯 bash，无第三方依赖）
- 可自定义数量 / 名称，微信更新后一键重建（保留聊天数据）
- 提供状态查看、残留数据清理、移除副本时可选保留或删除数据

> 仅限个人自用，请遵守微信软件许可协议及所在地法律法规。

---

## 原理

脚本对官方 `/Applications/WeChat.app` 做如下处理（全程不改动官方 App）：

1. 用 APFS 克隆（`cp -c`）复制到临时构建目录；
2. 修改 `Info.plist`：显示名改为自定义名称，Bundle ID 改为 `com.tencent.xinWeChat<N>`（不与官方冲突）；
3. 调整授权（entitlements）：去掉沙盒与临时例外，保留 JIT/库加载等运行所需声明及摄像头、麦克风、网络、文件选择等 11 项能力声明；
4. ad-hoc 重签（`codesign --force --deep --sign - --entitlements ... --options runtime`），开启 Hardened Runtime；
5. 全部校验通过后，原子替换到 `/Applications/<副本名>.app`；校验或构建失败不影响已有副本。

副本拥有独立的 Bundle ID 和独立的数据容器，因此可以同时运行、各自登录不同账号。

---

## 环境要求

- macOS（Apple Silicon / Intel 均可；开发验证环境为 Apple Silicon + 官方微信 4.2.2）
- 系统自带 `/bin/bash`、`/usr/bin/plutil`、`/usr/bin/codesign`、`/usr/bin/tccutil`、`/usr/bin/trash` 等
- `/Applications/WeChat.app` 已安装官网版（Developer ID 签名）微信，且签名 Team ID 为腾讯的 `5A4RE8SF68`；App Store 版不支持
- 当前用户对 `/Applications` 有写权限（首次运行可执行 `sudo chown -R "$(whoami)" /Applications`，**不要用 sudo 运行脚本本身**）

---

## 使用方法

```bash
# 1. 克隆仓库（或直接下载 微信副本管理.command）
git clone https://github.com/LYSumuze/Wechats-for-Mac.git
cd Wechats-for-Mac

# 2. 赋予可执行权限并以当前用户运行（双击也可）
chmod +x 微信副本管理.command
./微信副本管理.command
```

如果是从浏览器下载后首次打开被 Gatekeeper 拦截，可右键选择「打开」，或执行：

```bash
xattr -d com.apple.quarantine 微信副本管理.command
```

### 菜单

| 选项 | 功能 |
| --- | --- |
| `1` 创建副本 | 输入数量（1–10，自动命名为 微信2、微信3…）或直接输入名称（如 `工作微信`）。生成后自动重置该副本的麦克风授权，便于首次发起语音/视频通话时由系统弹窗授权。 |
| `2` 更新副本 | 官方微信升级后，检测版本落后的副本并逐个重建（只替换 App 包，聊天数据保留）。版本高于母本时不降级。 |
| `3` 查看状态 / 清理残留数据 | 显示官方与各副本的版本、Bundle ID、运行状态、数据容器路径；同时列出已无对应副本的残留容器，可确认后移入废纸篓。 |
| `4` 移除副本 | 移除前确认；可选择**保留数据**或**连同数据一起移入废纸篓**。若数据已无其他副本使用，还会询问是否清理共享日志目录 `~/Documents/app_data`。 |
| `0` 退出 | — |

### 副本名称规则

- 长度 1–40 个字符，不能为空
- 不能以 `.` 开头，不能包含 `..`
- 不能包含 `/`、`:`、`"`、`\`、换行
- 不能包含控制字符、不可见格式字符（bidi 控制符、零宽字符等）
- 不能使用官方保留名 `WeChat`
- 与现有副本重名会被拒绝

---

## 数据位置

| 路径 | 说明 |
| --- | --- |
| `/Applications/WeChat.app` | 官方微信母本（脚本只读，不会修改） |
| `/Applications/<副本名>.app` | 生成的副本 |
| `~/Library/Containers/com.tencent.xinWeChat<N>/` | 对应副本的独立数据容器（聊天数据、登录态） |
| `~/Library/Containers/com.tencent.xinWeChat/` | 官方微信数据容器（脚本不会触碰） |
| `~/Documents/app_data` | 副本去沙盒后写入真实文稿目录的运行日志/崩溃统计（非聊天数据）。创建副本后脚本会自动将其隐藏；所有副本共用，仅在确认没有其他副本时会询问是否清理。 |
| `~/Library/Caches/wechat-copy-manager/` | 脚本单实例锁目录 |

---

## 安全性设计

- **只读母本**：校验官方 App 的 Bundle ID、Team ID 与签名后仅做克隆，不修改原应用
- **原子替换**：构建、校验全部通过后才用 `rename(2)` 整体替换旧副本；失败自动清理临时目录
- **构建校验**：重签后核对 Bundle ID、显示名、可执行文件、签名有效性、Hardened Runtime 及授权白名单
- **授权白名单**：仅保留必要的 `com.apple.security.*` 能力声明，强制移除沙盒、`application-identifier`、`application-groups`、`temporary-exception.*` 及未知条目
- **单实例锁**：防止多个脚本实例并发修改副本与编号，异常退出遗留的锁可自动回收
- **输入清洗**：副本名称拒绝路径分隔符、控制字符与不可见字符，命令输出中的不可见字符会被替换后再显示
- **残骸保护**：扫描 `/Applications`、`~/Applications` 及 Spotlight 索引中其他位置的副本，确认无占用前不清理数据容器
- **不碰官方进程与数据**：识别、停止进程时只针对副本

---

## 常见问题

**Q：副本首次打开没有麦克风权限，或系统设置里找不到副本？**
TCC 按 Bundle ID 记录权限。创建/重建后脚本会自动执行 `tccutil reset Microphone <副本 Bundle ID>`，首次发起语音/视频通话时系统会弹出授权窗口，点「允许」即可；之后系统设置中会按副本出现。

**Q：副本无法启动怎么排查？**
脚本默认给副本保留 Hardened Runtime。若个别系统/微信版本下副本无法启动，可把脚本顶部 `ENABLE_RUNTIME=1` 改为 `0`，再对副本执行一次「更新副本」或重建。

**Q：移入废纸篓失败（错误 513 / -5000 / afpAccessDenied）？**
说明当前终端缺少完全磁盘访问权限。请到「系统设置 → 隐私与安全性 → 完全磁盘访问权限」给终端授权后重试，或按脚本提示在访达中手动移入废纸篓。脚本也会自动尝试回退到访达删除。

**Q：删掉 `~/Documents/app_data` 会丢聊天记录吗？**
不会。它只是副本的运行日志与崩溃统计，删除后会自动重建；聊天数据在各自的 `~/Library/Containers/com.tencent.xinWeChat<N>/` 中。

**Q：更新官方微信后副本还能用吗？**
建议先升级官方微信，再运行脚本选择「2) 更新副本」重建，脚本会按版本号判断哪些副本需要重建。

**Q：可以同时登录多个账号吗？**
可以。每个副本有独立 Bundle ID 与数据容器，可同时运行并登录不同微信账号。

**Q：为什么不能用 sudo 运行？**
副本会归 root 所有，之后无法正常管理、更新或移除。若 `/Applications` 写入被拒，只需给目录授权一次：

```bash
sudo chown -R "$(whoami)" /Applications
```

---

## 免责声明

- 本项目为个人自用脚本，与腾讯公司及微信官方无关。
- 修改客户端可能违反微信用户协议，存在账号被限制或封禁的风险，请自行评估并承担使用后果。
- 脚本会对官方 App 做克隆与重签，请仅在你自己的设备上用于登录你本人有权使用的账号。
- 使用前请自行审阅脚本源码，作者不对数据丢失、账号异常或任何间接损失负责。

## 许可证

[MIT License](LICENSE)
