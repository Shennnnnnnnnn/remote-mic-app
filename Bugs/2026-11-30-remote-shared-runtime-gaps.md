# Chromecast / JMGO 共享运行时接线遗漏

## 现场与根因

2026-11-30，本地公开 Build 6 的 Chromecast 在开启“移动后按 OK 单击”后仍发送回车。生产日志中，移动结束后约 527 ms 的 OK 被派发为 `returnKey`，没有鼠标单击记录。该策略只接在小米 HID 入口，Chromecast/JMGO 绕过了它。

对照共享路径还确认：两款未读取快速连按选项；JMGO 断连先移除档案再清理其余设备，已松键但等待双击的单击未被取消；JMGO 切换器漏入学习/映射/常用语互斥；全局语音结束判断未包含 JMGO 活动与排空；向导用“所选档案匹配”放过已明确属于另一来源的语音。

## 修复

- 共享普通按键控制器支持优先消费一次按下及其释放，注入失败继续原绑定；接入同一最近移动 OK 策略。编辑捕获、手势学习、切换器与向导观察的优先级保留。
- 按来源的交互控制器保存稳定释放门禁，读取快速连按选项；双击/长按、重复动作和方案覆盖沿用 HID 的豁免，不更改持久化格式或已有映射。
- JMGO 按档案保存按下集合和切换器。断连显式定向取消该来源再移除登记，延迟动作还会检查连接有效性。单只断连不会清空另一只的有效输入。
- 映射/学习变化和常用语开启时释放对应 JMGO 切换器；切换器启动前停止鼠标移动，替换旧切换器会话。
- 全局语音结束策略覆盖所有活动来源，包括 JMGO 排空；整体停止 JMGO 时先清活动标志，再执行全局结束，避免新 guard 遗留会话。
- 向导在真实活动来源已知时只接受精确匹配；仅来源未知时保留旧适配器的档案兜底。

## 回归证据

修复前新增 OK 消费和快速连按用例，实际失败：没有调用点击消费、8 次快速点击全部执行；修复后通过。生产入口回归直接驱动 `BridgeAppModel` 的 Chromecast/JMGO 规范化事件，使用真实 `MouseClickOnOKController` 的注入时钟和计数替身，不提交系统输入。

覆盖：OK 完整边沿、重复 down、过期/关闭/失败回退、双击待定动作取消、快速连按开关与 600 ms 稳定释放、取消后首键、两设备待定单击与按下状态隔离、JMGO 活动/排空期间其他来源结束、向导跨来源拒绝和未知来源兜底。

验证命令：

```bash
SAYALL_ENABLE_PUBLIC_CHROMECAST=1 SAYALL_PRIVATE_PLATFORM_MODE=public \
  swift test --disable-keychain --skip releaseControlPlaneFixtureHasExecutableRegressionCoverage
```

开启公开适配时，完整回归 1818 项、131 个套件通过（跳过独立长耗时发布控制面 fixture）；关闭公开适配的公开配置，70 项、3 个套件共享回归通过。`git diff --check` 与仓库治理通过，代码复核未留下阻断项。本地安装通过仓库 `package-local-test-app.sh` 递增构建号、校验并保留旧 App。构建身份和新进程检查以本次交付记录为准。

## 验证边界

模拟输入和计数替身不证明真实系统点击、切换器体感、JMGO 双设备、真实语音首尾字或断连恢复。既有 Build 6 的豆包 Fn 按住模式实机通过是修复前证据；新构建仍需对应实机复验。没有增加或更改界面布局；本轮未重新生成完整生产截图矩阵，不作为发布候选验收。遥控器完整矩阵继续见 [Chromecast 手册](../Testing/ChromecastPublicAdapter.md)、[JMGO 手册](../Testing/JMGOController.md) 与 [向导手册](../Testing/FirstRunOnboarding.md)。
