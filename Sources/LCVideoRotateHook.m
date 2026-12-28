// LCVideoRotateHook — 独立钩子 dylib（不并入三合一主插件）
//
// 问题：LiveContainer 里游客 App 点视频全屏时发出横屏请求，
// LC 的窗口场景不响应，画面全屏了还是竖屏。
//
// 做法：只监听 App 自己发出的旋转/全屏请求，收到横屏请求就
// 把当前窗口场景真正转成横屏，收到竖屏请求/退出全屏再转回。
// 平时不改 App 的方向声明，不强制横屏。
//
// 监听入口（视频 App 常用路全覆盖）：
//  1. UIWindowScene requestGeometryUpdateWithPreferences:（iOS 16+ 正规路）
//  2. presentViewController: 呈现全屏控制器（播放器类名/全屏样式/只支持
//     横屏任一命中即转横屏——很多播放器声明 All 方向，只看声明会漏）
//  3. UIDevice setValue:forKey:@"orientation"（老式强转 hack）
//  4. dismissViewControllerAnimated: 退出全屏时恢复竖屏
// 关键修复：root/top 控制器子类常重写 supportedInterfaceOrientations
// 返回竖屏，只 swizzle UIViewController 基类盖不住子类，系统就拒绝
// 横屏几何请求。apply 时动态给当前控制器链每个类都打上钩子，并钩住
// UIApplication 的 supportedInterfaceOrientationsForWindow: 兜底。
// 生效期间 supportedInterfaceOrientations 返回横屏、shouldAutorotate
// 返回 YES，让系统允许这次旋转；请求结束即恢复 App 原声明。
//
// 安装：LC → Tweaks → 导入本 dylib → 重签。建议只给需要横屏的
// 视频 App 单独启用（长按 App → Tweaks），不要全局装。

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static UIInterfaceOrientationMask VRHRequestedMask = 0; // 0=无请求
static void VRHShowDiag(NSString *msg);
static void VRHManualRotate(BOOL landscape);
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

static NSMutableSet<Class> *VRHHookedClasses(void) {
    static NSMutableSet<Class> *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}

// 给某个控制器类（及其链上每个类）动态打方向钩子，盖住子类重写。
// 用 block IMP 包住原实现，不做 method_exchange，避免动到父类方法表。
static void VRHHookVCClass(Class cls) {
    if (!cls || cls == UIViewController.class) return;
    if (![cls isSubclassOfClass:UIViewController.class]) return;
    NSMutableSet<Class> *set = VRHHookedClasses();
    @synchronized (set) {
        if ([set containsObject:cls]) return;
        [set addObject:cls];
    }
    SEL maskSel = @selector(supportedInterfaceOrientations);
    Method maskMethod = class_getInstanceMethod(cls, maskSel);
    if (maskMethod) {
        IMP orig = method_getImplementation(maskMethod);
        IMP repl = imp_implementationWithBlock(
            ^UIInterfaceOrientationMask(id self) {
                if (VRHRequestedMask != 0) return VRHRequestedMask;
                return ((UIInterfaceOrientationMask (*)(id, SEL))orig)(
                    self, maskSel);
            });
        class_replaceMethod(cls, maskSel, repl,
                            method_getTypeEncoding(maskMethod));
    }
    SEL rotSel = @selector(shouldAutorotate);
    Method rotMethod = class_getInstanceMethod(cls, rotSel);
    if (rotMethod) {
        IMP orig = method_getImplementation(rotMethod);
        IMP repl = imp_implementationWithBlock(^BOOL(id self) {
            if (VRHRequestedMask != 0) return YES;
            return ((BOOL (*)(id, SEL))orig)(self, rotSel);
        });
        class_replaceMethod(cls, rotSel, repl,
                            method_getTypeEncoding(rotMethod));
    }
}

static void VRHHookControllerTree(UIViewController *vc, int depth) {
    if (!vc || depth > 12) return;
    VRHHookVCClass(vc.class);
    for (UIViewController *child in vc.childViewControllers)
        VRHHookControllerTree(child, depth + 1);
    VRHHookControllerTree(vc.presentedViewController, depth + 1);
}

static void VRHHookControllerChain(UIViewController *vc) {
    VRHHookControllerTree(vc, 0);
}

