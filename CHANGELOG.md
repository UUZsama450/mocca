# 更新记录 / Changelog

## 1.0.15 (5532) — 2026-12-22

### 简体中文

- 从容阅读新增「流式输出跟随」。开启后，滑到底部或轻点向下箭头，就能跟着新内容继续读。
- 联网搜索时，可以看到搜索进度和网页来源。具体显示取决于服务商返回的信息。
- 阅读回复中的文本文件时，可以查找关键词，也能切换查看 Markdown 原文。
- 调整了输入框和消息发送动画，减少了近期记忆自动整理时对聊天的影响。
- 如果无法确认回复是否完整，Mocca 会提醒你留意可能缺失的内容。

### English

- In Read at your pace mode, scroll to the bottom or tap the down arrow to follow a streaming reply when following is enabled.
- See web search progress and sources when your provider and model supply them.
- Find text in files from replies and switch to the original Markdown source.
- Improved typing and send animations, and reduced interruptions while Mocca organizes recent memories.
- Mocca now lets you know when it can’t verify that a reply is complete.

## 1.0.14 (5470) — 2026-12-13

### 简体中文

- **搜索、记忆和生图进度会出现在回复里。** 助手先更新记忆再回答时，进度会显示在第一段文字前。多次搜索可展开查看，图片生成后会填入原来的位置。
- **生成的原图默认不随历史消息重发。** 想让模型在后续对话里看到原图，可以为这条回复开启「随历史发送」。仅查看图片不会改变选择，发送范围仍受历史图片设置控制。
- **聊天里可以直接预览 PDF、Word、文本和 ZIP 附件。** 修复了从备份恢复文件时可能丢失已有聊天附件的问题。
- **新增 Mistral 服务商。** 使用支持的模型时，可以开启网页搜索和代码执行，在回复中查看引用和生成的文件。
- **长回复的排版更稳定了。** 减少列表和引用在生成中突然变成大标题、回复结束时整段跳动的情况。表格可以显示常用公式，相邻的金额也能正确分列。
- 修复了连续发送时偶尔漏发消息、短回复被键盘挡住的问题。改进了中文输入、表情回应，以及 iOS 17 上的侧栏和助手切换体验。

### English

- **Follow searches, memory updates and image generation in the reply.** Memory updates can appear before the first line of text. Expand grouped searches to see individual calls. Each generated image replaces its progress indicator.
- **Generated images stay out of later requests by default.** Opt in for a specific reply to include the original images according to your history settings. Opening a preview leaves that choice unchanged.
- **Preview PDFs, Word documents, text files and ZIP archives in chat.** Fixed a restore issue that could remove existing chat attachments.
- **Mistral is now available as a provider.** Compatible models can search the web and run code. View citations and generated files in the reply.
- **Long replies shift less as they finish.** Lists and quotes are less likely to flash as headings while streaming. Tables now render common formulas and keep adjacent prices in separate columns.
- Fixed missed messages when sending in quick succession and short replies slipping behind the keyboard. Improved Chinese input, emoji reactions, and sidebar navigation and assistant switching on iOS 17.

## 1.0.11 (5372) — 2026-11-23

### 简体中文

- iPad 可并排显示侧栏和对话。iPhone Duo 的侧栏按钮和输入框会随屏幕布局调整。
- 提问和回复可以分别切换版本。编辑旧提问后可直接重发，也能在消息菜单里选择删除当前版本或全部版本。
- 在其他对话收到回复时，轻点应用内横幅即可打开对应的聊天。
- 改进了编辑消息时的光标和中文输入，以及重发、重新生成回复和收起键盘时的聊天位置。再次打开用量统计时会复用已有结果。

### English

- On iPad, the sidebar and conversation can appear side by side. The sidebar control and composer adapt to the screen layout on iPhone Duo.
- Switch between question and reply versions independently. Edit and resend an earlier question, or use the message menu to delete one version or all versions.
- Tap an in-app reply banner to open the conversation that received a new reply.
- Improved cursor handling and Chinese text input in the message editor, and chat positioning when resending, regenerating a reply, or dismissing the keyboard. Usage statistics reuse earlier results when you reopen the page.

