# JMGO Controller（坚果遥控器）适配测试手册

## 共享运行时修复复验（2026-11-30）

本轮修复 [共享接线遗漏](../Bugs/2026-11-30-remote-shared-runtime-gaps.md)，不改变配置格式。除既有矩阵外补充：

1. 开启最近移动后 OK 单击，移动后 5 秒内按 OK，只点击一次；关闭、超时、编辑捕获和切换器场景按预期回退或保持所属输入会话。
2. 不可重复基础动作在没有次级手势/按住/方案覆盖时，关闭快速连按仅接受稳定释放 600 ms 后的下一次；开启时每次完整点击都执行。
3. 配置双击，短按松开后在 300 ms 内断连。待定单击不再执行；重连首键可用。两只 JMGO 同时连接时，A 断连不能取消 B 的待定单击、按住移动或学习，也不能清空 B 的按下集合。
4. JMGO 切换器已打开时开始手势学习、修改绑定或由其他来源打开常用语。旧切换器必须退出并释放 Command，后续输入交给当前功能。
5. JMGO 收音或排空期间另一来源停止，JMGO 的全局语音与录音记录必须保持；随后停止 JMGO 或停止/重启 App，要完整结束旧会话并能创建下一次会话。

自动化覆盖生产按键入口、状态机、双设备取消和判断策略；尚未把双设备实机、系统切换器与第三方文字上屏计为本轮通过。

- **适用硬件**：JMGO Controller（坚果投影蓝牙语音遥控器，`VID 0x0508` / `PID 0x0111`，Realtek BT 方案）
- **当前兼容状态**：**候选（Candidate）** — 已完成真机协议探针、全 13 键 HID 实测、BLE 电量实测、蓝牙语音 SBC 抓包与纯 Swift 解码一致性验证，以及自动化单元测试；**尚未完成**全部真实用户 UI 与第三方语音工具端到端验收（见文末验证边界）。
- **遵循合同**：[`Testing/HardwareCompatibilityContract.md`](HardwareCompatibilityContract.md)、[`Testing/HardwareVoiceAudioContract.md`](HardwareVoiceAudioContract.md)

---

## 一、与现有硬件的四类差异对照

| 能力维度 | JMGO Controller（macOS） | Windows | 差异分类（对比小米 RC001/RC003、Siri Remote、Chromecast） |
| --- | --- | --- | --- |
| 设备身份与指纹 | `VID 0x0508 / PID 0x0111`，按物理唯一标识/序列号做 SHA-256 脱敏摘要 | 待开发 | **已对齐**（不落盘、不写日志原始 MAC/序列号） |
| 12 个普通按键（电源/上下左右/OK/返回/主页/应用/音量+/音量-/菜单） | 标准 `IOHIDManager` Consumer Control Report ID `0x02`（Usage Page `0x0C`）全覆盖 | 待开发 | **已对齐**（含单击/双击/长按/连发/App 切换器/聚焦输入框） |
| 音量+/音量- 原生抑制 | `UserKeyMapping` 中和 `0x0C:0xE9` / `0x0C:0xEA` + `KeyboardEventSuppressor` 回退 | 待开发 | **已对齐**（因 `SeizeDevice` 返回 `kIOReturnNotPrivileged`，与小米一样采用 `UserKeyMapping` + 事件拦截） |
| 电量显示 | BLE Battery Service `180F/2A19` 只读 + 通知（实机读取 76%） | 待开发 | **已对齐**（实时展示电量百分比） |
| 遥控器语音收音 | BLE HOGP 厂商通道 72 字节通知 = **2 × 36 字节标准 SBC（16 kHz 单声道，16 blocks，8 subbands，loudness，bitpool 14）**；macOS 截留 `0xFB`/`0xFC` HID 报告，需通过 `BTPacketLogger`（同 Siri Remote 的 HCI 辅助服务或蓝牙调试开关）读取 | 待开发 | **平台受限 / 待实机语音验收**（未就绪时诚实报错，绝不静默切换电脑内置麦克风） |
| 语音键物理模式 | 仅支持按住说话（`0x00C0` 按下开始、松开结束；松开约 130 ms 后会重发一次空报告已自动去重） | 待开发 | **已对齐**（支持按住模式与「Fn 点按模式」以兼容 Typeless） |
| 触摸面 / 连续滚动 | 无物理触摸板 | 无 | **物理不存在** |
| 按一次开关收音（Toggle 模式） | 固件仅按住发流，不支持硬件 Toggle | 无 | **物理不存在** |
| Windows 平台适配 | 本次仅实现 macOS | 未实现 | **平台不支持（待后续独立任务）** |

