# ADR-0001 原地重签，绝不重建 .app

## 背景
macOS 的辅助功能、屏幕录制授权（TCC）与 App 的代码签名身份绑定。删除后重建 `/Applications/MacStage.app`，或更换签名证书 / bundle identifier，都会被系统视为新 App，已授予的权限失效，用户需要到系统设置里重新勾选。

## 决策
- 只覆盖 `Contents/MacOS/MacStage` 可执行文件。
- 始终用同一证书（通过环境变量 `MACSTAGE_SIGN_ID` 或被忽略的本地 `.env.local` 指定自建证书 SHA-1 / 名称；未设置时默认回退 ad-hoc `-`）和 `--identifier local.macstage.desktop` 重签。
- `scripts/build.sh` 在 `.app` 缺失时直接报错，而不是新建。

## 后果
换机器或换证书时，需要接受一次重新授权。证书可通过环境变量 `MACSTAGE_SIGN_ID` 覆盖。
