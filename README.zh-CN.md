<p align="center">
  <img src="docs/logo.png" alt="UniCodex 应用图标" width="120" height="120">
</p>
<h1 align="center">UniCodex</h1>
<p align="center">基于 Codex 引擎的原生 macOS 编程工作台</p>
<p align="center">
  <a href="README.md">English</a> ·
  <a href="https://github.com/wybaby168/UniCodex/releases/latest">下载 macOS 版</a> ·
  <a href="#供应商与模型">供应商与模型</a> ·
  <a href="#本机-mcp">本机 MCP</a>
</p>

在指定的本机项目目录中运行 Codex，使用自己的 API Key，按会话和任务选择供应商、模型与推理强度。模型请求由所选供应商处理并按其 API 规则计费。

## 供应商与模型

UniCodex 提供 24 种直连 API 预设、4 种云部署预设和 OpenRouter 免费网关。接入其他服务时，可添加支持 Responses 或 Chat Completions 的 HTTPS 端点。实际可用模型以供应商、账号和部署配置为准。

打开「偏好设置 → 供应商」，点 **＋** 搜索和添加供应商，再保存对应的 API Key。新配置的密钥保存在本机 macOS 钥匙串。

UniCodex 启动时会检查已配置供应商的模型接口，运行期间约每 5 分钟自动刷新。也可在「偏好设置 → 供应商」选中供应商，点「刷新模型」立即同步，并查看上次更新时间。模型菜单、搜索和本地 MCP 使用同一份目录。

如果接口请求失败，UniCodex 会继续使用本机上一次成功同步的目录。供应商首次同步成功前，可使用内置预设和手动填写的模型 ID。

<p align="center">
  <img src="docs/screenshots/provider-profiles-v1.13.7.webp" alt="UniCodex 供应商偏好设置中的多家直连 API 配置和 OpenRouter 免费网关" width="760">
</p>

会话顶部的模型菜单按供应商分组。按 **⇧⌘M** 可以用名称、ID、简称或拼音搜索已配置的模型，推理菜单会随模型显示可选档位。切换在同一会话的下一轮生效。

<p align="center">
  <img src="docs/screenshots/model-search-v1.13.7.webp" alt="UniCodex 在同一会话搜索和切换来自不同供应商的模型" width="920">
</p>

截图来自 macOS 上的 UniCodex 1.13.7，使用示例配置。

| 接入方式 | 可用配置 |
| --- | --- |
| 直连 API | OpenAI、Anthropic、Google Gemini、xAI、DeepSeek、Kimi Code、Moonshot AI、阿里云千问、智谱、MiniMax、火山方舟／豆包、Mistral、Cohere、Perplexity、Groq、Together AI、Fireworks AI、Cerebras、NVIDIA、硅基流动、Hugging Face、百度千帆、腾讯混元、阶跃星辰 |
| OpenRouter 免费网关 | 填写 OpenRouter 密钥后可用 `openrouter/free`，也可选择目录中支持工具调用的免费模型。可用性和限流由服务方决定。 |
| 云部署 | Azure OpenAI 使用资源地址和部署名，Amazon Bedrock 使用区域端点和 Bedrock API 密钥，Vertex AI 使用项目端点和 OAuth 访问令牌，Cloudflare Workers AI 使用账户端点和 API 令牌。 |
| 自定义端点 | 填写 HTTPS 地址，按端点选择 Responses 或 Chat Completions。可以从供应商目录选模型，也可以手动填写模型 ID。编码会话需要模型支持函数调用。 |

## 操作演示

<p align="center">
  <img src="docs/unicodex-demo-v1.11.5.webp" alt="UniCodex 在同一会话从 OpenAI 切换到 DeepSeek，并生成发布检查清单" width="920">
</p>

在同一会话切换供应商，将上一轮的回答整理成发布清单。以本机 UniCodex 1.11.5 录制，使用演示数据。[静态截图](docs/unicodex-demo-still-v1.11.5.webp)

## 主要功能

- **多会话并行**。多个任务可独立运行。运行中按 **⌘↩** 可排队发送下一条消息和附件，当前任务正常完成后按顺序发送。任务中止后，可在同一会话继续。
- **计划和执行**。在输入框下方选择引擎支持的协作模式。在计划模式里回答澄清问题并查看拟定计划，点「执行计划」即可在同一会话切回默认模式接着做。
- **目标模式**。选择「目标」并写下完成条件。支持该功能的引擎会跨轮次跟踪同一目标，可在会话中暂停和恢复。
- **会话中切换模型**。可在下一轮更换供应商、模型和推理档位，跨供应商接续时带入最近对话。
- **添加上下文**。在输入框按 **⌘V** 可粘贴从 Finder 复制的文件、文件夹或截图。也可点 **＋** 多选文件和文件夹。文件夹提供顶层目录清单，支持视觉的模型可直接查看图片。
- **运行中切换权限**。点会话顶部的盾牌可更改权限。选「总是通过」后，本会话中引擎允许放行的待审批请求会自动处理。新沙盒范围从下一轮生效。
- **长对话阅读**。每条 Codex 消息之后的命令和思考摘要可在一行「工作过程」里展开。进度和结论支持一键复制，Markdown 支持跨段选字，还可以点击下箭头跳到最新消息。
- **本机 MCP**。其他 Agent 可以派发任务、查询结果和取消任务。
- **原生 macOS 界面**。基于 SwiftUI 和 AppKit，在 macOS 26 及以上使用系统液态玻璃效果。支持简体中文、英语、日语、韩语、德语、法语和俄语。

