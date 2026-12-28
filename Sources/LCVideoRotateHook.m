// LCVideoRotateHook — 独立钩子 dylib（不并入三合一主插件）
//
// 问题：LiveContainer 里游客 App 点视频全屏时发出横屏请求，
// LC 的窗口场景不响应，画面全屏了还是竖屏。
//
// 做法：只监听 App 自己发出的旋转/全屏请求，收到横屏请求就
// 把当前窗口场景真正转成横屏，收到竖屏请求/退出全屏再转回。
// 平时不改 App 的方向声明，不强制横屏。
//
// 监听入口（视频 App 常用四条路全覆盖）：
//  1. UIWindowScene requestGeometryUpdateWithPreferences:（iOS 16+ 正规路）
//  2. presentViewController: 呈现只支持横屏的全屏播放控制器
//  3. UIDevice setValue:forKey:@"orientation"（老式强转 hack）
//  4. dismissViewControllerAnimated: 退出全屏时恢复竖屏
// 生效期间 supportedInterfaceOrientations 返回横屏、shouldAutorotate
// 返回 YES，让系统允许这次旋转；请求结束即恢复 App 原声明。
//
// 安装：LC → Tweaks → 导入本 dylib → 重签。建议只给需要横屏的
// 视频 App 单独启用（长按 App → Tweaks），不要全局装。

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static UIInterfaceOrientationMask VRHRequestedMask = 0; // 0=无请求
static BOOL VRHApplying = NO;

static void VRHSwizzle(Class cls, SEL orig, SEL repl) {
    Method o = class_getInstanceMethod(cls, orig);
    Method r = class_getInstanceMethod(cls, repl);
    if (!o || !r) return;
    if (class_addMethod(cls, orig, method_getImplementation(r),
                        method_getTypeEncoding(r))) {
        class_replaceMethod(cls, repl, method_getImplementation(o),
                            method_getTypeEncoding(o));
    } else {
        method_exchangeImplementations(o, r);
    }
}

static BOOL VRHIsLandscapeOnly(UIInterfaceOrientationMask mask) {
    return mask != 0 &&
           (mask & UIInterfaceOrientationMaskLandscape) != 0 &&
           (mask & UIInterfaceOrientationMaskPortrait) == 0 &&
           (mask & UIInterfaceOrientationMaskPortraitUpsideDown) == 0;
}
static BOOL VRHIsPortraitOnly(UIInterfaceOrientationMask mask) {
    return mask != 0 &&
           (mask & UIInterfaceOrientationMaskLandscape) == 0;
}

// 把请求真正落到窗口场景上。guard 防自调用递归进 swizzle。
static void VRHApplyMask(UIInterfaceOrientationMask mask) {
    if (mask == VRHRequestedMask && mask != 0) {
        // 同方向重复请求也要再推一次：LC 可能吞了第一次。
    }
    VRHRequestedMask = mask;
    dispatch_async(dispatch_get_main_queue(), ^{
        VRHApplying = YES;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) {
                UIViewController *root = w.rootViewController;
                if ([root respondsToSelector:
                        @selector(setNeedsUpdateOfSupportedInterfaceOrientations)])
                    [root setNeedsUpdateOfSupportedInterfaceOrientations];
                UIViewController *top = root;
                while (top.presentedViewController)
                    top = top.presentedViewController;
                if (top != root &&
                    [top respondsToSelector:
                        @selector(setNeedsUpdateOfSupportedInterfaceOrientations)])
                    [top setNeedsUpdateOfSupportedInterfaceOrientations];
            }
            if (@available(iOS 16.0, *)) {
                UIWindowSceneGeometryPreferencesIOS *prefs =
                    [[UIWindowSceneGeometryPreferencesIOS alloc]
                        initWithInterfaceOrientations:mask];
                [ws requestGeometryUpdateWithPreferences:prefs
                                            errorHandler:nil];
            }
        }
        VRHApplying = NO;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [UIViewController attemptRotationToDeviceOrientation];
#pragma clang diagnostic pop
    });
}

@interface UIViewController (VRH)
- (void)vrh_presentViewController:(UIViewController *)vc
                         animated:(BOOL)animated
                       completion:(void (^)(void))completion;
- (void)vrh_dismissViewControllerAnimated:(BOOL)animated
                               completion:(void (^)(void))completion;
- (UIInterfaceOrientationMask)vrh_supportedInterfaceOrientations;
- (BOOL)vrh_shouldAutorotate;
@end

