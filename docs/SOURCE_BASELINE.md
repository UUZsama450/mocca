# Source baseline

## Main branch · 1.0.14 (5507)

All 181 product files match iPhone build 5507 byte for byte, including the app, Live Activity extension, Xcode project, shared configuration and package lockfile.

主分支的 181 个产品文件与 iPhone 构建 5507 逐字节一致，涵盖主应用、实时活动扩展、Xcode 工程、共享配置和依赖锁定文件。

[SHA-256 / 校验清单](SOURCE_5507_SHA256.json)

## Source release 1.0.14 (5470)

The app and Live Activity extension use the source from iPhone build 1.0.13 (5467). Of the 174 product files, 173 match byte for byte. Only the version and build numbers in `Mocca.xcodeproj/project.pbxproj` changed. The manifest covers both targets, shared configuration, assets, the shared scheme and the package lockfile. It excludes tests, documentation and local signing settings.

本次发布沿用 iPhone 1.0.13（5467）的主应用和实时活动扩展源码。174 个产品文件中有 173 个逐字节一致，工程文件只更新了版本号和构建号。校验清单包含两个目标的源码、共享配置、资源、共享构建方案和依赖锁定文件，测试、文档和本地签名配置另计。

[SHA-256 / 校验清单](SOURCE_5470_SHA256.json) · [Release notes / 更新记录](../CHANGELOG.md)

## Previous phone source 1.0.11 (5396)

The app and Live Activity extension in this snapshot declare build 5396. All 169 product files match the source used for the installed iPhone build. [SHA-256 manifest](SOURCE_5396_SHA256.json).

这份历史快照的主应用和实时活动扩展均为 1.0.11（5396）。已逐一核对 169 个产品文件，均与 iPhone 安装包的构建源码一致。[SHA-256 校验清单](SOURCE_5396_SHA256.json)。

## Tagged release 1.0.11 (5372)

Build 5372 uses the product sources from phone build 5371. Both targets declare 1.0.11 (5372). The public configuration takes the optional QQ invitation from a local build setting. The device build and the GitHub source share the same 169 product files. [SHA-256 manifest](SOURCE_5372_SHA256.json) · [Release notes](../CHANGELOG.md).

5372 基于手机构建 5371，主应用与实时活动扩展均为 1.0.11（5372）。QQ 邀请链接由本地构建配置提供。真机版与 GitHub 源码使用同一份已校验的 169 个产品文件。

## Historical release 1.0.9 (5323)

The portable source derives from phone build 5321. It removes touch recording, its Settings entry, and the build-time activation settings. The public source continues to use configurable signing. [SHA-256 manifest](SOURCE_5323_SHA256.json) · [Release notes](../CHANGELOG.md).

公开源码基于手机 5321，移除触摸记录、设置入口和启用配置，保留可配置签名。

## Historical release 1.0.8 (5298)

All 162 product files match the source snapshot used to build the App Store submission. [SHA-256 manifest](SOURCE_5298_SHA256.json) · [Release notes](../CHANGELOG.md).

本次源代码发布对应 App Store 送审的 1.0.8（5298）。162 个产品文件均已与送审源码逐一核对。

## Historical snapshot 5286

The current `main` source is **1.0.7 (5286)**, synchronized from the frozen inputs used for the installed phone build. All 160 product files match [the SHA-256 manifest](SOURCE_5286_SHA256.json). Portable signing, sponsorship disabled by default, attribution and resources are retained. See [changes and verification](SOURCE_SYNC_5286.md).

当前源码对应手机 **1.0.7（5286）**，160 项产品文件与装机冻结清单逐一匹配。保留可移植签名配置、默认关闭赞助、署名和资源；详见[源码核对与验证](SOURCE_SYNC_5286.md)。本次仅同步代码，不新建或修改 Release、标签或 IPA。

## Historical snapshot 5271

The current `main` source is **1.0.7 (5271)**, synchronized from the frozen inputs used for the installed phone build. All 160 product input files match [the SHA-256 manifest](SOURCE_5271_SHA256.json). This update continues the existing GitHub history and retains configurable signing, sponsorship disabled by default, attribution and assets. Build-time identity and sponsorship overrides used for phone installation are separate from the checked-in defaults.

