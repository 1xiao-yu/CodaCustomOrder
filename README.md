# CodaCustomOrder

与官方 **Coda** (`CodaIOS`) 及 [CodaTweak](https://github.com/meizijiu-18/CodaTweak) 并行注入的独立插件，用于管理**歌单歌曲自定义顺序**（拖拽排序、置顶/置底、多歌单本地持久化、JSON 导入/导出）。

## 特点与说明

- **并行兼容**：仅注入为 `@executable_path/Frameworks/CodaCustomOrder.dylib`，不会改动现有的 `CodaTweak.dylib` 和小组件 `PlugIns/CodaWidget.appex`。
- **触发入口**（与 `CodaTweak` 的双指长按不冲突）：
  - 屏幕右侧可拖动的悬浮按钮（`⇅`）
  - **三指长按屏幕 0.6 秒**
- **安全设计**：当前版本的 `CodaIOS` 是纯 Swift/SwiftUI 编译产物，`PlaylistTrackSort` 枚举和 `Track` 结构体在没有源码时直接做内联 Hook 极易导致版本更新后闪退。本插件默认采用稳定的本地自定义顺序管理面板（含一键扫描当前页可见歌曲、拖拽排序、置顶/置底、自动保存与 JSON 导入导出），并在启动时通过 `dlsym` 只读探测 `CodaCore.PlaylistContent` / `PlaylistTrackSort` 符号（可在「更多操作 → 查看符号诊断日志」中一键复制）。

## 1. 使用 GitHub Actions 编译 `CodaCustomOrder.dylib`

1. 在 GitHub 上新建一个仓库（可以是公开或私有）。
2. 将本文件夹内的全部文件上传（push）到 `main` 分支（确保保留 `.github/workflows/build.yml`）。
3. 打开仓库的 **Actions** 页面，等待 `Build CodaCustomOrder` 工作流运行完成（约 30 秒，使用 `macos-15` + `xcrun clang` 编译 `arm64`，最低 iOS 16.0）。
4. 在工作流结果页面的 **Artifacts** 中下载 `CodaCustomOrder-dylib`，解压得到 `CodaCustomOrder.dylib`。

## 2. 注入到 IPA

### 方式 A：使用签名工具直接注入（推荐）
在全能签 / ESign / Feather / LCSign 等工具中导入你的 `Coda-0.1.8-beta2-CodaTweak-v2.6-widget.ipa`，在注入动态库列表中添加 `CodaCustomOrder.dylib`（**保留**原有的 `CodaTweak.dylib` 和 `PlugIns/CodaWidget.appex`，不要另外导入 entitlements）。

### 方式 B：使用脚本注入
```bash
pip install lief
python3 inject/inject.py \
  Coda-0.1.8-beta2-CodaTweak-v2.6-widget.ipa \
  build/CodaCustomOrder.dylib \
  Coda-custom-order.ipa
```
然后再用证书或 SideStore / AltStore 签名安装生成的 `Coda-custom-order.ipa`。

## 目录结构

```text
CodaCustomOrder/
├── .github/workflows/build.yml   # GitHub Actions macos-15 编译工作流
├── inject/inject.py              # LIEF 注入脚本（保留 CodaTweak 和小组件）
├── src/CodaCustomOrder.m         # Objective-C 插件源码
└── README.md
```

<!-- rebuild trigger: runner capacity failure on run #3 -->
