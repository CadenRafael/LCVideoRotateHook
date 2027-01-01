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
#import <objc/message.h>

static UIInterfaceOrientationMask VRHRequestedMask = 0; // 0=无请求
static void VRHManualRotate(BOOL landscape);
static BOOL VRHManualActive = NO;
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


// ============ 底层：直接改场景 settings（LC 旋转锁定同款机制）============
// LC 自己的旋转锁定不是靠几何请求，而是钩 FBSSceneParameters 的
// initWithXPCDictionary:，把 settings + clientSettings 的
// interfaceOrientation 改写后系统才真正转。游客窗口模式下
// requestGeometryUpdate 会被系统拒绝（"当前窗口模式不允许以编程方式
// 更改界面方向"），所以这里走同一条底层路：
//  1. 钩住 FBSSceneParameters，每次场景参数下发都盖上目标方向，
//     防止系统用竖屏参数把横屏盖回去；
//  2. 请求当下直接改活场景的 settings/clientSettings 并提交更新。
static UIInterfaceOrientation VRHTargetOrientation(void) {
    if (VRHIsLandscapeOnly(VRHRequestedMask))
        return UIInterfaceOrientationLandscapeRight;
    if (VRHIsPortraitOnly(VRHRequestedMask))
        return UIInterfaceOrientationPortrait;
    return UIInterfaceOrientationUnknown;
}

static void VRHStampSettings(id settings, UIInterfaceOrientation o) {
    if (!settings || o == UIInterfaceOrientationUnknown) return;
    if ([settings respondsToSelector:@selector(setInterfaceOrientation:)])
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(
            settings, @selector(setInterfaceOrientation:), o);
    if ([settings respondsToSelector:@selector(setDeviceOrientation:)]) {
        UIDeviceOrientation d = (o == UIInterfaceOrientationLandscapeRight)
            ? UIDeviceOrientationLandscapeLeft
            : UIDeviceOrientationPortrait;
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(
            settings, @selector(setDeviceOrientation:), d);
    }
}

// 给一份场景参数（FBSSceneParameters）盖方向章。
static void VRHStampParameters(id params) {
    UIInterfaceOrientation o = VRHTargetOrientation();
    if (!params || o == UIInterfaceOrientationUnknown) return;
    if ([params respondsToSelector:@selector(settings)] &&
        [params respondsToSelector:@selector(setSettings:)]) {
        id settings = [((id (*)(id, SEL))objc_msgSend)(
            params, @selector(settings)) mutableCopy];
        if (settings) {
            VRHStampSettings(settings, o);
            ((void (*)(id, SEL, id))objc_msgSend)(
                params, @selector(setSettings:), settings);
        }
    }
    if ([params respondsToSelector:@selector(clientSettings)] &&
        [params respondsToSelector:@selector(setClientSettings:)]) {
        id client = [((id (*)(id, SEL))objc_msgSend)(
            params, @selector(clientSettings)) mutableCopy];
        if (client) {
            VRHStampSettings(client, o);
            ((void (*)(id, SEL, id))objc_msgSend)(
                params, @selector(setClientSettings:), client);
        }
    }
}

