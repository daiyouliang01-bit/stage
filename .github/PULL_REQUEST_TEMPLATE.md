## 变更说明 / Summary

<!-- 请简述本次修改解决的问题或新增的功能。 -->

## 变更类型 / Type of Change

- [ ] `feat`：新增功能或能力增强
- [ ] `fix`：缺陷修复
- [ ] `refactor`：代码重构（不改变外部功能行为）
- [ ] `test`：新增或补充单元测试
- [ ] `docs`：文档或注释更新
- [ ] `chore`：构建脚本、CI 配置或工程杂项

## 关联 Issue / Related Issue

<!-- 例如：Closes #12（如无可留空） -->

## 验证结果 / Verification

<!-- 请贴出在本地运行过的命令与关键结果摘要（纯文档改动可标注 N/A）。 -->

- `./scripts/test.sh`：
- `swift build`：
- `python3 scripts/verify_stage.py`（涉及舞台或窗口调度时）：

## 提交前自检 / Checklist

- [ ] 本地已通过 `./scripts/test.sh`，且新增/修改的纯逻辑已补充单元测试
- [ ] 本地 `swift build` 编译通过且无新增源码警告（涉及窗口/舞台交互已验证 `./scripts/build.sh` 与 `verify_stage.py`）
- [ ] 已核对并遵守相关 [ADR 设计决策](docs/decisions/README.md)（尤其是 ADR-0001 / 0002 / 0004 / 0006）
- [ ] 已检查 `git diff`，未包含本机用户路径、真实邮箱、API Key / Token、签名证书指纹、`.env.local`、`*.db` 或大体积未跟踪媒体文件
- [ ] **CLA 确认（必选）**：我已阅读并同意 [CLA.md](CLA.md)，确认对本 PR 提交的代码拥有合法授权资格，并同意维护者在非商业与商业双重许可下使用和再许可本贡献。
