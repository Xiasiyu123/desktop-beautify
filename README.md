# 桌面美化（DesktopBeautify）

> 来源：本项目贴壁层级技术借鉴开源项目 [zhanglun/gesso](https://github.com/zhanglun/gesso)（MIT 协议），原始链接：https://github.com/zhanglun/gesso

只做一件事：把视频/图片设为 macOS 动态桌面壁纸，极低功耗。

## 功能
- 菜单栏选择视频（mp4/mov）或图片做壁纸，循环播放、静音
- 壁纸在桌面图标下面，图标正常显示可点击
- 低功耗：硬件解码；锁屏/熄屏/低电量模式自动暂停解码，不影响系统运行
- 多显示器、记住上次壁纸、恢复系统壁纸
- 预留功能接口（Sources/Features.swift），后续桌面美化功能注册即可

## 说明
贴壁层级技术借鉴开源项目 Gesso（MIT 协议，github.com/zhanglun/gesso）。
未签名，首次打开被拦时终端运行：xattr -cr /Applications/DesktopBeautify.app
