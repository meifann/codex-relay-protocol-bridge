---
name: codex-relay-protocol-bridge
description: 让新版 OpenAI Codex（强制 wire_api=responses）接入只支持 Chat Completions 或 Anthropic Messages 协议的第三方中转站/模型（DeepSeek、Kimi、GLM、Claude 中转站、各类聚合站等）。当用户遇到 "wire_api = chat is no longer supported"、Codex 接第三方模型报 404/503/401、或需要把 Responses 协议翻译成 Chat/Messages 时使用。跨 Windows/macOS/Linux，含诊断方法与排障。
---

# Codex 接入第三方中转站（协议桥接）

## 一句话原理

新版 Codex（26.x 起，2026-02）**只发 `/v1/responses`**，而多数第三方站
**只有 `/v1/chat/completions` 或 `/v1/messages`**。两者协议不兼容，
**中间必须放一个"协议翻译代理"**，把 Responses ⇆ Chat/Messages 双向翻译。没有别的路。

```
Codex --(Responses)--> 本地翻译代理 --(Chat/Messages)--> 中转站
      <--(Responses SSE)--            <--(Chat/Messages 流)--
```

## 第一步：判断你属于哪种情况

跑这条（替换成你的 base_url 和 key），看中转站到底支持什么：

```bash
# Chat Completions 站
curl https://你的站/v1/models -H "Authorization: Bearer $KEY"
# 若上面通，说明是 OpenAI 风格（chat completions）

# Anthropic 站（Claude 中转常见）
curl https://你的站/v1/messages -H "x-api-key: $KEY" -H "anthropic-version: 2023-06-01" \
  -H "content-type: application/json" -d '{"model":"...","max_tokens":16,"messages":[{"role":"user","content":"hi"}]}'
```

- 有 `/v1/chat/completions` → **openai-chat** 上游
- 有 `/v1/messages`（Anthropic 风格） → **anthropic** 上游
- 两者都没有、只有 `/v1/responses` → 恭喜，可直连，不需要本工具（直接配 config 即可）

## 第二步：选翻译工具

**判断标准：工具是否真的翻译协议。** 只转发不翻译的救不了你。

| 工具 | 翻译? | 平台 | 场景 |
|---|---|---|---|
| **`@codeproxy/cli`** | ✅ Chat/Messages ↔ Responses | 全平台(Node) | 命令行党，轻量，主推 |
| **CC Switch** | ✅ | Win/mac/Linux(GUI) | 要图形界面/内置预设(DeepSeek 等) |
| codex-helper | ❌ 只转发 Responses | - | 不能用，404/502 |
| `@openai/codex-responses-api-proxy` | ❌ Responses→Responses | - | 官方但只保护 key/审计，不翻译，别误用 |

## 第三步：启动 codeproxy（跨平台，命令行相同）

代理默认监听 `http://127.0.0.1:8787`。窗口/进程要一直活着。

```bash
# Chat Completions 上游（DeepSeek/Kimi/GLM/聚合站）
npx @codeproxy/cli --base-url https://你的站/v1 --model "模型名" --apikey $KEY --port 8787

# Anthropic Messages 上游（Claude 中转站）：加 --upstream-format
npx @codeproxy/cli --upstream-format anthropic --base-url https://你的站 --model "模型名" --apikey $KEY --port 8787
```

看到 `listening on http://127.0.0.1:8787` 即成功。
（不同工具/版本参数名可能不同，以 `--help` 为准。核心是：上游地址、上游协议、模型、key、端口。）

## 第四步：配置 Codex `config.toml`

路径：
- Windows: `C:\Users\你\.codex\config.toml`
- macOS/Linux: `~/.codex/config.toml`

关键：`base_url` 指向**本地代理**，`wire_api` 必须是 `responses`。

```toml
model = "模型名"            # 与代理 --model 对齐即可
model_provider = "relay"

[model_providers.relay]
name = "relay"
base_url = "http://127.0.0.1:8787/v1"
wire_api = "responses"
env_key = "RELAY_KEY"        # 指向一个环境变量名；真实 key 在代理命令里
```

**通用陷阱**：
- `wire_api` 唯一合法值就是 `responses`，写 `chat`/`chat_completions` 直接硬报错。
- 内置 provider id（`openai`/`ollama`/`lmstudio`）是**保留字**，自定义 provider 用新 id。
- `model_provider`/`model_providers` 只在**用户级** config 生效，写进项目级 `.codex/` 会被忽略。
- 新版（0.134.0+）废弃了旧的内联 `[profiles.x]` 写法，注意别照抄旧教程。
- `env_key` 指定的环境变量必须存在（Codex 启动会检查），值随便非空即可——真实鉴权由代理完成。

第五步：另一个终端运行 Codex 测试。

## 模型名必须与中转站完全一致

中转站模型名常带前缀（`[官]xxx`、`[Ultra]xxx`）或斜杠（`deepseek-ai/DeepSeek-V4-Pro`）。
`--model` 必须传 `/v1/models` 返回的**原始完整名**，含前缀/中文/斜杠，**用引号包住**。
名字不对 → **503 "无可用渠道（distributor）"**。先查：

```bash
curl https://你的站/v1/models -H "Authorization: Bearer $KEY"
```

只有对话模型能用；排除 embedding（如名字含 `Embedding`）等非对话模型。

## 诊断：卡在哪一层？（比背排障表更重要）

