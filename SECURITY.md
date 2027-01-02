# Security Policy / 安全政策

## Reporting a Vulnerability / 报告安全漏洞

Please report suspected security vulnerabilities or sensitive issues privately to **`support@lancet.studio`** instead of opening a public GitHub issue. Include the affected version, OS version, and minimal reproduction steps, and **do not attach unpublished research data or identifiable patient slides**.

如发现疑似安全漏洞或敏感问题，请私信发送至 **`support@lancet.studio`**，勿在公开 Issue 中披露未修复漏洞。来信请附上版本号、系统版本与最小复现步骤，**请勿附带未发表科研数据或含患者信息的切片文件**。

## Release Channel Isolation / 发布渠道隔离

- **GitHub Open-Source Build (`OPENLOUPE_CHANNEL=github`)**: Licensed under `Apache-2.0`, built with zero `StoreKit` linkage, no developer signing team ID, and no local secrets.
- **Official App Store Build (`OPENLOUPE_CHANNEL=appstore`)**: Signed and distributed exclusively by Lancet Studio using gitignored local signing configuration (`Config/LocalSigning.xcconfig`).
- Never commit private keys (`.p8`/`.p12`/`.pem`/`.key`), `Config/LocalSigning.xcconfig`, or private slide datasets to this repository.