## 1.0.9 (5323) — 2026-11-10

- 多行输入超过可见高度后，输入框内的文字跟随系统光标滚动，上方聊天正文继续独立抬升。
- 改进键盘开合、发送时的布局衔接，以及短对话打开后和回到顶部时的首条消息位置。
- 改进联网搜索图片在流式回复中的展示和已下载图片的预览。
- 公共构建移除触摸诊断入口及记录功能。

- Long drafts use system caret scrolling inside the composer, with independent movement of the transcript above it.
- Refine keyboard and send transitions, and position the first message below the top controls when opening a short conversation or jumping to the top.
- Refine the display of search images during streaming and preview of downloaded images.
- Remove touch recording and its controls from the public build.

## 1.0.8 (5298) — 2026-11-04

搜索到的图片现在可以直接在聊天中查看。改进了键盘收起时的过渡和长对话的滚动体验。

View images from web searches directly in chat. This update also improves keyboard dismissal and scrolling in long conversations.

## 1.0.7 (5286) — 手机版本源码同步

2026-11-03 将手机 5286 的冻结源码同步到 `main`。160 项产品文件与装机清单一致；GitHub Release 页面、标签和已有 IPA 保持不变。见[源码核对与验证](docs/SOURCE_SYNC_5286.md)。

- **侧栏与聊天布局：** 收窄侧栏手势、装饰、键盘时序和滚动状态的观察范围；侧栏平移直接更新图层，原生消息行按需构建，并复用消息标识和布局查询。
- **引用文字：** 为已完成的短引用和混合内容中的长文本复用不可变排版准备结果，保留原有缓存限制和内存警告清理。
- **输入与选字：** 输入框高度变化时平滑补偿聊天文字的位置，触摸时接回当前显示位置；修复命中输入框后临时触摸状态的恢复，并改进选区在文档首尾和输入框上方的边缘滚动。
- **OpenRouter 生图：** 仅支持图片输出的模型使用 Images 接口，保留模型端点信息、参考图片、用量和错误；标题、摘要及 OCR 等文字任务避免调用纯生图模型。

### English

Synchronize the installed **1.0.7 (5286)** source while retaining portable build settings. Existing Release pages, tags and IPA assets are unchanged.

- Narrow observation for drawer gestures, decoration, keyboard timing and scroll state; translate the drawer panel through its layer, construct native row content on demand, and reuse message identities and layout lookups.
- Reuse immutable preparation for settled short quotes and long prose in mixed content, retaining cache limits and memory-warning cleanup.
- Smooth transcript movement during composer height edits, hand motion back on touch, restore temporary hit-test state, and improve text-selection scrolling at document boundaries and above the composer.
- Route OpenRouter image-only models through Images, preserving endpoint metadata, references, usage and errors while excluding image-only models from text tasks.

## 1.0.7 (5271) — 手机版本源码同步

2026-10-29 将手机 5271 的冻结源码同步到 `main`，保留可配置签名与默认关闭赞助的构建配置。未新建或修改 GitHub Release、标签或 IPA；App Store 发布单独管理。见[源码核对与验证](docs/SOURCE_SYNC_5271.md)。

- **本机备份与存储：** 查看备份的大小、类型和日期，恢复、分享或另存备份，并在确认后仅删除备份副本；存储统计在后台扫描，恢复时保护作为来源的临时导出包。
- **ZIP 聊天附件：** 发送时在后台解包，复用文字、图片、PDF、DOCX 和 OCR 流程，保留内部相对路径；聊天记录保存原 ZIP。支持取消、完整性检查、缓存复用和临时目录清理，不增加文件数量或解包大小硬限。
- **输入与聊天布局：** 输入框高度和文字编辑引起的聊天上抬直接更新，保留群聊控件的独立动效；复用输入测量和消息查找，减少重复布局，并保留选区拖动的边缘滚动。
- **设置导航颜色：** iOS 26 之前的设置导航文字随浅色／深色外观使用黑色／白色，各页面控件沿用原有配色。

