# MacStage 开放额度探测协议（`quotas.d`）

> **English Summary**: Drop any `*.json` file into `~/.config/macstage/quotas.d/` (overridable via `MACSTAGE_QUOTAS_DIR`) to expose subscription quotas, credit balances, and optional output token speed (`tokensPerSecond`) for **any** AI app (WorkBuddy, Cursor, Trae, self-hosted gateways, etc.) without modifying MacStage or storing secrets inside MacStage.

MacStage 自身保持**零网络请求、不读取第三方 App 密钥/Cookie**。如果你想让尚未内置明文缓存的桌面 AI 工具（如 WorkBuddy、Cursor、Trae 等）也在顶栏多 Agent 跑马灯里自动显示额度，只需让任意本地脚本、CLI 插件或小工具将状态写入开放目录即可：

- **默认目录**：`~/.config/macstage/quotas.d/`（可用环境变量 `MACSTAGE_QUOTAS_DIR` 覆盖，也可以在 MacStage「快速设置 → 订阅额度 → 打开目录」一键打开）。
- **增量监听**：MacStage 只按修改时间增量读取该目录下非隐藏的 `*.json` 文件（单文件限制 `<= 512 KB`，不加载 `*.json.example`）。
- **自动匹配展示**：写入的 `provider` 会自动与当前**已打开的 App** 通过 [AppQuota.swift](../macos-app/Sources/AppQuota.swift) 的 `QuotaMatcher`（已内置 21 家服务商别名 + 动态模糊匹配，也可在中转篮手动绑定）关联，并立即出现在顶栏跑马灯中。

---

## JSON 格式示例

### 1. 标准周期额度 + 输出速度（WorkBuddy 示例：`~/.config/macstage/quotas.d/workbuddy.json`）

```json
{
  "provider": "workbuddy",
  "name": "WorkBuddy",
  "plan": "Pro",
  "isActive": true,
  "updatedAt": "2026-12-07T15:00:00Z",
  "windows": [
    {
      "label": "5h",
      "remainingPercent": 82,
      "resetsAt": "2026-12-07T18:30:00Z",
      "windowMinutes": 300
    },
    {
      "label": "7d",
      "remainingPercent": 64
    }
  ],
  "tokensPerSecond": 58.0
}
```

### 2. 纯余额 / 积分示例（DeepSeek 或按量计费）

```json
{
  "provider": "deepseek",
  "name": "DeepSeek",
  "balance": "¥48.20",
  "updatedAt": 1796580000
}
```

### 3. 多账号或包装数组示例

支持顶层对象数组 `[{...}, {...}]` 或 `{ "accounts": [{...}, {...}] }`；每个对象字段说明如下：

| 字段 | 必填 | 说明 |
| :--- | :--- | :--- |
| `provider` | 推荐 | 服务商标识（如 `workbuddy`、`cursor`、`trae-cn`），缺省时自动取文件名（去掉 `.json`） |
| `name` | 可选 | 展示名称（如 `"WorkBuddy"`） |
| `plan` / `user` | 可选 | 套餐名与账号标识（仅展示，不存密码） |
| `isActive` | 可选 | 默认 `true`；多账号时优先选 `true` |
| `updatedAt` | 可选 | 支持 ISO-8601 字符串或 Unix 秒/毫秒时间戳；缺省使用文件修改时间 |
| `windows` | 窗口/余额二选一 | 每项支持 `label`（如 `"5h"` / `"7d"` / `"本月"`）、`remainingPercent` 或 `usedPercent`（`0..100`）、可选 `pool` / `resetsAt` / `windowMinutes` |
| `balance` | 窗口/余额二选一 | 余额或积分字符串（如 `"¥48.20"`、`"1,200 pts"`），无百分比进度条直接显示数值 |
| `tokensPerSecond` | 可选 | 最近输出速度（`> 0` 生效），顶栏自动按速度分色显示 `⚡58t/s` |
| `source` | 可选 | 数据来源标签（默认 `"自定义本地"`） |

---

## 本机聚合器按需补全（零配置方案）

如果本机已经运行第三方多平台聚合器（如写到 `~/.config/magpie/quotas.json`），也可以直接在 MacStage **快速设置 (`⌘,`) → 订阅额度** 中开启：

- **「允许用本机聚合器补全已打开 App 额度」**（默认关闭）
  - 开启后，若某个**当前已打开**的 App（例如 WorkBuddy）缺少本机直读缓存，或其直读缓存已过期/落后超过 60 秒，MacStage 会仅补全该 App 的单个活跃账号，绝不会把未打开的应用堆进顶栏。