当前源码对应手机 1.0.7（5271），160 项产品输入均与装机冻结清单一致。保留已有 GitHub 历史和可移植构建配置；手机安装时的签名与赞助参数由构建命令另行提供。同步范围及本次验证见 [5271 源码记录](SOURCE_SYNC_5271.md)。这次源码同步不新建 Release、标签或 IPA，也不改变 App Store 发布。

The sections below retain their original historical context; they are not the current version or validation report.

## Historical snapshot 5135

The current source is **1.0 (5135)**. It derives from local development commit `156e9f05425aa5f52ee8150d448a7f14b13ad2f0`, promoted to the local development mainline after the original favorite-entry issue was reported fixed on the installed device. All 151 frozen build inputs were verified before preparation. The development project now records build 5135 directly instead of relying on the installation command's version override.

The portable source continues the existing GitHub history. Application changes from 5128 through 5135 are applied while preserving the previously published configurable identity, sponsorship gate, reviewed assets and neutral examples. The exact differences from the accepted device inputs are recorded in [variant file hashes](SOURCE_VARIANT_5135.json); [changes and verification](SNAPSHOT_5135.md) explains their scope. Local paths, device receipts, signing material and experimental branch history are not imported.

当前源码以已验收的 5135 真机版本为准，延续已有 GitHub 历史，并保留方便他人编译的配置。线上源码与签名装机输入存在明确列出的配置、素材及中性示例差异；应用修复从同一份冻结源码核对而来。后续维护见[开发流程](DEVELOPMENT_WORKFLOW.md)。

## Historical snapshot 5128

The previous source update tracked development build **1.0 (5128)**. That update started from the published 5058 tree and brought in the product changes through local source commit `c1adc019f68d2da5435d92c1c4fceb61dc8645f3`, whose 151 product inputs matched the frozen 5128 build inputs. The sections below retain their historical verification context.

This remains a portable source variant: configurable app identity, sponsorship off by default, reviewed assets and neutral synthetic fixtures are retained from the first publication. The source project sets version 5128 explicitly for both app and extension, Debug and Release. It is not byte-identical to a signed device archive. See [5128 changes and verification](SNAPSHOT_5128.md) and the [repository guide](REPOSITORY_GUIDE.md).

The original source history and publication history are separate. Local commit identifiers in this document describe provenance; they are not necessarily reachable in this repository. Updates are manually selected and synchronized to the existing private repository.

## Initial snapshot 5058

The initial independent publication snapshot was based on development build 5058, not an App Store release. It began with the prepared source tree from local commit `027ed5f17c00ec33ff1aee7525469f98164b8d6b`. The following sections retain the initial preparation's historical context and verification; they do not describe fresh 5128 test runs.

| Source | Commit | Meaning |
| --- | --- | --- |
| Development build 5058 | `ff15b568cee7b9e4e50500595130a66c3d2c3cbc` | Requested starting point; includes history title search |
| Development build 5057 | `5c199036a1b53b0423897555ae6f3096fc6f204e` | Previous development baseline |
| App Store submission 5057 | `ae032cc72afabc70d629f25964c2efa9206aae2f` | Separate production identity; submitted 2026-09-20 with manual release |

The iPhone 17 Pro was read back as 1.0 (5058) during preparation. All 149 files in its frozen source manifest matched the development baseline and the initial preparation checkout. This establishes source provenance, not physical interaction or performance acceptance.

## Preparation changes

- Neutral wording in synthetic test fixtures and previews; Unicode, whitespace, emoji and paired request/expectation coverage are preserved.
- A backup error says “备份文件” instead of “搬家包”; validation and failure behavior are unchanged.
- English and Simplified Chinese README files with matching navigation and content.
- Local absolute paths in historical instructions replaced with portable references.
- Three generated build-4982 device receipts omitted from this candidate tree. Originals remain in the original local source/history; historical validation notes are retained.
- The old build-4932 snapshot note is explicitly marked as historical.

This tree differs from the installed 5058. It does not replace the frozen 5058 baseline or the exact submitted 5057 source. No new device installation or App Store submission is part of this preparation.

## Intentionally retained

- LICENSE, NOTICE, third-party notices, Kelivo origins and compatibility identifiers.
- `5.1宝宝` as a legacy migration match, `qwq` as a model-family identifier, and the short-message filter's emoticon vocabulary.
- Sponsorship implementation, saved decorations and historical test coverage; new builds gate commerce explicitly.
- Stable Keychain service names and backup compatibility identifiers; app signing identity is configurable.

