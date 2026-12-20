# skylive
把skydive接入智能体，实现完全智能操作

## 在 Mac 上使用

`skylive` 提供一个名为 `skydive` 的智能体技能。调用方通过标准输入提交文字指令，技能将指令发送到已打开的 Skydive 面板，只读查询本机任务库，并按行输出 JSON 回执。

1. 安装 Xcode 命令行工具，在仓库根目录编译本机可执行文件。
2. 将编译后的 `skydive/` 目录放入智能体的技能目录，或直接运行下面的命令。
3. 为运行技能的应用授予 macOS 辅助功能权限，手动打开 Skydive 的文字面板。

```sh
./skydive/scripts/build.sh
./skydive/scripts/skydive check
```

`check` 会检查任务库并聚焦面板，不发送任务。以下示例会提交一次真实任务。

```sh
./skydive/scripts/skydive delegate <<'INPUT'
打开 Mac 计算器，计算 6 × 7，按等号并返回显示的数字。
INPUT
```

调用方保留回执中的 `task_id`，使用 `status ID` 查询、`wait ID` 等待，或使用 `delegate --after ID` 验证前置任务后再发新指令。只有本次委派返回 `completed`、`answer_ready=true` 且退出码为 0 时才使用 `result`。超时后不要自动重发。

任务标题可能留存，请勿要求回传密码或令牌。Skydive 的界面或本地数据库格式变化可能影响兼容性。详见[技能说明](skydive/SKILL.md)。

## 离线测试

编译后运行 `python3 -B tests/test_skill.py`。测试使用临时数据库和模拟输入，不会向 Skydive 发送任务。
