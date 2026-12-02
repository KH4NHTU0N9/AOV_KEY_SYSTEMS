// ios-sdk/Sources/KeyAuthBridge/KTYongBridge.m
#import "KTYongBridge.h"
#import <objc/message.h>
#import <objc/runtime.h>
#include <math.h>

static NSLock *sYongLock = nil;
static dispatch_block_t sPendingOpenDone = nil;
static BOOL sDidFireOpenDone = NO;
static BOOL sYongSwizzled = NO;
static BOOL sObserverRegistered = NO;

static void KTInitYongStateOnce(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sYongLock = [[NSLock alloc] init];
    });
}

static BOOL KTQueryGateAuthorized(void) {
    Class gateClass = NSClassFromString(@"KeyAuthGate");
    SEL sel = NSSelectorFromString(@"isLicenseAuthorized");
    if (gateClass && [gateClass respondsToSelector:sel]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(gateClass, sel);
    }
    return NO;
}

static NSString *KTQueryGateString(NSString *selName, NSString *fallback) {
    Class gateClass = NSClassFromString(@"KeyAuthGate");
    SEL sel = NSSelectorFromString(selName);
    if (gateClass && [gateClass respondsToSelector:sel]) {
        NSString *val = ((NSString *(*)(id, SEL))objc_msgSend)(gateClass, sel);
        if ([val isKindOfClass:[NSString class]] && val.length > 0) {
            return val;
        }
    }
    return fallback;
}

static double KTQueryGateExpiryUnix(void) {
    Class gateClass = NSClassFromString(@"KeyAuthGate");
    SEL sel = NSSelectorFromString(@"activeExpirationUnix");
    if (gateClass && [gateClass respondsToSelector:sel]) {
        return ((double (*)(id, SEL))objc_msgSend)(gateClass, sel);
    }
    return 0.0;
}

static void KTFlushPendingYongOpenIfAuthorized(void) {
    KTInitYongStateOnce();
    if (!KTQueryGateAuthorized()) {
        return;
    }

    dispatch_block_t toRun = nil;
    [sYongLock lock];
    if (!sDidFireOpenDone && sPendingOpenDone != nil) {
        toRun = sPendingOpenDone;
        sPendingOpenDone = nil;
        sDidFireOpenDone = YES;
    }
    [sYongLock unlock];

    if (toRun) {
        if ([NSThread isMainThread]) {
            toRun();
        } else {
            dispatch_async(dispatch_get_main_queue(), toRun);
        }
    }
}

static void KTSwizzleMethodBlock(Class cls, NSString *selName, id block) {
    SEL sel = NSSelectorFromString(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m || !block) {
        return;
    }
    IMP newImp = imp_implementationWithBlock(block);
    method_setImplementation(m, newImp);
}

static void KTSwizzleNoOpList(Class cls, NSArray<NSString *> *selNames, NSUInteger arity) {
    id block = nil;
    if (arity == 0) {
        block = ^(__unused id _self) {};
    } else if (arity == 1) {
        block = ^(__unused id _self, __unused id _a1) {};
    } else if (arity == 2) {
        block = ^(__unused id _self, __unused id _a1, __unused id _a2) {};
    } else if (arity == 3) {
        block = ^(__unused id _self, __unused id _a1, __unused id _a2, __unused id _a3) {};
    } else if (arity == 4) {
        block = ^(__unused id _self, __unused id _a1, __unused NSUInteger _a2, __unused BOOL _a3, __unused id _a4) {};
    } else if (arity == 5) {
        block = ^(__unused id _self, __unused id _a1, __unused id _a2, __unused id _a3, __unused id _a4, __unused id _a5) {};
    }
    if (!block) {
        return;
    }
    for (NSString *name in selNames) {
        KTSwizzleMethodBlock(cls, name, block);
    }
}

