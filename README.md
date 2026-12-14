# Apple 日历同步到飞书

一个原生 macOS 小工具，使用 Swift、AppKit 和 EventKit 访问 Apple 日历，通过官方 `lark-cli` 与飞书主日历手动同步。

## 功能

- 在应用内连接或重新授权飞书，支持二维码和网页授权；已确认的同步因授权失效暂停后，授权成功会自动继续剩余项目。
- 选择日期范围和来源日历，预览新增、更新、无变化及删除项目后手动确认同步。
- 同步后的日程标记为忙碌，默认设为私密；不开启提醒、不邀请参会人、不发送通知、不创建视频会议。
- 全天日程默认关闭，可手动开启。
- 删除同步默认关闭；开启后，仅处理本工具记录中、位于所选日历和日期范围的缺失日程。
- 保存本地同步映射与内容指纹，供后续同步识别已处理日程。

支持双向同步及两个单向模式，修改以来源端为准。飞书原生日程导入独立的「飞书」日历，收到的邀请可选。每次需要手动预览和确认，重复日程按单次实例处理。

## 下载与安装

从 [GitHub Releases](https://github.com/NEWLY2014/Apple-Calendar-to-Feishu/releases/latest) 下载通用 ZIP。安装包为通用版本，支持 Apple 芯片与 Intel Mac，macOS 14 起可用，无需自行编译。

解压 ZIP 后把应用拖入 Applications。首次打开的系统提示与飞书 CLI 配置步骤见 [安装说明](docs/安装说明.md)。应用依赖单独安装并授权的 `lark-cli`；当前发布包使用临时签名，尚未进行 Apple 公证。

## 运行要求

- macOS 14 或更新版本。
- 仅从源码构建时需要 Xcode Command Line Tools（提供 `swiftc`、macOS SDK 和签名工具）。
- 安装并配置飞书官方 [lark-cli](https://github.com/larksuite/cli)，完成用户身份授权，并授予读取主日历、查询日程、创建、修改和删除日历日程所需的权限。
- 应用在 `/opt/homebrew/bin/lark-cli` 或 `/usr/local/bin/lark-cli` 查找 CLI。若安装在其他位置，需调整 `Sources/FeishuCLI.swift` 中的 CLI 查找路径。

可先在终端执行 `lark-cli auth status` 检查授权，并用 `lark-cli calendar events create --help` 检查所安装版本的日历命令接口。也可直接在应用中在“飞书主日历”区域点击“连接飞书”或“重新授权”完成用户授权；初次安装 CLI 及配置飞书应用仍需按官方说明进行。应用不会内置你的飞书应用凭据。

## 构建

```sh
xcode-select --install # 已安装 Command Line Tools 时可跳过
./scripts/build.sh
open "build/Apple日历同步到飞书.app"
```

脚本为当前 Mac 的 CPU 架构构建应用，并执行本地临时签名。构建产物位于 `build/`，不纳入 Git。临时签名不等同于 Apple Developer ID 签名或公证。

如果项目目录由云盘或文件同步服务管理，服务附加的 Finder 扩展属性可能使签名验证失败。可以将构建输出放到本机临时目录：

```sh
APPLE_FEISHU_BUILD_DIR="${TMPDIR:-/tmp}/apple-feishu-build" ./scripts/build.sh
```

## 打包 Release

```sh
./scripts/release.sh
```

脚本在本机临时目录编译 arm64 与 x86_64 两种架构，生成通用应用，并在 `dist/` 输出 DMG、ZIP、安装说明和 SHA-256 校验文件。可通过 `APPLE_FEISHU_DIST_DIR` 指定输出目录。脚本仅打包，不会自动发布到 GitHub。

## 使用

1. 打开应用，允许访问 Apple 日历，在“飞书主日历”区域点击“连接飞书”或“重新授权”完成授权。
2. 选择开始日期、结束日期和需要同步的来源日历。默认日期范围为当天至一个月后。
3. 按需调整私密、全天日程及删除同步选项。
4. 点击“预览变化”，检查待处理日程。
5. 点击“开始同步”，在确认窗口中核对数量并执行。

详见 [使用说明](docs/使用说明.md)。

## 本地数据与凭据

同步映射保存在 `~/Library/Application Support/AppleToFeishuManualSync/mappings.json`，其中包含来源日历标识、标题、时间和飞书日程 ID。同目录的 imports.json 保存反向映射。请妥善保留这两个文件；丢失映射后，工具可能无法识别之前同步的日程。

飞书凭据由本机 `lark-cli` 管理。仓库仅包含源码、应用元数据、构建脚本和文档，不包含授权二维码、访问令牌、个人日程、同步映射或预编译应用。

## 代码结构

```text
Sources/AppleToFeishuSync.swift   应用界面、EventKit 读取、同步与状态保存
Sources/FeishuCLI.swift           CLI 调用、授权流程、同步断点与继续处理
Tests/                           授权及断点继续处理测试（不访问真实日历）
Sources/SyncLogic.swift          标识匹配、飞书日程读取与导入过滤
Sources/FeishuEventTime.swift     飞书日程时间与时区转换
Resources/                        应用图标、应用标识与日历权限说明
scripts/build.sh                 编译与本地临时签名
scripts/release.sh               构建通用版并生成 DMG、ZIP 和校验文件
docs/安装说明.md                下载、安装与飞书连接说明
docs/使用说明.md                使用说明
```

## 验证

运行 `./scripts/test.sh` 验证授权状态识别、设备授权流程、断点继续、账号一致性、取消、超时及输出读取；测试使用本地模拟 CLI，不接触真实日历或凭据。
