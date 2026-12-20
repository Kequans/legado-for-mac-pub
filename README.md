# Legado for macOS

<p align="center">
  <img src="./Resources/Assets.xcassets/AppIcon.appiconset/icon_512x512.png" alt="Legado for macOS 图标" width="96">
</p>

Legado for macOS 是基于 SwiftUI 的原生阅读器，目标是把 Android 版 Legado 的书源、书架和阅读能力迁移到 macOS，同时保留 Legado 的 JSON 规则格式。

## 当前能力

- 书源导入、编辑、启用/禁用，支持全选、反选、批量导出和删除。
- Android 版书源 JSON、书架 JSON 导入。
- TXT 与 EPUB 本地导入、章节识别和按章节读取。
- 在线搜索、书源发现、换源、章节缓存和预加载。
- 多链接目录/正文分页、重定向基址、统一请求配置及每次解析操作的 JS 状态隔离。
- CSS、JSONPath 联合/切片/简单过滤、XPath 节点查询、正则和 JavaScript 规则解析。
- Android JSOUP 链式规则、索引区间/排除、连接符、AllInOne、OnlyOne 和递归 JSONPath。
- 标准 RSS/Atom、自定义 RSS 规则、分页和文章正文。
- 订阅网页内置浏览：单页订阅直接展示、分类链接和文章原文在应用内打开，支持前进、后退和刷新。
- 阅读进度、滚动位置、书签、阅读历史和替换规则。
- 灵动、轻盈、静止三种界面动效主题，支持系统减少动态效果。
- JSON 数据备份恢复、封面缓存、网络代理和自定义快捷键。

依赖 Android WebView、Java 类（例如 OkHttp）、登录 UI、音频/图片书专用渲染和 iCloud 同步的功能仍属于兼容边界。

运行 `bash Tests/Manual/run_dom_regression.sh` 可离线检查书源规则、订阅解析、阅读进度、旧库迁移及备份恢复。

## 界面预览

界面采用 macOS 原生深色布局，覆盖书架、书源、订阅、阅读和项目介绍等主要使用场景。图片按两列排列，GitHub 页面会根据屏幕宽度自动缩放。

<table>
  <tr>
    <td align="center" width="50%">
      <img src="./Resources/书架页面.png" alt="书架页面" width="100%">
      <br>
      <sub>书架：管理本地书籍、在线书籍和阅读进度</sub>
    </td>
    <td align="center" width="50%">
      <img src="./Resources/书源页面.png" alt="书源页面" width="100%">
      <br>
      <sub>书源：导入、筛选、启用和管理 Legado 书源</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="./Resources/阅读页面.png" alt="阅读页面" width="100%">
      <br>
      <sub>阅读：章节阅读、局部章节导航和阅读设置</sub>
    </td>
    <td align="center" width="50%">
      <img src="./Resources/订阅页面.png" alt="订阅页面" width="100%">
      <br>
      <sub>订阅：管理 RSS/Atom 订阅源和文章</sub>
    </td>
  </tr>
  <tr>
    <td align="center" colspan="2">
      <img src="./Resources/关于页面.png" alt="关于页面" width="52%">
      <br>
      <sub>关于：查看版本、更新日志、作者和项目地址</sub>
    </td>
  </tr>
</table>

## 快速开始

环境要求：macOS 13+、Swift 5.9+，建议使用 Xcode 15+ 或匹配的 Command Line Tools。

```bash
# 开发构建
swift build

# 运行开发版本
swift run

# 生成可双击运行的 macOS App
./build_app.sh
open Legado.app

# 生成 GitHub Release 附件（默认只打包，不上传）
./release.sh
```

build_app.sh 会自动定位当前架构的 SwiftPM Release 二进制，组装应用包，生成图标，执行 ad-hoc 签名并校验包结构。发布包由 release.sh 生成在 dist/ 中；该目录已被 Git 忽略，可用作 GitHub Release 附件。

## 2.0.13 更新说明

