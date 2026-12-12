# 开发与验收

从仓库根目录执行。Swift 需要 macOS。完整系统套件依赖 Finder、窗口服务和图形登录会话。测试使用临时恢复日志、数据库及中转篮目录。

```sh
PBT_SEED=238 ./scripts/test.sh --pure-only
PBT_SEED=238 ./scripts/test.sh --system-only
swift build
PBT_SEED=238 ./scripts/test.sh --native-windows
```

最后一条需要已有辅助功能授权。只对脚本构建的独立 AppKit 测试进程进行操作，会短暂显示两扇同名窗口。记录初始框、请求框和实际框，强制 B 暂时不能缩小，检查失败保留、部分成功、关闭 A 和重试 B。缺授权时报错并退出。安装脚本和个人桌面验收另行执行。

```sh
RUSTFLAGS="-D warnings" cargo test --release --manifest-path core/Cargo.toml
RUSTFLAGS="-D warnings" cargo test --release --manifest-path windows-app/Cargo.toml
```

离线且依赖已缓存可加 `--offline`。Mac 上的 Windows 测试主要使用模拟窗口。原生 MSVC 和 Win32 图形验证见 `.github/workflows/windows.yml`。在非 Windows 上执行带待恢复记录的 `--restore-windows` 会返回失败并保留文件。

```sh
# 首次准备独立 Python 环境时安装 z3-solver
python3 -m venv formal/.venv
formal/.venv/bin/python -m pip install z3-solver==5.5.0.0
formal/.venv/bin/python formal/verify_invariants.py --require-zero-counterexamples --json /tmp/stage-verification.json
formal/.venv/bin/python formal/verify_handoff.py
formal/.venv/bin/python formal/test_handoff_guards.py
```

第一项验证既有模型及接线。第二项要求旧规则的反例能重现，改后规则在给定边界内没有反例。最后一项从内存源码逐个移除关键判断，验证守卫能识别削弱。带 `CE` 的旧规则和残余竞态有预期的可满足结果。