## 安装

通用 ZIP 支持运行 macOS 14 或以上版本的 Apple 芯片和 Intel Mac。解压后将 **UniCodex.app** 移到「应用程序」。[下载 UniCodex](https://github.com/wybaby168/UniCodex/releases/latest)

v1.13.8 安装包使用维护者证书签名，尚未通过 Apple 公证，首次启动可能被 Gatekeeper 拦截。发布页提供 **SHA256SUMS** 供校验下载，也可从源码在本机构建。

### 从源码构建

需要 macOS 14 或以上、Xcode 26 或以上，以及 Python 3.11 或以上。请先选中完整的 Xcode 开发目录。

~~~sh
git clone https://github.com/wybaby168/UniCodex.git
cd UniCodex
./build.sh
~~~

应用会安装到 `/Applications/UniCodex.app`。首次构建会创建本机签名身份，后续构建复用签名和未改变的密钥读取组件。只构建供检查时，可使用 `./build.sh --build-only`，产物在 `build/UniCodex.app`。

### 首次使用

1. 打开 UniCodex。应用可使用独立管理的 Codex 引擎，也可使用「应用程序」中 ChatGPT 附带的引擎。缺少引擎时，在「偏好设置 → 更新 → Codex 引擎」检查更新，校验完成后重新打开应用。
2. 通过左下角齿轮或 **⌘,** 打开「偏好设置 → 供应商」，选择已添加的配置并保存 API Key。点 **＋** 可添加新供应商。
3. 在聊天工具栏选择工作目录、模型和推理强度，然后发送任务。界面语言和主题色可在「偏好设置 → 外观」更改。

## 更新

启动时，UniCodex 会检查 [GitHub Releases](https://github.com/wybaby168/UniCodex/releases) 上的稳定版。「偏好设置 → 更新」显示已安装版本，也可以手动检查。适用于当前 Mac 的安装包会通过浏览器下载，下载完成后手动安装。

Codex 引擎在启动时和每隔 24 小时检查稳定版本。优先使用 OpenAI CDN，失败时自动尝试官方 GitHub Release 和 npm 分发。新版通过校验和、macOS 代码签名与 app-server 兼容性检查后，在下次启动时启用。每次检查会清理已停用的独立引擎和遗留下载文件。正在运行的会话继续使用当前引擎。

运行 `./build.sh --release` 可在 `build/` 生成本地签名的 `UniCodex-macos-universal.zip` 和 `SHA256SUMS`。申请 Apple 公证时，使用 Developer ID Application 证书、强化运行时和安全时间戳签名。将票据附加到 DMG，或在打包 ZIP 前附加到应用。应用可识别 `UniCodex-macos-arm64`、`UniCodex-macos-x86_64` 和 `UniCodex-macos-universal` 的 `.dmg` 或 `.zip` 附件。[Apple 公证指南](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

## 本机 MCP

在「偏好设置 → Agent」可以复制 MCP 配置。在 Codex 中可运行以下命令完成注册。

~~~sh
codex mcp add codex_api_workbench -- /Applications/UniCodex.app/Contents/MacOS/APIWorkbench --mcp
~~~

先用 `list_models` 确认模型、推理档位和协作模式，再通过 `dispatch_task` 派发任务。传入 `"mode": "plan"` 可请求计划；传入 `"mode": "goal"` 可派发持续目标，可用正整数 `goal_token_budget` 指定预算。用返回的 `task_id` 调用 `task_status` 等待结果，或用 `cancel_task` 取消。若状态为 `waiting_input`，在 UniCodex 对应会话中回答。审批也在会话内处理。完整参数示例见[英文文档](README.md#local-mcp)。

## 开发和许可

~~~sh
xcrun swift-format lint --strict --recursive Sources/UniCodex Tests
python3 Tests/offline_check.py
zsh Tests/UI/check_transcript_layout.sh
~~~

离线检查使用真实 Codex 引擎和本机模拟服务。可设置 `WORKBENCH_TEST_CODEX_BINARY` 指定另一个兼容的引擎。对话界面测试使用示例内容打开原生窗口，检查两种系统滚动条样式。

UniCodex 源码采用 [MIT 许可证](LICENSE)。内置的 Codex 模型元数据沿用上游的 [Apache 2.0 许可证](Resources/CodexCatalog-LICENSE.txt)。[第三方来源与许可](THIRD_PARTY_NOTICES.md)

UniCodex 是基于 [OpenAI Codex](https://github.com/openai/codex) 开发的独立项目。