### English

Synchronize the frozen **1.0.7 (5271)** phone source, preserving portable signing and sponsorship disabled by default. Release pages, tags and IPA downloads are unchanged.

- Manage local backup copies and storage usage, with restore, sharing, saving and confirmed backup-only deletion. Protect the source export during restore.
- Read ZIP attachments through the existing text, image, PDF, DOCX and OCR pipeline while preserving the original archive in chat history and relative paths in model input. Retain cancellation, integrity checks and temporary-file cleanup without new size or file-count caps.
- Apply typing-related composer and transcript height changes immediately, retain independent group-control motion, reuse measurement and message lookups, and preserve selection-handle edge scrolling.
- Use neutral settings navigation text on systems before iOS 26 while retaining page-specific control colors.

## 1.0.7 (5257) — App Store 等待审核

2026-10-26 已提交审核，审核后手动发布。包含下列 5254–5257 的更新；源码同步至本构建，GitHub Release 页面与标签保持不变。

- 修复侧边栏已开始跟手后，手指斜向移动导致松手时撤销开合的问题；保留起手防误触和原有动画。

## 本地候选 1.0.7 (5256)

- 减少聊天上抬动画中重复的消息列表检查与查找表重建，保留原有动画曲线和文字排版。
- 新安装默认关闭输入框伸缩动画；已有设置和旧备份保持原有行为，聊天上抬动画仍独立保留。
- 修正类型选择器中图标被控件强调色染色的问题，并适配深色外观。

## 本地候选 1.0.7 (5255)

- 统一未保存修改的确认顺序：保存、继续编辑或取消、红色不保存。
- 消息编辑保留顶部按钮，左侧保存、右侧保存并发送。
- 修正 OpenAI、Claude 等服务商图标在原生菜单中尺寸过小的问题。
- 模型目录加减按钮加入短点击识别，手指停留后滑动不再切换选择；成功切换时沿用列表点击的触感设置。
- 模型目录的双箭头反选图标改为轻量圆角文字按钮，直接显示“反选”。
- 模型目录中的名称和型号各最多显示两行，长型号保留首尾信息，短内容保持紧凑。

## 本地候选 1.0.7 (5254)

- 模型目录仅通过右侧 + / − 添加或取消，减少浏览时误触。
- 模型搜索支持忽略分隔符和多个关键词组合。
- 移除 PDF/DOCX 与 OCR 的新增内容硬上限，沿用大文件提醒，并在原说明段落中补充内存与界面响应风险。
- 保留按需解析、逐页处理、取消与有界缓存。

## 1.0.7 (5253)

源码发布，未附带新版 IPA；App Store 发布独立进行。

- **PDF 与 Word**：读取 PDF 文字、扫描页与图表，以及 DOCX 正文、基础表格和内嵌图片。PDF 可选择页码范围或仅读取文字。
- **OCR 路由**：开启 OCR 后先识别图片，再把文字交给聊天模型；关闭时按聊天模型的图片能力处理，并明确提示未读取的内容。识别失败可重试并复用已成功结果。
- **按需处理**：后台解析、逐页渲染、有界缓存和取消支持。没有相关附件时不启动解析或 OCR。沿用普通长文本附件的完整读取行为。
- **现有体验**：保留 5252 的输入框底部留白，以及近期的首条消息投影复用、文本选择与长按手势调整。

旧版 DOC、Excel、PowerPoint 和 Word 复杂嵌入对象暂不支持，详见[文档读取说明](docs/DOCUMENT_ATTACHMENTS.md)。

### English

Source release; no new IPA is attached. App Store releases are handled separately.