- 搜索、发现、详情初始化、目录和正文支持多段规则。脚本可以筛选 DOM 节点后继续取属性，或把 JSON 对象、数组交给下一段规则。支持 `java.getElements` 等只读操作，以及标题、变量和常见正则模板。
- 支持分段请求地址、`@result`、页码候选、请求头和嵌套 JSON 请求体模板。手动更新目录时可执行预处理；按最终顺序格式化章名，合并分页后再净化整章。
- 原有书源无需重新导入。请用可信书源和未缓存的章节验证。依赖 Android Java 类、动态 WebView 或登录交互的规则仍不能直接运行。见[书源验证步骤](Tests/Manual/BookSourceSearchAndImport.md)。

## 2.0.12 更新说明

- 换源会先验证目录和正文，再保存新书。按章节标题、中文或数字章号和相对进度匹配；未匹配时按原序号打开并提示核对。取消或失败不会切走原书，成功后原书和书签仍保留。
- Android 书架导入识别毫秒时间和书籍类型组合。文本书的 UTF-16 偏移在取得正文后折算，旧 Mac 进度和书签继续使用原比例。不会自动改写以前已导入的数据。
- 续读、刷新与换源会尝试用短文本片段找回位置，匹配不到或有重复时用原比例。位置为估算值，并非逐行定位。见[阅读器验证步骤](Tests/Manual/ReaderChapterRefresh.md)。

## 2.0.11 更新说明

- 修复部分书源在生成详情、目录和章节链接时遇到 `Unexpected token '{'` 的问题。脚本可读取当前行的 `{{$.id}}` 等字段，长编号按文本传递。
- 「书源详情」区分生成搜索地址与提取书目时的脚本异常。HTTP 404 和跨站 Cookie 限制仍会提示，不再向控制台输出脚本缓存值、请求头和详情地址。
- 调整搜索结果列表和详情弹窗，减少结果持续到达时的重排开销。原有书源无需重新导入。见[手工验证步骤](Tests/Manual/BookSourceSearchAndImport.md)。

## 2.0.10 更新说明

- 修复部分书源有响应却没有书目或目录的问题。JSON 数组可以直接取值，兼容单、双花括号字段模板及字段后置脚本。搜索地址脚本可读取关键词与页码。
- 修复多个 HTML 类名共同筛选、首个正则匹配提取、相对链接的 POST 配置及跨页倒序目录。JSON 正文找不到指定字段时不再猜测其他字段，可在规则中显式设置备用路径。
- 批量导入书源时，保存失败会回滚整批修改；提示区分解码错误与写入错误。来自 2.0.9 的已有书源无需重新导入。

安装包适用于 macOS 13 及以上的 Apple 芯片（arm64）设备，使用 ad-hoc 签名。可按[搜索与导入步骤](Tests/Manual/BookSourceSearchAndImport.md)测试，或运行[离线规则集审计](Tests/Manual/README.md)。书源文件不随应用分发，依赖 Android WebView、Java 类或登录的规则仍可能不可用。

## 2.0.9 更新说明

- 书源管理点击「选择」后可全选、取消全选或反选当前筛选结果。筛选外已选项仍会参与导出和删除，批量删除前会再次确认。
- 修复抖音小说等部分书源无法搜索的问题。对于标记为 WebView 的部分 POST 搜索请求，应用会直接从服务器返回的内容中提取书目，不执行 Android WebView。
- 不同来源的同名书分别展示。点击搜索窗口底部的“书源详情”，可查看每个书源的匹配数量、静态响应标记和失败原因。
- 请求配置支持单引号等 JSON5 写法，也能处理书源地址首尾空白。重置 Cookie 的规则只隔离本次操作的同站点自动 Cookie，不删除共享 Cookie。
- 在线搜索和换源共用并发控制。详情页已有封面规则时，搜索列表不再逐本请求详情页封面。

安装包适用于 macOS 13 及以上的 Apple 芯片（arm64）设备，使用 ad-hoc 签名。已有书源无需重新导入。由 2.0.7 或更早版本升级时，建议先在旧版导出备份再退出。验证步骤见[书源搜索与书籍导入](Tests/Manual/BookSourceSearchAndImport.md)。

## 2.0.8 更新说明

