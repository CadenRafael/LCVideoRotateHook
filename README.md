# LCVideoRotateHook

独立插件（单个 dylib），不依赖 LC-SanHeYi 三合一，可单独导入 LiveContainer 使用。

## 解决什么问题

LiveContainer 里游客 App 点视频全屏时发出横屏请求，LC 的窗口场景不响应，
画面全屏了还是竖屏（多任务、单任务模式都一样，与系统旋转锁定无关）。

本钩子只监听 App 自己发出的旋转/全屏请求，收到横屏请求就把当前窗口
真正转成横屏，退出全屏再转回竖屏。平时不改 App 的方向声明，
列表页该竖还是竖，不强制横屏。

## 监听入口

视频 App 常用四条路全覆盖：

1. `UIWindowScene requestGeometryUpdateWithPreferences:`（iOS 16+ 正规路）
2. `presentViewController:` 呈现只支持横屏的全屏播放控制器
3. `UIDevice setValue:forKey:@"orientation"`（老式强转 hack）
4. `dismissViewControllerAnimated:` 退出全屏时恢复竖屏

底层做法与 LiveContainer 自己的旋转锁定同源：游客窗口模式下几何请求
会被系统拒绝，所以钩子直接改场景的 settings/clientSettings 方向
（钩 `FBSSceneParameters` 每次参数下发盖章 + 活场景强写），
几何请求只作辅助；仍转不动时手动旋转全部窗口兜底。
生效期间 `supportedInterfaceOrientations` 返回横屏、`shouldAutorotate`
返回 YES；请求结束即恢复。无任何弹窗。

源码：`Sources/LCVideoRotateHook.m`（单文件，无第三方依赖）。

## 安装（单独导入 LC）

要求 LiveContainer 3.8.0+、iOS 16.0+、arm64。

1. 下载 `LCVideoRotateHook.dylib`（Release 附件或 Actions 的 Artifacts）
2. LC → Tweaks → Import Tweak 导入这个 dylib，点签名按钮重签
3. 只给需要横屏的视频 App 单独启用：长按该 App → Tweaks 里勾选它，
   不要全局装（全局装会影响其他 App 的方向判断）
4. 完全退出 LC 再打开，进视频点全屏验证：应自动横屏，退出全屏转回竖屏

如果之前装过旧版同名钩子，先删旧的再导入新的，避免两个同时加载。

## 编译

- GitHub Actions：push 到 main 自动编译并自动发 Release，
  附件是裸 `LCVideoRotateHook.dylib`，直接下载导入，不用解压。
- 本地 Mac：`bash scripts/build.sh`，产物 `dist/LCVideoRotateHook.dylib`。