// 直接改活场景：拿到 UIWindowScene 背后的 FBSScene，
// 改 settings/clientSettings 后提交。私有选择器逐个试，缺哪个跳哪个。
static void VRHForceSceneOrientation(UIWindowScene *ws) {
    UIInterfaceOrientation o = VRHTargetOrientation();
    if (!ws || o == UIInterfaceOrientationUnknown) return;
    id fbs = nil;
    for (NSString *name in @[@"_FBSScene", @"_scene", @"scene"]) {
        SEL sel = NSSelectorFromString(name);
        if ([ws respondsToSelector:sel]) {
            fbs = ((id (*)(id, SEL))objc_msgSend)(ws, sel);
            if (fbs) break;
        }
    }
    if (!fbs) return;
    if ([fbs respondsToSelector:@selector(settings)]) {
        id settings = [((id (*)(id, SEL))objc_msgSend)(
            fbs, @selector(settings)) mutableCopy];
        if (settings) {
            VRHStampSettings(settings, o);
            SEL upd = @selector(updateSettings:withTransitionContext:);
            SEL updC = @selector(updateSettings:withTransitionContext:completion:);
            if ([fbs respondsToSelector:upd])
                ((void (*)(id, SEL, id, id))objc_msgSend)(fbs, upd, settings, nil);
            else if ([fbs respondsToSelector:updC])
                ((void (*)(id, SEL, id, id, id))objc_msgSend)(
                    fbs, updC, settings, nil, nil);
        }
    }
    // clientSettings 是客户端自己上报的那份，改它最不伤系统状态。
    SEL blockSel = @selector(updateClientSettingsWithBlock:);
    SEL blockSel2 = NSSelectorFromString(@"_updateClientSettingsWithBlock:");
    void (^stamp)(id) = ^(id client) { VRHStampSettings(client, o); };
    if ([fbs respondsToSelector:blockSel])
        ((void (*)(id, SEL, id))objc_msgSend)(fbs, blockSel, stamp);
    else if ([fbs respondsToSelector:blockSel2])
        ((void (*)(id, SEL, id))objc_msgSend)(fbs, blockSel2, stamp);
    else if ([fbs respondsToSelector:@selector(clientSettings)]) {
        id client = [((id (*)(id, SEL))objc_msgSend)(
            fbs, @selector(clientSettings)) mutableCopy];
        if (client) {
            VRHStampSettings(client, o);
            SEL upd = @selector(updateClientSettings:);
            SEL updT = @selector(updateClientSettings:withTransitionContext:);
            if ([fbs respondsToSelector:upd])
                ((void (*)(id, SEL, id))objc_msgSend)(fbs, upd, client);
            else if ([fbs respondsToSelector:updT])
                ((void (*)(id, SEL, id, id))objc_msgSend)(fbs, updT, client, nil);
        }
    }
}

// 场景参数下发钩子：系统每次给游客场景发参数都先过这里，
// 横屏生效期间把方向盖成横屏，竖屏恢复期间盖回竖屏。
@interface NSObject (VRHSceneParams)
- (instancetype)vrh_initWithXPCDictionary:(NSDictionary *)dict;
@end
@implementation NSObject (VRHSceneParams)
- (instancetype)vrh_initWithXPCDictionary:(NSDictionary *)dict {
    id params = [self vrh_initWithXPCDictionary:dict];
    VRHStampParameters(params);
    return params;
}
@end

// UIWindow 私有旋转开关：LC 锁定时强制 YES/YES，这里同款。
@interface UIWindow (VRHAutorotate)
- (void)vrh_setAutorotates:(BOOL)autorotates
    forceUpdateInterfaceOrientation:(BOOL)force;
