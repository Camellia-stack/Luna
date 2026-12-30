# Luna

![iOS 26.5+](https://img.shields.io/badge/iOS-26.5%2B-blue) ![SwiftUI Liquid Glass](https://img.shields.io/badge/SwiftUI-Liquid%20Glass-orange) ![version 1.0](https://img.shields.io/badge/version-1.0-green)

iOS 签名与续签工具：直连免 Wi-Fi 续签、导入 IPA、应用源、证书互通、JIT 与插件注入。

版本 1.0（build 1）。

## 功能

- 直连续签：不依赖同一 Wi-Fi，也可选择 WireGuard / Shadowrocket / ClashMi / LocalDevVPN 回环
- 多账号：添加、切换 Apple ID，签名名额按账号分开
- IPA 导入与应用源：导入本地 IPA，或添加应用源安装；下载带进度、状态检查与断点续传
- Luna 自有源内置：打开应用源就有 Luna，用于更新新版本；续签只更换描述文件，不用先导入自己的 IPA，也不会另装出第二个 Luna
- 签名前自定义：改显示名称、换图标，续签时自动套用
- 扩展处理：带扩展的应用可选择保留或移除扩展
- 停用保数据：腾出签名名额时备份应用数据，激活时恢复
- 证书互通：导入 / 导出证书，与 SideStore 等工具互通
- JIT：自动识别模拟器类应用，自动挂载开发者磁盘镜像后启用
- 插件注入：注入 dylib，可单独移除已注入插件
- 快捷指令：一键续签动作已登记，可在快捷指令自动化里定时触发
- 通知：续签结果与到期提醒
- 日志：按次记录成文件列表，可单独导出

## 要求

- iPhone，iOS 26.5 或更高
- 配对文件（在工具页导入）
- Anisette 服务器：自动选择公共服务器，也可手动选择或添加自己的服务器

## 编译

用 Xcode 打开 `Luna.xcodeproj`，选择自己的开发团队后编译安装。覆盖安装可保留配对与登录状态，不要卸载旧版。

`Vendor/IDevice.xcframework` 里不含 `libidevice_ffi.a`，编译前需把自己编译的 idevice v0.1.69 静态库放进 `Vendor/IDevice.xcframework/ios-arm64/`。

## 说明

- 免费 Apple ID 每个账号最多同时签 3 个应用，这是苹果的限制。
- 续签是手动或快捷指令自动化触发，App 不能保证后台自动续签。
- 第三方应用源与插件请只添加自己信任的来源。