BOOL KTYongBridgeInstallIfNeeded(void) {
    KTInitYongStateOnce();

    [sYongLock lock];
    if (!sObserverRegistered) {
        sObserverRegistered = YES;
        [[NSNotificationCenter defaultCenter]
            addObserverForName:@"KTKeyAuthDidAuthorizeNotification"
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
                        KTFlushPendingYongOpenIfAuthorized();
                    }];
    }
    if (sYongSwizzled) {
        [sYongLock unlock];
        return YES;
    }

    Class yongCls = NSClassFromString(@"YONG38");
    if (!yongCls) {
        [sYongLock unlock];
        return NO;
    }
    sYongSwizzled = YES;
    [sYongLock unlock];

    KTSwizzleMethodBlock(yongCls, @"open:onErr:", ^(__unused id _self, id doneObj, __unused id errObj) {
        if (!doneObj) {
            return;
        }
        dispatch_block_t copied = [(dispatch_block_t)doneObj copy];
        if (KTQueryGateAuthorized()) {
            [sYongLock lock];
            BOOL alreadyFired = sDidFireOpenDone;
            sDidFireOpenDone = YES;
            sPendingOpenDone = nil;
            [sYongLock unlock];
            if (!alreadyFired) {
                if ([NSThread isMainThread]) {
                    copied();
                } else {
                    dispatch_async(dispatch_get_main_queue(), copied);
                }
            }
            return;
        }

        [sYongLock lock];
        if (!sDidFireOpenDone) {
            sPendingOpenDone = copied;
        }
        [sYongLock unlock];
    });

    KTSwizzleNoOpList(yongCls, @[
        @"_antiCrackStart",
        @"_antiCrackTick",
        @"resumeVerifyFlow",
        @"drop",
        @"markUdidRegistered",
    ], 0);

    KTSwizzleNoOpList(yongCls, @[
        @"_requestACSession:",
        @"_fetchBinding:",
        @"_fetchPkgConfig:",
        @"_syncRealUdid:",
        @"_serverUdidStatus:",
        @"refresh:",
        @"recoverByUdid:",
    ], 1);

    KTSwizzleNoOpList(yongCls, @[
        @"_fetchUdidPair:completion:",
    ], 2);

    KTSwizzleNoOpList(yongCls, @[
        @"_post:body:completion:",
        @"send:done:err:",
        @"_pollUdidPair:attempt:completion:",
    ], 3);

    KTSwizzleNoOpList(yongCls, @[
        @"_verifyOnline:generation:retrySession:completion:",
    ], 4);

    KTSwizzleNoOpList(yongCls, @[
        @"_exchangeACForDevice:package:publicKey:license:completion:",
    ], 5);

    KTSwizzleMethodBlock(yongCls, @"isActivated", ^BOOL(__unused id _self) {
        return KTQueryGateAuthorized();
    });
    KTSwizzleMethodBlock(yongCls, @"udidRegistered", ^BOOL(__unused id _self) {
        return KTQueryGateAuthorized();
    });
    KTSwizzleMethodBlock(yongCls, @"daysLeft", ^NSInteger(__unused id _self) {
        if (!KTQueryGateAuthorized()) {
            return 0;
        }
        double exp = KTQueryGateExpiryUnix();
        double rem = exp - [[NSDate date] timeIntervalSince1970];
        if (rem <= 0.0) {
            return 0;
        }
        return (NSInteger)MAX(1.0, ceil(rem / 86400.0));
    });
    KTSwizzleMethodBlock(yongCls, @"storedKey", ^NSString *(__unused id _self) {
        return KTQueryGateString(@"activeLicenseKey", @"");
    });
    KTSwizzleMethodBlock(yongCls, @"offkey", ^NSString *(__unused id _self) {
        return KTQueryGateString(@"activeLicenseKey", @"");
    });
    KTSwizzleMethodBlock(yongCls, @"deviceId", ^NSString *(__unused id _self) {
        return KTQueryGateString(@"activeDeviceID", @"");
    });
    KTSwizzleMethodBlock(yongCls, @"packageName", ^NSString *(__unused id _self) {
        return @"Liên Quân Mobile";
    });
    KTSwizzleMethodBlock(yongCls, @"expirationDate", ^NSString *(__unused id _self) {
        double exp = KTQueryGateExpiryUnix();
        if (exp <= 0.0) {
            return @"";
        }
        static NSDateFormatter *fmt = nil;
        static dispatch_once_t fmtOnce;
        dispatch_once(&fmtOnce, ^{
            fmt = [[NSDateFormatter alloc] init];
            fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            fmt.dateFormat = @"yyyy-MM-dd HH:mm";
        });
        return [fmt stringFromDate:[NSDate dateWithTimeIntervalSince1970:exp]] ?: @"";
    });

    KTFlushPendingYongOpenIfAuthorized();
    return YES;
}