---

## 二、测试前准备

1. 在 macOS「系统设置 → 蓝牙」中已配对并连接 **JMGO Controller**。
2. 安装本次构建的本地测试包 `~/Applications/SayAll.app`（`SAYALL_PRIVATE_PLATFORM_MODE=public`）。
3. 在「系统设置 → 隐私与安全性」中为 **无线麦 SayAll** 授予：
   - **输入监控（Input Monitoring）**
   - **辅助功能（Accessibility）**
   - **蓝牙（Bluetooth）**
4. 在无线麦 SayAll 设置页确认：
   - 「音频输出」已选中虚拟麦克风（如 `MiRemoteV_2ch` / `SayAll`）。
   - 若要测试**遥控器自带麦克风语音输入**（本地公开测试包无签名版 `AppleRemoteHCIService` 守护进程），需临时开启蓝牙 HCI 调试：
     ```bash
     sudo defaults write /Library/Preferences/com.apple.MobileBluetooth.debug.plist HCITraces -dict StackDebugEnabled -bool true HCILiveTraces -bool true HCIFileTraces -bool true RawAudioTrace -bool true HIDTrace -bool true HCISkipAuth -bool true && sudo killall -30 bluetoothd
     ```
     测试完毕后执行以下命令完全恢复：
     ```bash
     sudo rm -f /Library/Preferences/com.apple.MobileBluetooth.debug.plist && sudo killall -30 bluetoothd
     ```

---

## 三、逐步验证用例

### 用例 1：设备识别、连接卡片与电量显示
- **操作**：启动无线麦 SayAll，打开「连接」与「按键设置」页面。
- **预期**：
  - 设备选择器与已连接设备区出现「坚果遥控器」卡片，状态为已连接，显示真实电量百分比（如 `76%`）。
  - 「连接」页与「按键设置」页展示坚果遥控器矢量图，12 个普通键（含左下「应用键」、中右「主页键」）及右上「语音键」连线均准确对准物理按键位置。
- **失败判定**：设备未出现、被误认成小米遥控器、无电量或卡片错乱。

### 用例 2：全部 12 个普通按键映射与去重
- **操作**：开启自定义按键映射，依次短按电源、上、下、左、右、OK、返回、主页、应用、音量+、音量-、菜单共 12 个键。
- **预期**：
  - 每按一个键，画布上对应按键卡片即时亮起按下态并触发配置动作。
  - 按「音量+」「音量-」时**不弹出** macOS 原生音量 HUD。
  - 电源键**不触发**系统休眠。
- **失败判定**：漏键、错键、原生音量 HUD 泄漏或卡住按下态。

### 用例 3：双击、长按、按住连发与 App 切换器
- **操作**：
  - 为方向键配置连发并按住观察；
  - 为某个普通键同时配置单击与双击；
  - 将「应用键」或「菜单键」设为 App 切换器，触发后用左右键切换、OK 确认。
- **预期**：单击/双击/长按互不串扰；按住方向键平滑连发；松手立即停止无粘连；App 切换器可正常打开、切换并确认。
- **失败判定**：松手后继续连发、快捷键卡死或切换器无法退出。