- Read PDF text, scanned pages and charts, plus DOCX paragraphs, basic tables and embedded images. Select PDF pages or text-only reading.
- Route visuals through the configured OCR model, or directly to a compatible vision chat model when OCR is off. Report omissions and errors; retry failed OCR while reusing successful results.
- Parse in the background and render on demand, with bounded caches and cancellation. No document parsing or OCR starts without relevant attachments. Ordinary text attachments retain their full-content behavior.
- Preserve build 5252's composer clearance and recent first-message projection, text selection and long-press improvements.

See [supported formats and limits](docs/DOCUMENT_ATTACHMENTS.md). Legacy DOC, Excel, PowerPoint and complex Word objects are not supported by this reader.

## 1.0.6 (5248)

本次先发布源码更新，暂未附带新版 IPA。App Store 版本独立发布。

### 5248 更新

- **输入与消息联动**：减少多行输入时重复的聊天布局工作。关闭输入框伸缩动画后，聊天消息仍平滑跟随；展开或收起群聊成员栏时，消息也同步移动。
- **默认配色**：恢复默认主题原有的蓝色控件和绿色开关，保留新增配色选项。
- **提示词编辑**：精简内置联网搜索提示词并改为英文，保留引用、图片与重试规则；已有自定义内容保持不变。OCR 提示词编辑改用普通正文字体。
- **退出确认**：搜索提示词的未保存提醒按“保存并离开 → 继续编辑 → 不保存”排列，“不保存”位于底部并保持红色。

### 1.0.6 新增与改进

- **公式显示**：支持正文中的行内公式与独立公式，改进 Markdown 段落和数学内容的混合显示。
- **搜索提示词**：可以自定义搜索工具提示词、恢复默认；离开编辑页前可保存、放弃修改或继续编辑。
- **图片搜索**：新增按助手保存的开关，默认关闭。搜图结果的后续发送遵循现有历史图片开关和数量上限。
- **搜索服务**：支持 DeepSeek 搜索和自定义 JSON 搜索接口。
- **Mocca 配色**：新增拿铁、抹茶、莓果、雾蓝四组预设，保留默认与自定义颜色；非默认配色的控件随所选主题调整。
- **助手设置**：新建助手默认显示助手头像和名字；MCP 服务器列表新增快捷管理入口，返回后保留助手草稿。
- **历史消息**：改进重新生成、回复版本和删除操作，保持后续消息及阅读位置的一致性。
- 优化大文件导入提醒与设置入口，精简默认供应商列表。

### English

This release updates the source code. A new IPA is not attached. App Store releases are handled separately.

- Reduce redundant transcript layout work during multiline typing. Keep message motion when composer resizing animation is disabled, and synchronize messages with group-member panel expansion and collapse.
- Restore the default theme's blue controls and green switches while retaining the additional palettes.
- Shorten the built-in web-search prompt and write it in English, retaining citation, image and retry rules. Preserve custom prompts. Use the regular body font in the OCR prompt editor.
- Order the search-prompt exit alert as Save and Leave, Keep Editing, then Discard; keep Discard red at the bottom.
- Render inline and display math in prose, with improved mixed Markdown and formula handling.
- Customize the search tool prompt, restore defaults, and choose whether to save changes when leaving.
- Add a per-assistant image-search toggle, off by default. Historical image sending keeps its existing global switch and shared limit.
- Support DeepSeek search and custom JSON search endpoints.
- Add Latte, Matcha, Berry, and Mist Blue presets; retain default/custom colors and apply selected colors to non-default theme controls.
- Enable assistant avatars and names by default for new assistants. Add an MCP management shortcut that preserves the assistant draft.
- Improve historical regeneration, reply-version handling, and deletion consistency.
- Refine large-file import reminders and simplify the default provider list.

### Validation

本地验证涵盖偏好保存、旧数据兼容、搜索协议、图片发送限制、主题颜色及页面操作。GitHub 源码保留可自定义签名与默认关闭赞助的构建配置。输入与群聊联动、历史阅读位置、搜索编辑流程及默认配色已完成本地回归；5248 已完成真机安装和启动核对。未进行新的真机 FPS 或功耗测量。