链路三段，逐段隔离：

1. **中转站本身**：`curl /v1/models` 或 `/v1/chat/completions` 直测。
   通了才排后面；不通就是 key/网络/站问题，与 Codex 无关。
2. **本地代理**：代理窗口有没有打印收到的请求？看它转发后中转站返回什么状态。
   代理没收到请求 → Codex 没指向代理（查 config base_url）。
3. **Codex ↔ 代理**：Codex 报错但代理无日志 → base_url 写错或端口不一致。

## 排障速查

| 现象 | 层 | 原因 | 解决 |
|---|---|---|---|
| `wire_api="chat" no longer supported` | Codex | 新版弃用 chat | 加翻译代理 + `wire_api="responses"` |
| 404 / Invalid URL (POST /v1) | 代理→站 | 代理没翻译，或 base_url 拼错 | 换 codeproxy；base_url 规范带 `/v1` |
| 503 无可用渠道(distributor) | 站 | 模型名不对/该渠道空 | 用 `/models` 原始全名；换同系列别的模型 |
| 401 未授权 | 站 | key 无效/没传进代理 | curl 验证 key；检查环境变量 |
| Codex 报错但代理无请求 | Codex→代理 | Codex 没指向本地代理 | config base_url=127.0.0.1:端口 |
| 首次 npx 卡住 | 本地 | 下载依赖 | 等待或换镜像；预先 `npm i -g @codeproxy/cli` |

## Windows 交互式启动器（可选，Windows 专属）

两件套：`start-codex-proxy.bat`（薄启动壳，CRLF）+ `codex-proxy.ps1`（主逻辑）。
双击 bat 即进入交互菜单：首次问中转站地址（存 `.codex-proxy.conf`，非敏感）、
密钥隐藏输入走环境变量不落盘、连通性预校验、并发探测所有模型→编号选择→启动代理。
macOS/Linux 用户不需要它，直接用第三步的命令即可（可自行包成 shell 脚本）。

### 并发工具探针与状态分类（脚本核心，也是选模型的关键）

拉到 `/v1/models` 后，脚本并发（默认 6）逐个给每个模型发带 **function 工具**的
探针请求（每模型 N 轮），按结果分类，帮你一眼选出 Codex 真能用的模型：

| 状态 | 含义 | 能否给 Codex 用 |
|---|---|---|
| `OK` | 全轮成功、接受工具 | ✅ 推荐（脚本自动选最快的 OK）|
| `NoTool` | 返回 **400 / 工具被拒**（如某些 Anthropic 路由模型） | ❌ Codex 需要工具，必失败 |
| `Busy` | 429 限流 | ⏳ 临时，稍后重试 |
| `PART` | 时好时坏 | ⚠️ 不稳，能避则避 |
| `FAIL` | 500 / 超时 / 连不上 | ❌ |

**探针要克制**：别在探针里塞 `strict=true`、`additionalProperties=false`、
`tool_choice=required` 等激进字段——很多中转站网关不认，会对**所有**模型直接
500，把探针废掉。只发一个最朴素的 function 工具就够区分 OK/NoTool。

**探针的局限（务必知道）**：探针打的是中转站 `/v1/chat/completions`，而 Codex 实际
走本地代理翻译后的 Responses `custom` 工具。所以 `OK` 是**强信号但非 100% 保证**。
经验：OpenAI 端点（这类站常标 `[官]`）的模型工具兼容性最好，优先选。

首次运行会**交互式询问中转站地址**（存进 `.codex-proxy.conf`，可后续菜单里改），
无需手动改脚本占位符。密钥走环境变量，脚本会在缺失时当场隐藏输入（不落盘）：

```powershell
setx RELAY_API_KEY "你的密钥"   # 可选，持久化；设完重开终端
& "$env:USERPROFILE\Desktop\start-codex-proxy.bat"
```

### Windows bat 六大血泪坑（写脚本时必看）

1. **双击闪退看不到错误** → 用 CMD 手动运行抓错，或脚本末尾加 `pause`。
2. **`'XXX' 不是内部命令` + 乱码 `湁鍙敤`** → 文件是 LF 换行，CMD 要 **CRLF**；
   中文按 GBK 读花了。修：转 CRLF；提示文字用纯英文 ASCII。
3. **`意外的标记"^"`** → 内嵌 PowerShell 用双引号传参时，管道 `|` 别写成 `^|`
   （`^` 只在裸 CMD 转义，双引号内会被 PowerShell 当非法字符）。
4. **`echo %VAR%` 打印原文** → 在 PowerShell 里查环境变量要用 `echo $env:VAR`。
5. **bat 里 401 但 curl 成功** → `setx` 只对之后新开进程生效。双击 bat 继承旧环境。
   解法：在已读到 key 的终端里跑 bat；或注销重登/重启资源管理器。
6. **CMD `for /f` 读 UTF-8 中文乱码→503** → 别让 CMD 碰中文。
   把"拉取+菜单+选择"整段交给 PowerShell（`[Console]::OutputEncoding=UTF8`），
   选中的名字用无 BOM UTF-8 写临时文件，再由 PowerShell 读回给 bat 变量。

## 安全提醒

配置过程中若在聊天/日志/截图/会分享的文件里暴露过 API 密钥，**立即去中转站后台重置**。
密钥只放环境变量或代理启动命令，不要硬编码进会被分享的脚本。