- (void)vrh_makeKeyAndVisible;
@end
@implementation UIWindow (VRHAutorotate)
- (void)vrh_setAutorotates:(BOOL)autorotates
    forceUpdateInterfaceOrientation:(BOOL)force {
    if (VRHRequestedMask != 0)
        [self vrh_setAutorotates:YES forceUpdateInterfaceOrientation:YES];
    else
        [self vrh_setAutorotates:autorotates
            forceUpdateInterfaceOrientation:force];
}
- (void)vrh_makeKeyAndVisible {
    [self vrh_makeKeyAndVisible];
    // 全屏播放常新建窗口（WKWebView/AVPlayer 全屏窗），
    // 横屏生效期间新窗口一出现就补一次底层强写+兜底检查。
    if (VRHIsLandscapeOnly(VRHRequestedMask)) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!VRHIsLandscapeOnly(VRHRequestedMask)) return;
            if (self.windowScene) VRHForceSceneOrientation(self.windowScene);
        });
    }
}
@end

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
            // 底层路先行：直接改场景 settings（LC 旋转锁定同款），
            // 几何请求只作辅助，游客窗口模式下它常被系统拒绝。
            VRHForceSceneOrientation(ws);
            if (@available(iOS 16.0, *)) {
                UIWindowSceneGeometryPreferencesIOS *prefs =
                    [[UIWindowSceneGeometryPreferencesIOS alloc]
                        initWithInterfaceOrientations:mask];
                [ws requestGeometryUpdateWithPreferences:prefs
                    errorHandler:^(NSError *error) {
                        // 几何被拒不等于没转成，底层强写可能已生效；
                        // 等下面延迟检查确认仍竖屏才手动旋转兜底。
                    }];
            }
        }
        VRHApplying = NO;
        // 呈现/转场动画期间请求常被吞，延迟补推底层强写；
        // 0.9 秒后场景仍没横过来，才手动旋转全部窗口兜底。
        if (VRHRequestedMask == mask) {
            for (NSNumber *delay in @[@0.35, @0.9, @1.6, @2.6]) {
                dispatch_after(
                    dispatch_time(DISPATCH_TIME_NOW,
                                  (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                        if (VRHRequestedMask != mask) return;
                        BOOL stillPortrait = NO;
                        BOOL sceneLandscape = NO;
                        for (UIScene *scene in
                             UIApplication.sharedApplication.connectedScenes) {
                            if (![scene isKindOfClass:UIWindowScene.class])
                                continue;
                            UIWindowScene *ws = (UIWindowScene *)scene;
                            VRHForceSceneOrientation(ws);
                            if (UIInterfaceOrientationIsLandscape(
                                    ws.interfaceOrientation))
                                sceneLandscape = YES;
                            else if (VRHIsLandscapeOnly(mask))
                                stillPortrait = YES;
                        }
                        if (sceneLandscape && VRHManualActive)
                            VRHManualRotate(NO);
                        else if (stillPortrait && !sceneLandscape &&
                                 delay.doubleValue > 1.2)
                            VRHManualRotate(YES);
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

// 底层强写和几何请求都转不动时的最后兜底：手动旋转全部窗口
// （含全屏播放新建的窗口，不只根视图——present 出来的控制器和
// WKWebView 全屏窗都不在根视图里，只转根视图会漏）。
// 窗口 transform 旋转后触摸坐标随之走，效果等同横屏。
static void VRHManualRotate(BOOL landscape) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (landscape == VRHManualActive && landscape) {
            // 已手动横屏时新窗口出现也要补转，不能直接返回。
        } else if (landscape == VRHManualActive) {
            return;
        }
        VRHManualActive = landscape;
        for (UIScene *scene in
             UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            // 场景本身已经横了就别再手动转，避免转过头。
            if (landscape &&
                UIInterfaceOrientationIsLandscape(ws.interfaceOrientation))
                continue;
            for (UIWindow *window in ws.windows) {
                if (window.hidden) continue;
                CGRect screen = ws.coordinateSpace.bounds;
                if (landscape) {
                    if (!CGAffineTransformIsIdentity(window.transform))
                        continue;
                    window.bounds = CGRectMake(0, 0, screen.size.height,
                                               screen.size.width);
                    window.center = CGPointMake(screen.size.width / 2,
                                                screen.size.height / 2);
                    window.transform =
                        CGAffineTransformMakeRotation(M_PI_2);
                } else {
                    window.transform = CGAffineTransformIdentity;
                    window.bounds = screen;
                    window.center = CGPointMake(screen.size.width / 2,
                                                screen.size.height / 2);
                }
                [window setNeedsLayout];
                [window layoutIfNeeded];
            }
        }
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
        // 底层：场景参数盖章（LC 旋转锁定同款入口）。
        Class paramsCls = NSClassFromString(@"FBSSceneParameters");
        if (paramsCls)
            VRHSwizzle(paramsCls,
                       @selector(initWithXPCDictionary:),
                       @selector(vrh_initWithXPCDictionary:));
        VRHSwizzle(UIWindow.class,
                   NSSelectorFromString(
                       @"setAutorotates:forceUpdateInterfaceOrientation:"),
                   @selector(vrh_setAutorotates:
                                 forceUpdateInterfaceOrientation:));
        VRHSwizzle(UIWindow.class,
                   @selector(makeKeyAndVisible),
                   @selector(vrh_makeKeyAndVisible));
    }
}
