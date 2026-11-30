# Chromecast 杰理款公开适配测试

## 范围与构建

- 当前状态：macOS 本地候选；未完成完整实机矩阵，不作为兼容或发布结论。
- 对象：VID/PID `0x18D1:0x9450`、BLE、DIS 厂商 `zhuhai_jieli`、型号 `hid_mouse`。
- 只接管一只遥控器。原装 Google、其他兼容款和 Windows 不在本次适配范围。
- 发现阶段用名称缩小候选，连接后必须通过两个 DIS 字段准入；仅有 ATVV 服务或同名不能进入收音。
- 公开适配默认关闭。使用 `SAYALL_ENABLE_PUBLIC_CHROMECAST=1 SAYALL_PRIVATE_PLATFORM_MODE=public swift build --disable-keychain` 开启；关闭开关时保持原公开构建行为。有私有后端时优先使用原后端。
- 本地安装使用同样环境变量执行 `scripts/package-local-test-app.sh`，遵守本地构建号与签名流程。
- 实现参考 [itinglight 的公开驱动与画布](https://github.com/itinglight/remote-mic-app) 及 [G9N9N 公开适配 PR](https://github.com/HD838A/remote-mic-app/pull/876)，沿用仓库 GPL 许可。没有引入私有平台实现。

## 能力差异

| 分类 | 内容 |
| --- | --- |
| 已接线、待实机验收 | 14 个普通键（HCI 采集）、共享映射编辑器、按住/按一次语音、16 kHz PCM、原生按键屏蔽与恢复 |
| 物理不存在 | 触摸面 |
| 暂未提供 | 电池界面、Windows 适配、多遥控器并行 |
| 待验证 | 持续收音切换、超过 60 秒录音、目标语音工具首尾字、安装后权限 |

## 杰理固件按键通道

本机实测：IOHID 非独占可以打开设备但没有普通按键回调，独占打开被系统拒绝，CoreBluetooth 不暴露 HOGP 服务。普通按键通过有界内存 HCI 通道采集；语音继续使用 BLE ATVV。HCI 解析必须以准入设备的实时 DIS Serial 应答绑定连接句柄，不接管其他蓝牙设备，不把原始包落盘或写日志。

公开自用环境沿用用户此前为 JMGO 开启的系统蓝牙 HCI 采集设置。未开启时界面明确显示需要开启蓝牙采集，不能把它误报为小米按键屏蔽失败。重新连接后必须重新读取身份，停止、断连和映射关闭都要取消旧按键。

## 自动化

```bash
SAYALL_ENABLE_PUBLIC_CHROMECAST=1 SAYALL_PRIVATE_PLATFORM_MODE=public \
  swift test --disable-keychain \
  --filter 'Chromecast|ATVV|IMAADPCM|FrameAccumulator|RemoteNativeKeyMapper'
```

覆盖身份拒绝、247 字节帧分片、部分尾帧解码、14 键映射、原始 Consumer 报文、重复 down、孤立 up、取消、立即语音开始、精确 stream ID 关闭/续流、快速第二次点按、尾包窗口与新会话边界、迟到 host stream、SYNC 符号和 stepIndex 边界。关闭公开适配开关后还需验证原公开构建及惰性路径。

## 实机步骤

1. 在系统蓝牙中连接设备，给测试 App 蓝牙、输入监控和辅助功能权限。检查只有本型号通过准入，缺权限时界面应提示现有权限状态。
2. 按顺序操作 14 个普通键，各短按三次；日志与画布应出现一对 began/ended，无重复。音乐播放时确认左右/确定及音量键没有系统动作与映射双执行。
3. 开关映射并重连。关闭后立即取消按住状态、恢复原生按键；断连和 App 退出也必须恢复，不残留修饰键和连发。
4. 选「按住说话」，执行十次极速按下/释放、十句短句、两句快速连续输入。按下即触发，松开后接收有序尾包，再提交 stop；记录 `trigger_down_to_first_pcm_ms`。检查虚拟麦克风和目标工具最终文字，不能以收到音频代替。
5. 选「按一次说话」。第一次按下开始；第一次松开应以该物理 stream ID 关闭，等待固件切换后请求持续流；第二次按下结束。快速第二次点按同样必须结束，不使用防抖吞键。
6. 持续说话超过 60 秒，检查 MIC_EXTEND 使用当前 stream ID，最终文字完整。握手成功或单测通过不能证明长录音通过。
7. 收音中关闭功能、切换来源、撤销权限、断连、休眠与恢复。异常明确记录 forced，迟到音频不能开启新会话；下一次物理语音必须正常。
8. 在生产最小窗口检查连接、按键、语音设置和向导，覆盖中文浅/深色。截图放仓库外，只有创建 PR 时才归档外部证据索引。

通用验收门槛见 [硬件一致性合同](HardwareCompatibilityContract.md) 和 [语音音频合同](HardwareVoiceAudioContract.md)。没有完成实机与目标语音工具验证时，保持候选状态。

## 本机验收记录（2026-11-30）

- 本地公开 Build 6，macOS 27.2、Apple Silicon、上述杰理款 BLE 遥控器。系统 HCI 采集由用户开启，普通上键已捕获真实按下与松开；完整 14 键矩阵仍待逐键验证。
- App-only 包不包含系统音频驱动；补装仓库现有构建入口生成的虚拟音频驱动后，系统、SayAll 和豆包输入法均选择实际显示的 `SayAll` 设备。
- 豆包用户可见设置为 Fn「按住说话，松手结束」、麦克风 `SayAll`、全局唤起语音「持续模式」。SayAll 选择豆包和「按住说话」。两端手势必须一致；不能把 SayAll 的 Fn 点按与豆包的 Fn 长按模式混用。
- 最初按一次模式连续出现 `external_tool_no_commit`；只将 SayAll 改为按住模式后，生产日志记录 `mode=hold`，同次 attempt 4 的 `voiceTest` 于 06:18:55 UTC 通过，随后 `controls`、`complete` 通过。用户于北京时间 14:20 确认可正常使用；未手工填入测试文字。
- 组合回归 1808 项、131 个测试套件通过；单独的长耗时发布控制面 fixture 未重跑。构建、签名、包校验和仓库治理通过。
- 本记录只确认该机器、该遥控器与豆包按住模式的已完成流程；按一次模式、长录音、首尾字专项、多设备、重连及中英文浅深色完整截图矩阵仍待验收，不能外推为全部硬件兼容或发布结论。