@implementation UIViewController (VRH)
- (void)vrh_presentViewController:(UIViewController *)vc
                         animated:(BOOL)animated
                       completion:(void (^)(void))completion {
    // 全屏播放控制器通常只声明横屏，或 preferred 直接给横屏。
    UIInterfaceOrientationMask mask = vc.supportedInterfaceOrientations;
    UIInterfaceOrientation preferred =
        vc.preferredInterfaceOrientationForPresentation;
    if (VRHIsLandscapeOnly(mask) ||
        UIInterfaceOrientationIsLandscape(preferred)) {
        VRHApplyMask(UIInterfaceOrientationMaskLandscape);
    }
    [self vrh_presentViewController:vc animated:animated
                         completion:completion];
}
- (void)vrh_dismissViewControllerAnimated:(BOOL)animated
                               completion:(void (^)(void))completion {
    BOOL wasLandscape = VRHIsLandscapeOnly(VRHRequestedMask);
    [self vrh_dismissViewControllerAnimated:animated completion:^{
        if (completion) completion();
        // 退出全屏且没有新的横屏请求接管时转回竖屏。
        if (wasLandscape && VRHIsLandscapeOnly(VRHRequestedMask))
            VRHApplyMask(UIInterfaceOrientationMaskPortrait);
    }];
}
- (UIInterfaceOrientationMask)vrh_supportedInterfaceOrientations {
    if (VRHRequestedMask != 0) return VRHRequestedMask;
    return [self vrh_supportedInterfaceOrientations];
}
- (BOOL)vrh_shouldAutorotate {
    if (VRHRequestedMask != 0) return YES;
    return [self vrh_shouldAutorotate];
}
@end

@interface UIWindowScene (VRH)
- (void)vrh_requestGeometryUpdateWithPreferences:(id)prefs
                                    errorHandler:(void (^)(NSError *))handler;
@end

@implementation UIWindowScene (VRH)
- (void)vrh_requestGeometryUpdateWithPreferences:(id)prefs
                                    errorHandler:(void (^)(NSError *))handler {
    if (!VRHApplying && @available(iOS 16.0, *)) {
        if ([prefs isKindOfClass:UIWindowSceneGeometryPreferencesIOS.class]) {
            UIInterfaceOrientationMask mask =
                ((UIWindowSceneGeometryPreferencesIOS *)prefs)
                    .interfaceOrientations;
            if (VRHIsLandscapeOnly(mask)) {
                // App 要横屏：记录请求并真正执行（原调用照常放行）。
                VRHRequestedMask = UIInterfaceOrientationMaskLandscape;
                dispatch_async(dispatch_get_main_queue(), ^{
                    VRHApplyMask(UIInterfaceOrientationMaskLandscape);
                });
            } else if (VRHIsPortraitOnly(mask) &&
                       VRHIsLandscapeOnly(VRHRequestedMask)) {
                VRHRequestedMask = UIInterfaceOrientationMaskPortrait;
                dispatch_async(dispatch_get_main_queue(), ^{
                    VRHApplyMask(UIInterfaceOrientationMaskPortrait);
                });
            }
        }
    }
    [self vrh_requestGeometryUpdateWithPreferences:prefs
                                      errorHandler:handler];
}
@end

@interface UIDevice (VRH)
- (void)vrh_setValue:(id)value forKey:(NSString *)key;
@end

@implementation UIDevice (VRH)
- (void)vrh_setValue:(id)value forKey:(NSString *)key {
    if ([key isEqualToString:@"orientation"] &&
        [value isKindOfClass:NSNumber.class]) {
        UIInterfaceOrientation o = (UIInterfaceOrientation)[value integerValue];
        if (UIInterfaceOrientationIsLandscape(o))
            VRHApplyMask(UIInterfaceOrientationMaskLandscape);
        else if (o == UIInterfaceOrientationPortrait &&
                 VRHIsLandscapeOnly(VRHRequestedMask))
            VRHApplyMask(UIInterfaceOrientationMaskPortrait);
    }
    [self vrh_setValue:value forKey:key];
}
@end

__attribute__((constructor))
static void VRHInstall(void) {
    @autoreleasepool {
        VRHSwizzle(UIViewController.class,
                   @selector(presentViewController:animated:completion:),
                   @selector(vrh_presentViewController:animated:completion:));
        VRHSwizzle(UIViewController.class,
                   @selector(dismissViewControllerAnimated:completion:),
                   @selector(vrh_dismissViewControllerAnimated:completion:));
        VRHSwizzle(UIViewController.class,
                   @selector(supportedInterfaceOrientations),
                   @selector(vrh_supportedInterfaceOrientations));
        VRHSwizzle(UIViewController.class,
                   @selector(shouldAutorotate),
                   @selector(vrh_shouldAutorotate));
        if (@available(iOS 16.0, *)) {
            VRHSwizzle(UIWindowScene.class,
                       @selector(requestGeometryUpdateWithPreferences:
                                     errorHandler:),
                       @selector(vrh_requestGeometryUpdateWithPreferences:
                                     errorHandler:));
        }
        VRHSwizzle(UIDevice.class,
                   @selector(setValue:forKey:),
                   @selector(vrh_setValue:forKey:));
    }
}
