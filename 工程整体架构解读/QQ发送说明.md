# QQ 发送操作说明

发送安装包时必须保留的操作知识；这些步骤不放进 `HANDOFF.md` 正文，避免每次交接重复携带。

## 发送前

- 默认“发到手机”只发送现有标准 Debug APK，不重建、不改 versionCode；只有明确要求“发 ARM／ARM64 包到手机”才重建 ARM64 release。两者都不附改动说明。
- 在工作区根目录运行 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/stage-phone-apk.ps1 -Mode debug`（或 `-Mode arm64`）。脚本一次完成构建（仅 ARM）、版本/ABI/签名/哈希校验、归档，并把 APK 复制到 `~/.dsh-qqbot/workspace`；成功后只输出一行 JSON，日志只落盘不读入上下文。脚本失败会非零退出，不能绕过校验直接发送。
- 本记录对应的 QQ 目标：`c2c:A1475554EA1C530CF076CD2D0EF3A867`。新会话优先使用当前会话明确给出的目标；无法确认时先询问，不要假设仍是本记录的目标，也不要把目标写死到发送脚本里。

## 发送与收尾

1. 调用 `qqbot_send_file`，传 `file_path` 为脚本输出的 `path`（白名单目录内的 APK），传 `target` 为目标（当前会话默认 `c2c:A1475554EA1C530CF076CD2D0EF3A867`）。
2. 只有收到工具回执（例如“已发送 … → c2c:…”）才报告已发送；未发送或失败要如实说明，不自动换包重试。
3. 回执确认后清理 `~/.dsh-qqbot/workspace` 中本次临时 APK，保留 `.agent-work` 归档；不要删除其他待发送文件。
4. 发送完成后只简短汇报文件名和结果，不附改动说明、不展开日志或再次校验。

## 排查

- 找不到 APK：先确认 `mingyp/build/app/outputs/flutter-apk/` 有产物；ARM 模式由脚本重建，Debug 模式要求现有标准 Debug APK 存在。
- `qqbot_send_file` 失败：检查 `path` 是否在白名单目录、目标是否明确、文件是否仍存在；不要从未知来源复制文件。
- 白名单残留：只清理本次创建的临时副本，不删除归档包。