Local checks cover preference persistence, backward compatibility, search contracts, historical-image limits, theme colors, and UI workflows. Source builds retain configurable signing and sponsorship disabled by default. Composer and group-panel motion, reading-position preservation, prompt editing and default colors have local regression coverage. Build 5248 was installed and launched on a physical device. No new physical-device FPS or power measurements are claimed.

### Source / 源码

本页更新至 5248。历史 `v1.0.6` 标签及页面底部自动生成的 Source code 归档仍对应 5244；请使用 Release 顶部明确标注的 5248 源码链接与下载入口。

This page is updated to build 5248. The historical `v1.0.6` tag and automatic Source code archives at the bottom still identify build 5244. Use the explicit 5248 source and download links at the top of the release.

## 1.0.5（5237）

- 修复重复选择当前对话时阅读位置跳动的问题。
- 取消文本附件与 Markdown 正文的应用侧截断/大小限制，保留完整内容。
- 新增大文件确认提醒，支持“不再提醒”及在偏好设置中重新开启。
- 统一提醒弹窗为系统蓝色，改进按钮对齐与长文件名显示。

- Preserve reading position when reselecting the current conversation.
- Preserve complete text attachments and Markdown bodies without the previous app-side truncation or body-size caps.
- Add large-file confirmation with opt-out and a preference to enable reminders again.
- Refine the reminder sheet with system blue, aligned actions and complete filename wrapping.

## 1.0.5（5228）

- 修复离底部发送消息时，聊天列表可能出现的反向往返滚动。
- 新增聊天分段设置，支持普通聊天和群聊按自然段展示回复，以及可选的自定义气泡间距。
- 普通聊天支持连续发送，等待时间可在 3–15 秒之间调整，默认 7 秒；回复期间新增的消息归入下一批。
- 改进输入框字号、光标与伸缩显示，调整行内代码外观。
- 统一普通设置行字重，以及侧边栏群聊和助手箭头的方向与动画。

- Fix back-and-forth transcript motion when sending away from the bottom.
- Add paragraph-based reply presentation for single and group chats, with optional custom bubble spacing.
- Add consecutive sending in single chats with a configurable 3–15 second wait, defaulting to 7 seconds. Messages added during a reply form the next batch.
- Refine composer font sizing, caret and resizing behavior, and inline-code appearance.
- Align standard settings typography and the direction and animation of group and assistant drawer arrows.

## 1.0.4（5219）

- 移除消耗型赞助的“恢复购买”入口与系统同步调用，保留已有纪念装扮记录。
- 简化赞助说明，移除“永久”和换机恢复承诺，更新中英文帮助与隐私说明。
- 改进聊天中的 MCP 服务器管理、独立选择与返回体验；供应商设置排在默认模型之前。

- Remove the Restore Purchases action and system sync for consumable tips while preserving existing decoration records.
- Clarify sponsorship wording, removing permanence and cross-device restoration claims from help and privacy text.
- Improve chat MCP server management, individual selection and return behavior; place Providers before Default Models in settings.

## 1.0.4（5216）

- 修复切换日历等助手分页时，顶部分页栏自动滚回最左侧的问题。
- 保留顶部内容遮挡、系统滚动边缘效果和 5215 的说明气泡修复。

- Preserve the horizontal tab-strip position when switching assistant pages, including Calendar.
- Retain header occlusion, the native scroll edge and the settings-popover fix from 5215.

## 1.0.4（5215）

- 修复打开“图片与上下文”和记忆说明时界面可能卡住的问题。
- 说明气泡使用独立的原生呈现与一次性尺寸测量，保留箭头、文字排版和系统动画。
- 保留 5211 的助手顶部、模型选择、工具面板和聊天改进。
- 发布包不包含测试夹具、故障注入或调试器记录。