### 用例 4：语音键低延迟收音与尾字完整（核心音频合同）
- **操作**：打开目标语音输入工具（如豆包输入法 / 微信输入法 / Typeless），在文本框中：
  1. 按住右上角麦克风语音键，**立即开口**说一段 3–5 秒的完整句子（如「测试坚果遥控器语音输入一二三四五」），说完正常松手。
  2. 连续快速进行 3 轮短语音（间隔 < 1 秒）。
- **预期**：
  - 按下语音键立即触发语音工具进入收音态，无长按阈值或双击延迟；首字不丢。
  - 正常松手后，待在途 SBC 尾包与虚拟音频队列自然排空再释放语音键，**尾字完整不截断**。
  - 日志中 `JMGO AUDIO first_pcm` 记录 `trigger_down_to_first_pcm_ms`，结束日志记录 `completion=normal`、`audio_interrupted_samples=0`、`interrupted_buffers=0`。
- **失败判定**：首字明显延迟或丢失、尾字被截断、出现杂音/变速、或误用电脑内置麦克风收音。

### 用例 5：未开启蓝牙 HCI 调试时的诚实降级（防静默切换电脑麦）
- **操作**：关闭 `com.apple.MobileBluetooth.debug.plist` 并重载 `bluetoothd` 后重启无线麦 SayAll，按住 JMGO 语音键。
- **预期**：
  - 设备卡片诚实反映语音通道未就绪，日志记录 `JMGO VOICE phase=failed result=remote_audio_unavailable reason=unavailable:hci_voice_tracing_disabled fallback=none`。
  - **绝不**静默回退到 Mac 内置麦克风。
- **失败判定**：卡片谎报绿色就绪，或悄悄录入了电脑麦克风声音。

### 用例 6：蓝牙断连 / 休眠 / 切前后台异常恢复
- **操作**：按住任意普通键或语音键期间，在系统蓝牙中断开 JMGO Controller（或令遥控器休眠），然后重新连接。
- **预期**：
  - 所有按住状态与语音会话立即清理（日志 `completion=forced reason=device_disconnected`），不遗留卡死的 Fn / 修饰键。
  - 重连后自动恢复按键、电量与语音能力，不重复生成多个设备档案。
- **失败判定**：卡键、档案重复、重连后按键或语音失效。

---

## 四、稳定功能回归项

- 未连接小米遥控器时，小米 RC001 / RC003 目录、12 键 `xiaomiCases` 布局和画布不受影响。
- `SAYALL_PRIVATE_PLATFORM_MODE=public` 下 `swift build --disable-keychain` 与 `swift test --disable-keychain` 全量通过。

---

## 五、日志收集与验证边界

- **日志位置**：无线麦 SayAll 应用日志目录（通过设置页「导出/复制诊断信息」获取），关键前缀：`JMGO HID`、`JMGO BLE`、`JMGO BATTERY`、`JMGO AUDIO`、`JMGO VOICE`、`JMGO ACTION`。所有日志均不含蓝牙 MAC、序列号、UUID 或用户语音内容。
- **验证边界**：
  - **自动化已覆盖**：13 键 Consumer 报告解析、双击/重复松键去重与多设备隔离、脱敏指纹、`1920/2B00` 信号解析、纯 Swift SBC 帧解码（与真实实机抓包 `ffmpeg` 参考音频逐样本对比相关性 `1.000000`）、分片 L2CAP/ATT 重组、模型/画布/档案去重。
  - **代理实机探针已覆盖**：JMGO Controller 全 13 键 HID 报文捕获、BLE 电量 `180F/2A19` 实时读取（76%）、两段真实人声 SBC 抓包与解码验证。
  - **待用户实机验收**：在已安装的 `~/Applications/SayAll.app` 中完成上述用例 1–6（尤其是第三方语音工具真实文字上屏、音量键原生 HUD 抑制和断连重连恢复）。
