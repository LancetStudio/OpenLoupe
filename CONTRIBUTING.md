# Contributing to OpenLoupe / 参与贡献

## English

Bug reports, feature ideas, localizations, tests, and pull requests are **warmly welcome**!

### Zero-Friction Licensing (No CLA Required)

- This repository is licensed under the **Apache License, Version 2.0 (`Apache-2.0`)** (see [LICENSE](LICENSE)).
- Under **Section 5 of the Apache License 2.0**, any contribution you intentionally submit via Pull Request is automatically licensed under Apache-2.0 — **no separate written CLA is required**.
- Accepted contributions may be shipped in both the **GitHub open-source edition** and the **official App Store edition** distributed by Lancet Studio.
- Please do not submit code under incompatible licenses, unlicensed third-party assets, or any signing configs/keys/private files.
- Use of Lancet Studio names, logos, and official app icons is governed by [TRADEMARKS.md](TRADEMARKS.md).

### Great Ways to Contribute

- New whole-slide pathology or multiplex fluorescence format decoders (e.g., `.czi`, `.nd2`, `.lif`, `.scn`)
- Metal tile rendering performance, memory optimization, or color/channel inspector improvements
- Bilingual localization (`en` / `zh-Hans` or additional languages) and accessibility polish
- Decoder and UI regression tests (`swift test` / `OpenLoupeCoreTests`)

### Quick Local Verification

Default open-source builds run unsigned with zero StoreKit paywall or private signing setup required:

```sh
swift test
```

### Contributor Appreciation

- **Credits**: Contributors with merged bug fixes, features, or translations are credited in release notes and project acknowledgments.
- **Complimentary App Store Promo Code**: After your meaningful bug fix or feature PR is merged, email `support@lancet.studio` with a link to your merged PR to receive a free App Store promo code for the official edition as our thank-you.

---

## 简体中文

**非常欢迎**你参与 OpenLoupe 的共建——无论是提交 Bug 报告、功能建议、多语言翻译、测试用例，还是直接提交 Pull Request！

### 零门槛开源协作（无需签署书面 CLA）

- 本仓库源代码基于 **Apache License 2.0（`Apache-2.0`）** 开源（详见 [LICENSE](LICENSE)）。
- 依据 **Apache License 2.0 第 5 条（Submission of Contributions）**，你通过 Pull Request 主动提交的贡献默认按 Apache-2.0 协议授权，**无需另行签署任何书面 CLA 协议**。
- 被合入的社区贡献将同时惠及 **GitHub 免费开源版** 与 Lancet Studio 官方签名发行的 **App Store 官方版**。
- 请勿提交与 Apache-2.0 不兼容的第三方代码、无授权素材或任何签名配置/私钥文件。
- 工作室名称、产品名与官方图标边界见 [TRADEMARKS.md](TRADEMARKS.md)。

### 非常欢迎的贡献方向

- 新增全景病理或免疫荧光切片格式解析器（如 `.czi`、`.nd2`、`.lif`、`.scn`）
- Metal 瓦片渲染性能、内存占用或通道调色面板体验优化
- 多语言本地化（`en` / `zh-Hans` 或新增语言）与无障碍细节完善
- 解码器与核心逻辑回归测试（`swift test` / `OpenLoupeCoreTests`）

### 本地快速验证

默认 GitHub 开源渠道无需苹果开发者证书或 StoreKit 配置，拉取代码即可直接构建/测试：

```sh
swift test
```

### 贡献者致谢与回馈

- **署名致谢**：合入有效修复、新功能或翻译的贡献者，将在版本更新说明与项目致谢中署名。
- **免费赠送 App Store 兑换码**：凡是合入有效 Bug 修复或功能 PR 的外部贡献者，欢迎发邮件至 `support@lancet.studio`（附上已合入的 PR 链接），我们将免费赠送对应官方 App Store 版本的永久买断兑换码以表感谢。