本次提供 macOS 13 及以上的 Apple 芯片（arm64）安装包，使用 ad-hoc 签名。首次打开会自动迁移旧版章节表。建议先在旧版「设置 → 通用 → 备份数据」导出独立备份，退出旧版后再安装。

- 滚动停止、切章和离开阅读窗口时保存进度；删除书籍后关闭阅读窗口不会把书加回书架。
- 书签显示当前位置附近的摘要，同章和跨章跳转都按滚动比例定位。修复阅读快捷键干扰其他窗口或文本输入的问题。
- 不同书籍单独保存目录和正文缓存。更新目录时尽量保留进度和书签，目录为空或章节数减少时保留原目录。
- 在线章节加载和预加载不再缓存空白正文，刷新失败时保留当前正文。新导入的 TXT 保留首章前的序言。
- 恢复备份前校验关联数据并保存快照，数据库写入失败时回滚本次恢复。

## 2.0.7 更新说明

- 修复 Atom 订阅刷新后列表为空的问题。相对链接按重定向后的地址打开，站点错误页会触发刷新失败提示。
- 订阅源的启用状态可正常保存。“刷新全部”只处理已启用的文章列表，并显示失败的订阅源名称。
- 重新打开订阅文章可直接阅读已保存的正文。正文提取结果为空时可以重试。
- 手动刷新书籍章节只有在取得非空正文后才替换缓存，断网或中途切章时保留该章已有内容。

## 订阅网页与界面动效

- 单网页订阅直接展示网页；分类链接和文章详情中的“应用内查看原文”在应用内打开。
- 网页工具栏提供前进、后退、刷新、停止加载和外部浏览器入口。
- “设置 → 通用 → 界面动效”可选择灵动、轻盈、静止，默认灵动；系统减少动态效果优先。
- 内置网页使用系统网络配置，不继承应用自定义代理或书源请求头；网页登录状态仅保留在当前会话。下载请使用外部浏览器。

## 仓库结构

```text
.
├── README.md
├── Package.swift
├── Package.resolved
├── build_app.sh
├── release.sh
├── Sources/       # SwiftUI 页面、业务状态、模型、规则、数据库与网络
├── Resources/     # 应用信息、图标与界面截图
├── Scripts/       # 图标生成等辅助脚本
└── Tests/Manual/  # 离线回归脚本与手工验证步骤
```

## 常用入口

| 需求 | 入口 |
| --- | --- |
| 运行项目 | `swift run` |
| 构建 App | `./build_app.sh` |
| 生成发布附件 | `./release.sh` |
| 规则和阅读器回归检查 | `bash Tests/Manual/run_dom_regression.sh` |
| 手工检查说明 | [Tests/Manual/README.md](Tests/Manual/README.md) |

## 数据位置

应用运行数据位于：

```text
~/Library/Application Support/Legado/
├── legado.db             # SQLite 数据库
├── Books/                # 本地书籍源文件；恢复后按目录代号隔离
├── BeforeRestore.json    # 恢复前自动生成的上一份数据快照
├── covers/               # 封面缓存
├── reader_config.json    # 阅读器配置
└── main_app_config.json  # 应用配置
```

应用内「设置 → 通用 → 备份数据」会导出书架、书源、章节缓存、RSS、书签和阅读历史。恢复会覆盖当前数据，请只选择可信的 macOS v1 JSON 备份，并预留足够的磁盘空间。

如需撤销恢复，请在下一次恢复前选择数据目录里的 `BeforeRestore.json`。直接恢复这份快照时，当前数据会保存到 `BeforeUndo.json`。快照包含未加密的正文和书源配置，请妥善保管，不能替代独立备份。

## 开发约定

新增功能应放入对应的 Sources/ 模块，并同步更新 README 或手工验证说明。数据库结构变更必须通过 DatabaseManager 的迁移逻辑完成；书源和 RSS 规则应优先复用 LegadoRuleParser。

提交前至少运行：

```bash
bash -n build_app.sh
swift build
swift build -c release
git diff --check
```

## 许可证

本项目遵循 GPL-3.0。原始项目：https://github.com/gedoor/legado。
