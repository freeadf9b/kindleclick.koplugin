# Bluetooth and Kindle Click Controller v1.8.0.1

## 中文

### 本次更新

- 文档新增醒目提示：保持 Wi-Fi 开启可显著降低蓝牙假死概率；附用户实测待机耗电（Wi-Fi 关、蓝牙开约 1–1.5%/h；两者都开约 1.5–2%/h）。
- 明确支持范围：面向 2024 年后、可安装 5.20.1 及以上固件、原生支持 Click 的 Kindle；PW6 已实机验证，Scribe 待验证，其他机型由能力探测决定可用功能。
- 新增平台探测：读取机型、固件、内核、`/dev/stpbt` 与 upstart 蓝牙服务；「重建蓝牙传输层」只在具备这些条件的设备上显示，其他机型不再出现可能中途失败的入口。
- 诊断信息新增平台一行，方便用户反馈机型差异。
- 修正诊断页少量中文字面量，英文界面不再夹带中文。
- 许可证改为 AGPLv3；1.8.0 及更早版本仍为 MIT。

### 升级

1. 退出 KOReader，覆盖 `plugins/kindleclick.koplugin` 文件夹（或在菜单里使用「检查更新」）；
2. 重启 KOReader。

---

## English

### Changes

- Added a prominent note to the docs: keeping Wi-Fi on greatly reduces Bluetooth wedge after sleep, with measured standby drain (Wi-Fi off + Bluetooth on ≈ 1–1.5%/h; both on ≈ 1.5–2%/h).
- Clarified supported devices: 2024 and later Kindles with firmware 5.20.1+ and native Click integration. PW6 is verified, Scribe is being tested, and other models get capabilities by probing rather than a hardcoded allowlist.
- Added platform detection (model, firmware, kernel, `/dev/stpbt`, upstart Bluetooth jobs). The experimental transport rebuild is now shown only where it can actually run.
- Diagnostics now include one platform line to make model differences easy to report.
- Fixed a few Chinese literals in diagnostics so the English UI no longer mixes languages.
- Relicensed to AGPLv3; versions up to 1.8.0 remain MIT.

### Upgrade

1. Exit KOReader and replace the `plugins/kindleclick.koplugin` folder (or use "Check for updates" in the menu);
2. restart KOReader.