// 把请求真正落到窗口场景上。guard 防自调用递归进 swizzle。
static void VRHApplyMask(UIInterfaceOrientationMask mask) {
    if (VRHIsPortraitOnly(mask)) VRHManualRotate(NO);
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
                VRHHookControllerChain(root);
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
                    errorHandler:^(NSError *error) {
                        // 系统不许编程转屏就手动旋转根视图兜底。
                        if (VRHIsLandscapeOnly(mask))
                            VRHManualRotate(YES);
                    }];
            }
        }
        VRHApplying = NO;
        // 呈现/转场动画期间的几何请求常被系统吞掉，延迟再推两次。
        if (VRHRequestedMask == mask) {
            for (NSNumber *delay in @[@0.35, @0.9]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                    if (VRHRequestedMask != mask) return;
                    VRHApplying = YES;
                    for (UIScene *scene in
                         UIApplication.sharedApplication.connectedScenes) {
                        if (![scene isKindOfClass:UIWindowScene.class]) continue;
                        UIWindowScene *ws = (UIWindowScene *)scene;
                        for (UIWindow *w in ws.windows)
                            VRHHookControllerChain(w.rootViewController);
                        if (@available(iOS 16.0, *)) {
                            UIWindowSceneGeometryPreferencesIOS *prefs =
                                [[UIWindowSceneGeometryPreferencesIOS alloc]
                                    initWithInterfaceOrientations:mask];
                            [ws requestGeometryUpdateWithPreferences:prefs
                                                        errorHandler:nil];
                        }
                    }
                    VRHApplying = NO;
                });
            }
        }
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
    // 全屏播放控制器：只声明横屏、preferred 横屏、全屏呈现样式、
    // 或类名像播放器，任一命中就转横屏。很多播放器声明 All 方向
    // 靠几何请求转屏，只看声明会漏掉、点了全屏还是竖的。
    UIInterfaceOrientationMask mask = vc.supportedInterfaceOrientations;
    UIInterfaceOrientation preferred =
        vc.preferredInterfaceOrientationForPresentation;
    NSString *clsName = NSStringFromClass(vc.class);
    BOOL looksLikePlayer =
        [clsName containsString:@"Player"] ||
        [clsName containsString:@"Fullscreen"] ||
        [clsName containsString:@"FullScreen"] ||
        [clsName containsString:@"Video"] ||
        [clsName containsString:@"AVFullScreen"];
    BOOL fullScreenStyle =
        vc.modalPresentationStyle == UIModalPresentationFullScreen ||
        vc.modalPresentationStyle == UIModalPresentationOverFullScreen;
    VRHHookControllerChain(vc);
    if (VRHIsLandscapeOnly(mask) ||
        UIInterfaceOrientationIsLandscape(preferred) ||
        looksLikePlayer || fullScreenStyle) {
        VRHShowDiag(@"检测到全屏呈现，正在转横屏");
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

@interface UIApplication (VRH)
- (UIInterfaceOrientationMask)vrh_supportedInterfaceOrientationsForWindow:
    (UIWindow *)window;
@end

@implementation UIApplication (VRH)
- (UIInterfaceOrientationMask)vrh_supportedInterfaceOrientationsForWindow:
    (UIWindow *)window {
    if (VRHRequestedMask != 0) return VRHRequestedMask;
    return [self vrh_supportedInterfaceOrientationsForWindow:window];
}
@end

// 系统拒绝编程转屏时（LC 游客场景的窗口模式不允许），手动把根视图
// 旋转 90 度并交换宽高，画面和触摸坐标都随 transform 走，效果等同横屏。
static BOOL VRHManualActive = NO;
static void VRHManualRotate(BOOL landscape) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = nil;
        for (UIScene *scene in
             UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows)
                if (w.isKeyWindow) window = w;
            if (!window)
                window = ((UIWindowScene *)scene).windows.firstObject;
        }
        UIView *view = window.rootViewController.view;
        if (!view) return;
        if (landscape && !VRHManualActive) {
            VRHManualActive = YES;
            CGRect screen = window.bounds;
            view.bounds = CGRectMake(0, 0, screen.size.height,
                                     screen.size.width);
            view.center = CGPointMake(screen.size.width / 2,
                                      screen.size.height / 2);
            view.transform = CGAffineTransformMakeRotation(M_PI_2);
        } else if (!landscape && VRHManualActive) {
            VRHManualActive = NO;
            view.transform = CGAffineTransformIdentity;
            view.bounds = window.bounds;
            view.center = CGPointMake(window.bounds.size.width / 2,
                                      window.bounds.size.height / 2);
        }
        [view setNeedsLayout];
        [view layoutIfNeeded];
    });
}