## Historical publication checklist from the first preparation

- Review the independent repository's exact tree, history and author metadata before uploading it. Removing a current file does not remove it from Git history.
- Configure the intended GitHub repository and verify its visibility and source links.
- For a distributed binary, verify the exact corresponding source, release signing and distribution documents separately. This development snapshot is not the submitted 5057 source.
- Public-safe screenshots and confirmed download links, when available.

Older checklists and candidate notes describe their own point in time; they are not a current release dashboard. The prepared snapshot was uploaded to the private [UUZsama450/mocca](https://github.com/UUZsama450/mocca) repository. Public source release and binary distribution are separate steps.

## Validation for the first preparation pass

Native image/text host: 325 assertions passed. Drawer content equivalence: 1,524 checks passed. Assistant file contracts and the 100-assertion history-search host passed. The three edited product files passed Swift syntax parsing; edited Python scripts and the README relative links passed structural checks. This is not a full application build or device acceptance.

The older `check_chat_render_work_reuse.py` comparison harness is not compatible with the current localization, native-image dependencies and actor isolation. It remains a separate maintenance item; no pass is claimed. The assistant-file host uses an error-string lookup stand-in because its tests compare typed errors, not localization resources.

## Local privacy audit (2026-09-20)

The first preparation commit's 408 tracked files, 161 reachable commits, commit messages and 891 unique historical blobs were inspected. Gitleaks 8.30.1 reported four storage-key literals; each is a UserDefaults field name in SponsorStore, not a credential. Synthetic test credentials remain explicitly synthetic. No confirmed live credential was found by this pass.

All 25 unique binary assets are PNG app/icon/avatar artwork; visual review found no private photos or chat screenshots. Image metadata inspection found no GPS or owner fields. The current simulator test summary had its machine-specific device ID omitted without changing test outcomes.

The original commit history still contains a personal author email and nine local-path occurrences in earlier file versions. This audit does not make that history suitable for automatic publication. Preserve the local development history; choose the upload history and author metadata separately, retaining source provenance and attribution. No remote was created or updated.

## Portable build configuration (2026-09-20)

`Configuration/Shared.xcconfig` now supplies an unsigned-development placeholder identity, an empty team, and sponsorship off for Debug and Release. An ignored `Configuration/Local.xcconfig` can override all three. The extension identity and background task identifiers follow the selected app identity. See [build configuration](BUILD_CONFIGURATION.md).

The sponsorship setting controls the settings row, search result, destination, help section and StoreKit operations. Sponsorship sources, products, backup fields and existing decorations remain present. The shared scheme no longer automatically enables StoreKit simulation; developers can select the retained test file explicitly. This is a preparation variant, not a claim that the submitted 5057 or installed 5058 has these defaults.

The host gate test compiles the actual configuration and SponsorStore sources with a localization-only shim. It covers explicit YES/NO, missing, unresolved and invalid values; disabled paths return without loading products, waiting for transactions, purchasing or restoring. It does not validate successful real purchases or rendered iOS UI.

Unsigned iOS builds passed with Xcode 26.3: default Debug (sponsorship NO) and an exported-source Release with a synthetic local identity (sponsorship YES). Both app/extension identifiers and background task allowlists were checked in the built artifacts. Eight resolved-setting checks cover both targets, configurations and local overrides. Existing warnings in unchanged rendering code remain. No device installation, UI acceptance, real purchase, signing validation or remote publication is implied.

## Asset source and usage pass (2026-09-20)

The 54 PNG/SVG files present at the start of this pass were inventoried against pinned Kelivo/Lobe Icons sources, local creation evidence, code references and built asset catalogs. Thirteen unused PNGs and the superseded app-icon catalog configuration were removed. The maintainer chose to replace the old pink `AssistantAvatar` artwork with the current robot at all three scales while retaining the legacy asset name; no backup/model identifiers were changed. There are now 43 PNG/SVG files. See [asset audit](ASSET_AUDIT.md) and [inventory](ASSET_INVENTORY.json).

Lobe Icons' MIT license is included verbatim in the repository and app bundle. The cat icon's retained layers and layout, normal default avatars, service SVGs, and legacy Kelivo provider artwork remain unchanged. This source/usage record does not assert blanket permission to use every third-party trademark. Final binary/source alignment and publication history remain separate release tasks.
