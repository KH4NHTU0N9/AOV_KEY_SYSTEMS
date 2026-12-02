// ios-sdk/Sources/KeyAuthBridge/KeyAuthLoader.m
#import "KeyAuthBridge.h"
#import "KTCleanMirror.h"
#import "KTYongBridge.h"
#import <objc/message.h>
#if __has_include(<UIKit/UIKit.h>)
#import <UIKit/UIKit.h>
#endif

static void KTTriggerInstallHook(void) {
    KTCleanMirrorInstall();
    KTYongBridgeInstallIfNeeded();
    Class gateClass = NSClassFromString(@"KeyAuthGate");
    SEL installSel = NSSelectorFromString(@"installHook");
    if (gateClass && [gateClass respondsToSelector:installSel]) {
        ((void (*)(id, SEL))objc_msgSend)(gateClass, installSel);
    }
}

@implementation KeyAuthLoader

+ (void)load {
    KTTriggerInstallHook();
    dispatch_async(dispatch_get_main_queue(), ^{
        KTYongBridgeInstallIfNeeded();
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        KTYongBridgeInstallIfNeeded();
    });
#if __has_include(<UIKit/UIKit.h>)
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(__unused NSNotification *note) {
                    KTTriggerInstallHook();
                }];
#endif
}

@end
