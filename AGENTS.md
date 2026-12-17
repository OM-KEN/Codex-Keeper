# Codex Keeper

Swift / SwiftUI / AppKit 原生 macOS 菜单栏工具，负责 Codex 保活和额度恢复后续跑。按需查阅 `docs/DEVELOPMENT.md` 对应章节。归档方案和 `.build/` 里的旧副本不代表当前行为。

## 开发与验证

- App、Core、Codex、UI 分别负责生命周期、业务、Codex 接入和界面。测试和探针在 Tests、Probes。
- 无 xcodeproj。新增 Swift 应用源文件须加入 `build.sh` 的 SOURCES。新增界面文案同步补齐 `en.lproj/Localizable.strings`，保持主次清晰，避免把后台细节做成用户选项。
- 局部修改优先从 `Tests/main.swift` 找对应专项。例如推送和本地额度覆盖用 `./run-tests.sh --passive-usage-only`，额度展示用 `./run-tests.sh --quota-display-only`。按实际路径选用。
- 全量回归用 `./run-tests.sh`，构建用 `./build.sh`，启动用 `open .build/CodexKeeper.app`。按任务需要选择。核对本机行为时分清源码、构建产物和正在运行的版本。

## 不可破坏的行为

- 保活与续跑分开准入。保活用可靠额度判断跳过或耗尽，额度未知可尝试一次。仅当首请求明确结束、随后同账户新鲜读数证实仍未开窗，才可在原机会内补发一次。两次均核对认证与账户、账本、防重和 Keeper 自身互斥。
- 自动续跑核对账户、额度和原暂停任务。工作目录由 Codex 恢复会话时决定。
- 推送和本地额度只辅助显示和触发核验，不能授权执行。保留查询连接复用及用途隔离，专用配置不能影响续跑。涉及流量时查阅开发说明中的“额度连接与流量”。
- 判断实际执行结果须查真实日志。started、进程成功退出或普通 OK 回复均不足以证明保活成功。
- 替换或重启前先确认没有正在执行的 Keeper 操作。运行数据在 `~/Library/Application Support/CodexKeeper/`，不要清空尝试记录或挪动用户任务历史。
- 本机 CLI 更新提醒独立维护，见 `~/Library/Application Support/CodexKeeper/update-reminder/tool/README.md`。不纳入 Git 或安装包，保留每日 09:00 只读指纹与官方说明、不调用模型的方式，不恢复高频自动化。

## 收尾与发布

- OM 说“收尾”时使用 `neat-freak` 核对和维护文档与规则，列出实际改动。提交、推送、发布分别需要明确授权。
- 版本每段限 0–9，超出向前进位。发布细节、文案沿用和重大更新标记见 `docs/DEVELOPMENT.md` 的“安装包与发布”。
- Release Notes 面向普通用户，简短准确，可适当轻松有趣。除非 OM 明确要求跳过，先给中文草稿，等 OM 修改或确认，再据此补英文，按授权发布。