// 诊断：确认钩子到底有没有被加载进这个 App。加载成功弹一次提示，
// 点全屏触发转屏时再弹一次。没弹=没加载（启用方式不对），
// 只弹第一次=触发没命中，两次都弹但不转=系统拒绝几何请求。
static void VRHShowDiag(NSString *msg) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *top = nil;
        for (UIScene *scene in
             UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.rootViewController) { top = w.rootViewController; break; }
            }
            if (top) break;
        }
        while (top.presentedViewController)
            top = top.presentedViewController;
        if (!top) return;
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"LCVideoRotateHook"
                             message:msg
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好"
            style:UIAlertActionStyleDefault handler:nil]];
        [top presentViewController:alert animated:YES completion:nil];
    });
}

static BOOL VRHLooksLikePlayerClass(Class cls) {
    NSString *n = NSStringFromClass(cls);
    return [n containsString:@"Player"] ||
           [n containsString:@"Fullscreen"] ||
           [n containsString:@"FullScreen"] ||
           [n containsString:@"Video"] ||
           [n containsString:@"AVFullScreen"];
}

// LC 自己的方向锁定钩的是私有 __supportedInterfaceOrientations，
// 系统最终问的也是它，只钩公开方法会被它盖住。一起钩上。
@interface UIViewController (VRHPrivate)
- (UIInterfaceOrientationMask)vrh___supportedInterfaceOrientations;
- (BOOL)vrh_shouldAutorotateToInterfaceOrientation:(NSInteger)orientation;
@end

@implementation UIViewController (VRHPrivate)
- (UIInterfaceOrientationMask)vrh___supportedInterfaceOrientations {
    if (VRHRequestedMask != 0) return VRHRequestedMask;
    return [self vrh___supportedInterfaceOrientations];
}
- (BOOL)vrh_shouldAutorotateToInterfaceOrientation:(NSInteger)orientation {
    if (VRHRequestedMask != 0) return YES;
    return [self vrh_shouldAutorotateToInterfaceOrientation:orientation];
}
@end

@interface UIViewController (VRHChild)
- (UIViewController *)vrh_childForSupportedInterfaceOrientations;
@end

@implementation UIViewController (VRHChild)
- (UIViewController *)vrh_childForSupportedInterfaceOrientations {
    if (VRHRequestedMask != 0) return nil;
    return [self vrh_childForSupportedInterfaceOrientations];
}
@end

@interface UIViewController (VRHDiag)
- (void)vrh_viewDidAppear:(BOOL)animated;
@end

@implementation UIViewController (VRHDiag)
- (void)vrh_viewDidAppear:(BOOL)animated {
    [self vrh_viewDidAppear:animated];
    // 就地全屏（不 present 新控制器）时，播放器控制器出现即转横屏。
    if (VRHLooksLikePlayerClass(self.class) &&
        !VRHIsLandscapeOnly(VRHRequestedMask)) {
        VRHShowDiag(@"检测到播放器出现，正在转横屏");
        VRHApplyMask(UIInterfaceOrientationMaskLandscape);
    }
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
        VRHSwizzle(UIApplication.class,
                   @selector(supportedInterfaceOrientationsForWindow:),
                   @selector(vrh_supportedInterfaceOrientationsForWindow:));
        VRHSwizzle(UIViewController.class,
                   @selector(viewDidAppear:),
                   @selector(vrh_viewDidAppear:));
        VRHSwizzle(UIViewController.class,
                   @selector(childForSupportedInterfaceOrientations),
                   @selector(vrh_childForSupportedInterfaceOrientations));
        VRHSwizzle(UIViewController.class,
                   NSSelectorFromString(@"__supportedInterfaceOrientations"),
                   @selector(vrh___supportedInterfaceOrientations));
        VRHSwizzle(UIViewController.class,
                   @selector(shouldAutorotateToInterfaceOrientation:),
                   @selector(vrh_shouldAutorotateToInterfaceOrientation:));
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            VRHShowDiag(@"旋转钩子已加载进这个 App");
        });
    }
}