- Fix the interface becoming unresponsive when opening image/context or memory explanations.
- Present explanations through an independent native popover with one-time sizing, retaining the arrow, typography and system animation.
- Retain the assistant-header, model-picker, tools-panel and chat improvements from 5211.
- Distribution packages exclude test fixtures, fault injection and debugger recording.

## 1.0.4（5211）

- 修复助手编辑页滚动内容穿过标题和分页栏的问题，统一顶部背景。
- 保留已采用的模型卡片对齐、助手管理、工具及说明气泡改进。
- 更新现有 `v1.0.4` 发布页的下载包；5210 仅完成准备，未发布为独立 Release。

### English

- Prevent assistant-editor content from showing behind the title and tabs; use one continuous header background.
- Retain the adopted model-card alignment, assistant management, tools and information-popover improvements.
- Refresh downloads on the existing `v1.0.4` release page. Build 5210 was prepared but not published as a separate release.

## 1.0.4（5210，源码准备 / source preparation）

- 优化模型卡片两排布局，对齐品牌、模型类型和能力图标。
- 完善助手多选删除、独立滚动列表与编辑页顶部样式。
- 改进工具、MCP 面板以及记忆和图像说明气泡。
- 此构建完成源码同步与打包准备，后续由 5211 替代，未发布独立 Release。

### English

- Refine two-row model cards and align brand, kind and capability icons.
- Improve assistant multi-select deletion, independent list scrolling and the native editor header.
- Refine tools/MCP panels and memory/image information popovers.
- Source synchronization and packaging were prepared, then superseded by 5211 before a separate Release was published.

## 1.0.4（5206）

- 优化模型选择、工具面板和聊天界面。
- 改进聊天搜索、启动速度与长对话显示。
- 完善中断提示和对话分支，保留回复版本。

### English

- Refine model selection, the tools panel and chat interface.
- Improve conversation search, startup and long-chat rendering.
- Clarify interruptions and preserve reply versions in conversation branches.

## 1.0.3（5194）

- 新增模型品牌图标，支持群聊成员独立选模。
- 优化长文选择、流式显示与代码高亮。
- 改善消息发送、图片加载和聊天界面。

### English

- Add model brand icons and per-member model selection in group chats.
- Improve long-text selection, streaming display and code highlighting.
- Refine message sending, image loading and the chat interface.

## 1.0.2（5173）

相较 GitHub 上一版 **1.0.1（5157）**。

- 新增主题便签：支持折叠、重命名、逐条编辑和删除撤销，兼容旧版资料。
- 可授权助手编辑便签，并减少资料、近期记忆更新对提示缓存的影响。
- 资料页新增保存、未保存提示和返回确认，避免覆盖用户与助手同时修改的内容。
- 个人资料移入设置，调整头像卡片、侧边栏玻璃按钮及输入栏布局。
- 优化流式长文、代码和表格的底部跟随，减少输入栏遮挡与代码块抖动。
- 优化首条消息入场，加快发送后文字回落，修复部分键盘切换后的动画失效与末尾下坠。
- 改进后台、锁屏及中断后的回复保存与恢复，保留已接收的正文、思考和工具进度。
- 回复通知显示对应助手头像，并完善后台生成开关与通知的联动。

### English

Changes since the previous GitHub source, **1.0.1 (5157)**.

- Add collapsible profile-note topics with rename, entry editing and deletion undo; migrate existing profile data.
- Allow optional assistant editing of notes and reduce prompt-cache disruption when profiles or recent memory change.
- Add explicit profile saving, unsaved-change indicators and leave confirmation; protect concurrent user and assistant edits.
- Move profiles into Settings and refine the avatar card, glass sidebar buttons and composer layout.
- Improve bottom following for streaming prose, code and tables, reducing composer overlap and code-block bobbing.
- Improve first-message entrance and speed up text settling; fix certain keyboard-triggered animation skips and late downward jumps.
- Improve reply-progress saving and recovery across backgrounding, locking and interruptions, retaining received text, reasoning and tool progress.
- Show the replying assistant's avatar in notifications and align notification behavior with background-generation settings.
