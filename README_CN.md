# StaticRouteHelper 2.4.1 · misnet 维护版

[English](./README.md) · 简体中文 · [版本发布](https://github.com/misnet/StaticRouteHelper/releases)

这是 misnet 基于 Derek Jing 的 [StaticRouteHelper](https://github.com/jdjingdian/StaticRouteHelper) 2.4.0 独立维护的非官方分支。原版可在 macOS 上管理 IPv4 静态路由、指定网关或网卡，并查看系统路由表。

## 2.4.1 改了什么

- **整组启停**。右键单击侧栏中的自定义分组，选择「启用整组」或「禁用整组」。同一条路由属于多个分组时，状态会一起更新。
- **中国大陆 IPv4 分流**。可指定局域网网关，也可跟随某张网卡的网关。应用前可预览新增、保留、跳过和移除的数量，执行中可停止，之后可继续同步差异。
- **路由状态核对**。系统路由表显示 CIDR 前缀，「仅我的路由」也包含分流管理的条目。相同网络地址、不同前缀长度的规则会分别核对。
- **Helper 连接恢复**。增加连接检测和超时提示。升级后如果后台服务无法响应，可按提示重新注册 Helper。
- **版本与更新**。关于页面分别标注原作者和分支维护者。应用更新通过本分支的发布页手动获取，网段库可独立更新。

## 安装与使用

支持 macOS 12 及以上。**分组和中国大陆分流需要 macOS 14 及以上**。本分支沿用原版的应用和 Helper 标识，两版会共用配置和后台服务，请勿并行安装。

1. 退出旧版，将构建好的 `Static Router.app` 放入「应用程序」。本地构建采用临时签名，未经 Apple 公证。
2. 打开「设置 → 通用」安装或检查 Helper。如系统要求，请在系统设置中允许后台项目。
3. 需要分流时，打开「分组 → 中国大陆分流」，填写网关或选择「跟随网卡」，点击「预览并启用」。核对变更后点击「应用变更」，再到「系统 → 路由表」查看结果。

分流默认关闭，不修改默认路由或 IPv6。已有的相同网段和被手动规则覆盖的网段会跳过，更具体的路由仍优先。停用时只清理由本功能添加且仍匹配的路由，已由启用中的手动规则接管的条目会保留。更换网关前请先停用。重启 Mac 后需重新启用。

网段库来自 [APNIC 分配记录](https://ftp.apnic.net/apnic/stats/apnic/delegated-apnic-latest) 中标记为 CN 的 IPv4 数据，登记地可能与实际所在地不同。可离线使用、手动更新，或选择在应用运行期间每日检查并同步。详见 [APNIC 使用条件](https://ftp.apnic.net/apnic/stats/apnic/README.TXT)。

## 从源码构建

使用 Xcode 打开 `StaticRouteHelper.xcodeproj`，选择 `Static Router` 方案。也可在仓库根目录运行以下命令。

```sh
xcodebuild -project StaticRouteHelper.xcodeproj -scheme "Static Router" -configuration Release build
```

在 macOS 14 及以上运行 `scripts/test-mainland-routing.sh` 可用模拟路由表测试分流，全程无需管理员权限。

## 许可与署名

原项目 Copyright © 2021, Derek Jing。misnet 修改并维护本分支及本说明文档。项目沿用 [Apache License 2.0](./LICENSE)。依赖及数据来源见[第三方声明](./Resources/ThirdPartyNotices.txt)。
