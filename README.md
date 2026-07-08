# codex-relay-protocol-bridge

让新版 OpenAI Codex（强制 `wire_api=responses`）接入只支持 **Chat Completions** 或
**Anthropic Messages** 协议的第三方中转站 / 模型（DeepSeek、Kimi、GLM、Claude 中转站、
各类聚合站等）。

## 问题

新版 Codex（26.x 起，2026-02）**只发 `/v1/responses`**，而多数第三方站只有
`/v1/chat/completions` 或 `/v1/messages`。两者协议不兼容，配 `wire_api = "chat"` 会硬报错：

```
wire_api = "chat" is no longer supported. set wire_api = "responses"
```

## 方案

中间放一个**协议翻译代理**，把 Responses ⇆ Chat/Messages 双向翻译：

```
Codex --(Responses)--> 本地翻译代理 --(Chat/Messages)--> 中转站
```

完整步骤、工具甄别、诊断方法与排障见 [`SKILL.md`](./SKILL.md)。

## 文件

| 文件 | 说明 |
|---|---|
| `SKILL.md` | 完整方案 + 排障（可作为 AI 编码助手的 skill，也可当普通文档看） |
| `start-codex-proxy.bat` | Windows 启动器：拉取可用模型→编号选择→启动代理。使用前把脚本里 `YOUR_RELAY_HOST` 改成你的中转站，密钥走环境变量 `RELAY_API_KEY` |

## 快速开始（跨平台）

```bash
# 1. 启动翻译代理（保持运行）
npx @codeproxy/cli --base-url https://YOUR_RELAY_HOST/v1 --model "模型名" --apikey $KEY --port 8787

# 2. 编辑 ~/.codex/config.toml，base_url 指向本地代理，wire_api=responses
# 3. 另一个终端运行 codex
```

## 安全

密钥只放环境变量或代理启动命令，**不要**硬编码进任何会被分享的文件。

## License

MIT
