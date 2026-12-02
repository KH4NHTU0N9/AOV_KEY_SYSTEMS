// ios-sdk/Sources/KeyAuthBridge/KTCleanMirror.mm
#import <Foundation/Foundation.h>
#include <TargetConditionals.h>
#include <atomic>
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <time.h>
#include <unistd.h>
#include <zlib.h>

#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

#include "KTCleanMirror.h"
#include "KTYongBridge.h"
#include "fishhook.h"

namespace {

enum KtExtractMode {
    kExtractAll = 0,
    kExtractCoreOnly = 1,
};

static constexpr const char *kMirrorStampPrefix = "v2:";
static constexpr const char *kUnityRelPath = "kgvn.app/Frameworks/UnityFramework.framework/UnityFramework";
static constexpr const char *kFallbackCleanBundleId = "com.garena.game.kgvn";

static std::atomic<bool> sHooksInstalled{false};
static std::atomic<bool> sSwizzlesInstalled{false};
static std::atomic<bool> sMirrorReady{false};
static std::atomic<bool> sInstallStarted{false};
static std::atomic<bool> sPhase2Running{false};
static std::atomic<bool> sPhase2Done{false};

static std::atomic<uintptr_t> sAnogsStart{0};
static std::atomic<uintptr_t> sAnogsEnd{0};
static std::atomic<uintptr_t> sAnortStart{0};
static std::atomic<uintptr_t> sAnortEnd{0};
static std::atomic<uintptr_t> sAovnetStart{0};
static std::atomic<uintptr_t> sAovnetEnd{0};

static pthread_mutex_t sUnityMutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t sUnityCond = PTHREAD_COND_INITIALIZER;

static pthread_mutex_t sCleanDictMutex = PTHREAD_MUTEX_INITIALIZER;
static NSDictionary *sCleanInfoDict = nil;
static NSString *sCleanBundleId = nil;

static char sLiveBundlePath[PATH_MAX] = {0};
static char sMirrorAppDir[PATH_MAX] = {0};

static int (*orig_open)(const char *, int, ...) = nullptr;
static int (*orig_open_nocancel)(const char *, int, ...) = nullptr;
static int (*orig_openat)(int, const char *, int, ...) = nullptr;
static FILE *(*orig_fopen)(const char *, const char *) = nullptr;
static FILE *(*orig_fopen_extsn)(const char *, const char *) = nullptr;
static int (*orig_stat)(const char *, struct stat *) = nullptr;
static int (*orig_lstat)(const char *, struct stat *) = nullptr;
static int (*orig_fstatat)(int, const char *, struct stat *, int) = nullptr;
static int (*orig_access)(const char *, int) = nullptr;
static int (*orig_faccessat)(int, const char *, int, int) = nullptr;
static DIR *(*orig_opendir)(const char *) = nullptr;
static uint32_t (*orig_dyld_image_count)(void) = nullptr;
static const struct mach_header *(*orig_dyld_get_image_header)(uint32_t) = nullptr;
static const char *(*orig_dyld_get_image_name)(uint32_t) = nullptr;
static intptr_t (*orig_dyld_get_image_vmaddr_slide)(uint32_t) = nullptr;
static int (*orig_dladdr)(const void *, Dl_info *) = nullptr;
static void *(*orig_dlopen)(const char *, int) = nullptr;

static IMP orig_bundleIdentifier = nullptr;
static IMP orig_infoDictionary = nullptr;
static IMP orig_objectForInfoKey = nullptr;
static IMP orig_pathForResourceType = nullptr;
static IMP orig_pathForResourceTypeDir = nullptr;
static IMP orig_urlForResourceExt = nullptr;
static IMP orig_urlForResourceExtSub = nullptr;
static IMP orig_dictWithContentsOfFile = nullptr;

static inline int kt_raw_open(const char *path, int oflag, mode_t mode = 0) {
    auto fn = orig_open ? orig_open : ::open;
    if (oflag & O_CREAT) {
        return fn(path, oflag, mode);
    }
    return fn(path, oflag);
}

static inline int kt_raw_openat(int fd, const char *path, int oflag, mode_t mode = 0) {
    auto fn = orig_openat ? orig_openat : ::openat;
    if (oflag & O_CREAT) {
        return fn(fd, path, oflag, mode);
    }
    return fn(fd, path, oflag);
}

static inline int kt_raw_stat(const char *path, struct stat *st) {
    return (orig_stat ? orig_stat : ::stat)(path, st);
}

static inline int kt_raw_lstat(const char *path, struct stat *st) {
    return (orig_lstat ? orig_lstat : ::lstat)(path, st);
}

static inline int kt_raw_fstatat(int fd, const char *path, struct stat *st, int flag) {
    return (orig_fstatat ? orig_fstatat : ::fstatat)(fd, path, st, flag);
}

static inline int kt_raw_access(const char *path, int amode) {
    return (orig_access ? orig_access : ::access)(path, amode);
}

static inline int kt_raw_faccessat(int fd, const char *path, int amode, int flag) {
    return (orig_faccessat ? orig_faccessat : ::faccessat)(fd, path, amode, flag);
}

static inline FILE *kt_raw_fopen(const char *path, const char *mode) {
    return (orig_fopen ? orig_fopen : ::fopen)(path, mode);
}

static inline DIR *kt_raw_opendir(const char *path) {
    return (orig_opendir ? orig_opendir : ::opendir)(path);
}

static inline void *kt_raw_dlopen(const char *path, int mode) {
    return (orig_dlopen ? orig_dlopen : ::dlopen)(path, mode);
}

static inline uintptr_t kt_strip_addr(const void *ptr) {
#if __has_feature(ptrauth_calls)
    return reinterpret_cast<uintptr_t>(ptrauth_strip(const_cast<void *>(ptr), ptrauth_key_return_address));
#else
    return reinterpret_cast<uintptr_t>(ptr);
#endif
}

static void kt_on_image_added(const struct mach_header *mh, intptr_t slide) {
    if (!mh || mh->magic != MH_MAGIC_64) return;

    const char *imageName = nullptr;
    uint32_t count = orig_dyld_image_count ? orig_dyld_image_count() : _dyld_image_count();
    for (uint32_t i = 0; i < count; ++i) {
        const struct mach_header *hdr = orig_dyld_get_image_header ? orig_dyld_get_image_header(i) : _dyld_get_image_header(i);
        if (hdr == mh) {
            imageName = orig_dyld_get_image_name ? orig_dyld_get_image_name(i) : _dyld_get_image_name(i);
            break;
        }
    }
    if (!imageName) return;

    bool isAnogs = (strstr(imageName, "anogs.framework/anogs") != nullptr);
    bool isAnort = (strstr(imageName, "anort.framework/anort") != nullptr);
    bool isAovnet = (strstr(imageName, "aovnet.framework/aovnet") != nullptr);
    if (!isAnogs && !isAnort && !isAovnet) return;

    const auto *mh64 = reinterpret_cast<const struct mach_header_64 *>(mh);
    const uint8_t *cmdPtr = reinterpret_cast<const uint8_t *>(mh64 + 1);
    const uint8_t *cmdEnd = cmdPtr + mh64->sizeofcmds;
    if (cmdEnd < cmdPtr) return;

    for (uint32_t c = 0; c < mh64->ncmds; ++c) {
        if (cmdPtr + sizeof(struct load_command) > cmdEnd) break;
        const auto *lc = reinterpret_cast<const struct load_command *>(cmdPtr);
        if (lc->cmdsize < sizeof(struct load_command) || cmdPtr + lc->cmdsize > cmdEnd) break;
        if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            const auto *seg = reinterpret_cast<const struct segment_command_64 *>(cmdPtr);
            if (strncmp(seg->segname, "__TEXT", 16) == 0) {
                uintptr_t start = static_cast<uintptr_t>(seg->vmaddr + slide);
                uintptr_t end = start + static_cast<uintptr_t>(seg->vmsize);
                if (isAnogs) {
                    sAnogsStart.store(start, std::memory_order_release);
                    sAnogsEnd.store(end, std::memory_order_release);
                } else if (isAnort) {
                    sAnortStart.store(start, std::memory_order_release);
                    sAnortEnd.store(end, std::memory_order_release);
                } else if (isAovnet) {
                    sAovnetStart.store(start, std::memory_order_release);
                    sAovnetEnd.store(end, std::memory_order_release);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        KTYongBridgeInstallIfNeeded();
                    });
                }
                break;
            }
        }
        cmdPtr += lc->cmdsize;
    }
}

static inline bool kt_is_antitamper_caller(uintptr_t addr) {
    uintptr_t a0 = sAnogsStart.load(std::memory_order_acquire);
    uintptr_t a1 = sAnogsEnd.load(std::memory_order_acquire);
    if (a0 && addr >= a0 && addr < a1) return true;
    uintptr_t r0 = sAnortStart.load(std::memory_order_acquire);
    uintptr_t r1 = sAnortEnd.load(std::memory_order_acquire);
    return (r0 && addr >= r0 && addr < r1);
}

static inline bool kt_is_aovnet_caller(uintptr_t addr) {
    uintptr_t v0 = sAovnetStart.load(std::memory_order_acquire);
    uintptr_t v1 = sAovnetEnd.load(std::memory_order_acquire);
    return (v0 && addr >= v0 && addr < v1);
}

static inline bool kt_is_module_hidden_caller(uintptr_t addr) {
    return kt_is_antitamper_caller(addr) || kt_is_aovnet_caller(addr);
}

static inline bool kt_is_hidden_module_path(const char *path) {
    if (!path) return false;
    return (strstr(path, "KTAOV") != nullptr ||
            strstr(path, "KeyAuthSDK") != nullptr ||
            strstr(path, "Runtime9r53i") != nullptr ||
            strstr(path, "MobileSubstrate") != nullptr ||
            strstr(path, "Cydia") != nullptr ||
            strstr(path, "Frida") != nullptr ||
            strstr(path, "frida") != nullptr ||
            strstr(path, "libsubstitute") != nullptr ||
            strstr(path, "TweakInject") != nullptr ||
            strstr(path, "libhooker") != nullptr ||
            strstr(path, "ElleKit") != nullptr ||
            strstr(path, "SSLKillSwitch") != nullptr);
}

static bool kt_is_readonly_fopen_mode(const char *mode) {
    if (!mode || mode[0] != 'r') return false;
    return strchr(mode, '+') == nullptr;
}

static bool kt_is_data_relative(const char *rel) {
    if (!rel || !rel[0]) return false;
    return (strncmp(rel, "Data/", 5) == 0 || strcmp(rel, "Data") == 0);
}

static bool kt_has_prefix_boundary(const char *rel, const char *prefix, size_t prefixLen) {
    return strncmp(rel, prefix, prefixLen) == 0 && (rel[prefixLen] == '\0' || rel[prefixLen] == '/');
}

static bool kt_is_injected_only_relative(const char *rel) {
    if (!rel || !rel[0]) return false;
    if (strcmp(rel, "AoVCheat.zip") == 0 ||
        strcmp(rel, "embedded.mobileprovision") == 0 ||
        strcmp(rel, "SignedByEsign") == 0 ||
        strcmp(rel, ".Dump_GBLW.txt") == 0 ||
        strcmp(rel, "icon.png") == 0 ||
        strcmp(rel, "icon@2x.png") == 0 ||
        strcmp(rel, "icon@3x.png") == 0) {
        return true;
    }
    return kt_has_prefix_boundary(rel, "Frameworks/KTAOV.framework", 26) ||
           kt_has_prefix_boundary(rel, "Frameworks/KeyAuthSDK.framework", 31) ||
           kt_has_prefix_boundary(rel, "Frameworks/Runtime9r53i.framework", 33);
}

static bool kt_should_skip_relative(const char *rel) {
    return kt_is_data_relative(rel) || kt_is_injected_only_relative(rel);
}

static bool kt_match_bundle_relative(const char *bundlePath, const char *inputPath, const char **outRel) {
    if (!bundlePath || !bundlePath[0] || !inputPath || inputPath[0] != '/') return false;

    const char *candidates[2] = {bundlePath, nullptr};
    if (strncmp(bundlePath, "/private/", 9) == 0) {
        candidates[1] = bundlePath + 8;
    }

    const char *normInput = inputPath;
    if (strncmp(inputPath, "/private/", 9) == 0 && strncmp(bundlePath, "/private/", 9) != 0) {
        normInput = inputPath + 8;
    }

    const char *inputs[2] = {inputPath, normInput};
    for (int ci = 0; ci < 2 && candidates[ci]; ++ci) {
        const char *base = candidates[ci];
        size_t baseLen = strlen(base);
        while (baseLen > 1 && base[baseLen - 1] == '/') --baseLen;
        for (int ii = 0; ii < 2; ++ii) {
            const char *inp = inputs[ii];
            if (strncmp(inp, base, baseLen) != 0) continue;
            char next = inp[baseLen];
            if (next != '\0' && next != '/') continue;
            const char *rel = (next == '/') ? (inp + baseLen + 1) : "";
            while (*rel == '/') ++rel;
            *outRel = rel;
            return true;
        }
    }
    return false;
}

static bool kt_build_abs_at(int dirfd, const char *path, char *fullBuf, size_t fullCap, const char **outPath) {
    if (!path) return false;
    if (path[0] == '/') {
        *outPath = path;
        return true;
    }
    if (dirfd == AT_FDCWD) {
        return false;
    }
    char dirBuf[PATH_MAX];
    if (fcntl(dirfd, F_GETPATH, dirBuf) != 0) {
        return false;
    }
    if (snprintf(fullBuf, fullCap, "%s/%s", dirBuf, path) >= (int)fullCap) {
        return false;
    }
    *outPath = fullBuf;
    return true;
}

static bool kt_should_hide_path_for_caller(const char *absPath, uintptr_t caller) {
    return KTCleanMirrorShouldHidePathForRole(
        sLiveBundlePath,
        absPath,
        kt_is_antitamper_caller(caller),
        kt_is_aovnet_caller(caller)
    );
}

static inline bool kt_is_aovnet_bundle_relative(const char *rel) {
    return rel != nullptr && kt_has_prefix_boundary(rel, "Frameworks/aovnet.framework", 27);
}

static inline bool kt_should_read_live_bundle_path(const char *absPath, uintptr_t caller) {
    if (kt_is_antitamper_caller(caller)) return false;
    if (kt_is_aovnet_caller(caller)) return true;
    if (!absPath || !sLiveBundlePath[0]) return false;
    const char *rel = nullptr;
    if (!kt_match_bundle_relative(sLiveBundlePath, absPath, &rel)) return false;
    return kt_is_aovnet_bundle_relative(rel);
}

static void kt_wait_for_unity_if_needed(const char *path) {
    if (!path || !strstr(path, "UnityFramework.framework")) return;
    if (!atomic_load_explicit(&sPhase2Running, std::memory_order_acquire)) return;
    if (atomic_load_explicit(&sPhase2Done, std::memory_order_acquire)) return;
    if (pthread_main_np() != 0) return;

    pthread_mutex_lock(&sUnityMutex);
    struct timespec ts{};
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += 2;
    ts.tv_nsec += 500000000L;
    if (ts.tv_nsec >= 1000000000L) {
        ts.tv_sec += 1;
        ts.tv_nsec -= 1000000000L;
    }
    while (atomic_load_explicit(&sPhase2Running, std::memory_order_acquire) &&
           !atomic_load_explicit(&sPhase2Done, std::memory_order_acquire)) {
        if (pthread_cond_timedwait(&sUnityCond, &sUnityMutex, &ts) == ETIMEDOUT) {
            break;
        }
    }
    pthread_mutex_unlock(&sUnityMutex);
}

static bool kt_resolve_at(int dirfd, const char *path, uintptr_t caller, char *outPath, size_t outCap) {
    if (!atomic_load_explicit(&sMirrorReady, std::memory_order_acquire) || !path) {
        return false;
    }
    char fullBuf[PATH_MAX];
    const char *candidate = nullptr;
    if (!kt_build_abs_at(dirfd, path, fullBuf, sizeof(fullBuf), &candidate)) {
        return false;
    }
    if (kt_should_read_live_bundle_path(candidate, caller)) {
        return false;
    }
    kt_wait_for_unity_if_needed(candidate);
    return KTCleanMirrorResolvePath(sLiveBundlePath, sMirrorAppDir, candidate, outPath, outCap);
}

static bool kt_resolve_dir_mirror(const char *path, uintptr_t caller, char *outDir, size_t outCap) {
    if (!atomic_load_explicit(&sMirrorReady, std::memory_order_acquire) || !path) {
        return false;
    }
    if (kt_should_read_live_bundle_path(path, caller)) {
        return false;
    }
    const char *rel = nullptr;
    if (!kt_match_bundle_relative(sLiveBundlePath, path, &rel)) {
        return false;
    }
    if (kt_should_skip_relative(rel)) {
        return false;
    }
    int n = rel[0] ? snprintf(outDir, outCap, "%s/%s", sMirrorAppDir, rel)
                   : snprintf(outDir, outCap, "%s", sMirrorAppDir);
    if (n <= 0 || static_cast<size_t>(n) >= outCap) {
        return false;
    }
    size_t len = strlen(outDir);
    while (len > 1 && outDir[len - 1] == '/') outDir[--len] = '\0';

    struct stat st{};
    return kt_raw_stat(outDir, &st) == 0 && S_ISDIR(st.st_mode);
}

static bool kt_resolve_visible_dyld_index(uint32_t logicalIdx, uint32_t *outRealIdx, uint32_t *outVisibleCount) {
    uint32_t total = orig_dyld_image_count ? orig_dyld_image_count() : _dyld_image_count();
    uint32_t visible = 0;
    bool found = false;
    uint32_t realFound = 0;
    for (uint32_t i = 0; i < total; ++i) {
        const char *name = orig_dyld_get_image_name ? orig_dyld_get_image_name(i) : _dyld_get_image_name(i);
        if (kt_is_hidden_module_path(name)) {
            continue;
        }
        if (!found && visible == logicalIdx) {
            realFound = i;
            found = true;
        }
        ++visible;
    }
    if (outVisibleCount) *outVisibleCount = visible;
    if (outRealIdx) *outRealIdx = realFound;
    return found;
}

// MARK: - Objective-C NSBundle / NSDictionary Clean Masking

static void kt_load_clean_info_plist_from(const char *mirrorAppDir) {
    if (!mirrorAppDir || !mirrorAppDir[0]) return;
    @autoreleasepool {
        NSString *plistPath = [[NSString stringWithUTF8String:mirrorAppDir] stringByAppendingPathComponent:@"Info.plist"];
        NSData *plistData = [NSData dataWithContentsOfFile:plistPath];
        if (!plistData.length) return;
        id parsed = [NSPropertyListSerialization propertyListWithData:plistData
                                                              options:NSPropertyListImmutable
                                                               format:nil
                                                                error:nil];
        if (![parsed isKindOfClass:[NSDictionary class]]) return;
        NSDictionary *dict = [static_cast<NSDictionary *>(parsed) copy];
        NSString *bid = [dict[@"CFBundleIdentifier"] isKindOfClass:[NSString class]]
                            ? [static_cast<NSString *>(dict[@"CFBundleIdentifier"]) copy]
                            : nil;

        pthread_mutex_lock(&sCleanDictMutex);
        sCleanInfoDict = dict;
        sCleanBundleId = bid;
        pthread_mutex_unlock(&sCleanDictMutex);
    }
}

static NSDictionary *kt_copy_clean_info_dict() {
    pthread_mutex_lock(&sCleanDictMutex);
    NSDictionary *dict = sCleanInfoDict;
    pthread_mutex_unlock(&sCleanDictMutex);
    return dict;
}

static NSString *kt_copy_clean_bundle_id() {
    pthread_mutex_lock(&sCleanDictMutex);
    NSString *bid = sCleanBundleId;
    pthread_mutex_unlock(&sCleanDictMutex);
    return bid;
}

static NSString *kt_hooked_bundleIdentifier(id self, SEL _cmd) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_is_antitamper_caller(caller) && self == [NSBundle mainBundle]) {
        NSString *cleanId = kt_copy_clean_bundle_id();
        if (cleanId.length > 0) return cleanId;
        if (atomic_load_explicit(&sMirrorReady, std::memory_order_acquire)) {
            return [NSString stringWithUTF8String:kFallbackCleanBundleId];
        }
    }
    return ((NSString *(*)(id, SEL))orig_bundleIdentifier)(self, _cmd);
}

static NSDictionary *kt_hooked_infoDictionary(id self, SEL _cmd) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_is_antitamper_caller(caller) && self == [NSBundle mainBundle]) {
        NSDictionary *cleanDict = kt_copy_clean_info_dict();
        if (cleanDict != nil) return cleanDict;
    }
    return ((NSDictionary *(*)(id, SEL))orig_infoDictionary)(self, _cmd);
}

static id kt_hooked_objectForInfoDictionaryKey(id self, SEL _cmd, NSString *key) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_is_antitamper_caller(caller) && self == [NSBundle mainBundle] && key != nil) {
        NSDictionary *cleanDict = kt_copy_clean_info_dict();
        if (cleanDict != nil) return [cleanDict objectForKey:key];
    }
    return ((id(*)(id, SEL, NSString *))orig_objectForInfoKey)(self, _cmd, key);
}

static bool kt_is_aovcheat_zip_resource(NSString *name, NSString *ext, NSString *subpath) {
    if (subpath.length > 0) return false;
    return [name isEqualToString:@"AoVCheat"] && [ext isEqualToString:@"zip"];
}

static bool kt_is_injected_bundle_resource(NSString *name, NSString *ext, NSString *subpath) {
    if (!name.length) return false;
    if (subpath.length == 0) {
        if ([name isEqualToString:@"embedded"] && [ext isEqualToString:@"mobileprovision"]) return true;
        if ([name isEqualToString:@"SignedByEsign"] && ext.length == 0) return true;
        if ([name isEqualToString:@".Dump_GBLW"] && [ext isEqualToString:@"txt"]) return true;
    }
    return ([name isEqualToString:@"KeyAuthSDK"] ||
            [name isEqualToString:@"KTAOV"] ||
            [name isEqualToString:@"Runtime9r53i"]);
}

static NSString *kt_live_aovcheat_zip_path(void) {
    if (!sLiveBundlePath[0]) return nil;
    char zipPath[PATH_MAX];
    int n = snprintf(zipPath, sizeof(zipPath), "%s/AoVCheat.zip", sLiveBundlePath);
    if (n <= 0 || static_cast<size_t>(n) >= sizeof(zipPath)) return nil;
    if (kt_raw_access(zipPath, F_OK) != 0) return nil;
    return [NSString stringWithUTF8String:zipPath];
}

static NSString *kt_intercept_bundle_resource_path(
    id self,
    NSString *name,
    NSString *ext,
    NSString *subpath,
    uintptr_t caller,
    BOOL *handled
) {
    *handled = NO;
    if (self != [NSBundle mainBundle] || !name.length) {
        return nil;
    }
    if (kt_is_aovcheat_zip_resource(name, ext, subpath)) {
        if (kt_is_antitamper_caller(caller)) {
            *handled = YES;
            return nil;
        }
        NSString *livePath = kt_live_aovcheat_zip_path();
        if (livePath != nil) {
            *handled = YES;
            return livePath;
        }
        return nil;
    }
    if (kt_is_module_hidden_caller(caller) && kt_is_injected_bundle_resource(name, ext, subpath)) {
        *handled = YES;
        return nil;
    }
    return nil;
}

static NSString *kt_hooked_pathForResourceType(id self, SEL _cmd, NSString *name, NSString *ext) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    BOOL handled = NO;
    NSString *overridePath = kt_intercept_bundle_resource_path(self, name, ext, nil, caller, &handled);
    if (handled) return overridePath;
    return ((NSString *(*)(id, SEL, NSString *, NSString *))orig_pathForResourceType)(self, _cmd, name, ext);
}

static NSString *kt_hooked_pathForResourceTypeDir(id self, SEL _cmd, NSString *name, NSString *ext, NSString *subpath) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    BOOL handled = NO;
    NSString *overridePath = kt_intercept_bundle_resource_path(self, name, ext, subpath, caller, &handled);
    if (handled) return overridePath;
    return ((NSString *(*)(id, SEL, NSString *, NSString *, NSString *))orig_pathForResourceTypeDir)(self, _cmd, name, ext, subpath);
}

static NSURL *kt_hooked_urlForResourceExt(id self, SEL _cmd, NSString *name, NSString *ext) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    BOOL handled = NO;
    NSString *overridePath = kt_intercept_bundle_resource_path(self, name, ext, nil, caller, &handled);
    if (handled) return overridePath ? [NSURL fileURLWithPath:overridePath] : nil;
    return ((NSURL *(*)(id, SEL, NSString *, NSString *))orig_urlForResourceExt)(self, _cmd, name, ext);
}

static NSURL *kt_hooked_urlForResourceExtSub(id self, SEL _cmd, NSString *name, NSString *ext, NSString *subpath) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    BOOL handled = NO;
    NSString *overridePath = kt_intercept_bundle_resource_path(self, name, ext, subpath, caller, &handled);
    if (handled) return overridePath ? [NSURL fileURLWithPath:overridePath] : nil;
    return ((NSURL *(*)(id, SEL, NSString *, NSString *, NSString *))orig_urlForResourceExtSub)(self, _cmd, name, ext, subpath);
}

static id kt_hooked_dictWithContentsOfFile(id self, SEL _cmd, NSString *path) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    NSString *targetPath = path;
    if (kt_is_antitamper_caller(caller) && path.length > 0 &&
        atomic_load_explicit(&sMirrorReady, std::memory_order_acquire)) {
        const char *fsPath = path.fileSystemRepresentation;
        const char *rel = nullptr;
        if (kt_match_bundle_relative(sLiveBundlePath, fsPath, &rel) && kt_is_injected_only_relative(rel)) {
            return nil;
        }
        char resolved[PATH_MAX];
        if (KTCleanMirrorResolvePath(sLiveBundlePath, sMirrorAppDir, fsPath, resolved, sizeof(resolved))) {
            targetPath = [NSString stringWithUTF8String:resolved] ?: path;
        }
    }
    return ((id(*)(id, SEL, NSString *))orig_dictWithContentsOfFile)(self, _cmd, targetPath);
}

static void kt_install_bundle_swizzles_once() {
    bool expected = false;
    if (!sSwizzlesInstalled.compare_exchange_strong(expected, true)) return;

    Class bundleCls = objc_getClass("NSBundle");
    if (bundleCls) {
        Method mBid = class_getInstanceMethod(bundleCls, @selector(bundleIdentifier));
        if (mBid) {
            orig_bundleIdentifier = method_setImplementation(mBid, (IMP)kt_hooked_bundleIdentifier);
        }
        Method mInfo = class_getInstanceMethod(bundleCls, @selector(infoDictionary));
        if (mInfo) {
            orig_infoDictionary = method_setImplementation(mInfo, (IMP)kt_hooked_infoDictionary);
        }
        Method mKey = class_getInstanceMethod(bundleCls, @selector(objectForInfoDictionaryKey:));
        if (mKey) {
            orig_objectForInfoKey = method_setImplementation(mKey, (IMP)kt_hooked_objectForInfoDictionaryKey);
        }
        Method mPath = class_getInstanceMethod(bundleCls, @selector(pathForResource:ofType:));
        if (mPath) {
            orig_pathForResourceType = method_setImplementation(mPath, (IMP)kt_hooked_pathForResourceType);
        }
        Method mPathDir = class_getInstanceMethod(bundleCls, @selector(pathForResource:ofType:inDirectory:));
        if (mPathDir) {
            orig_pathForResourceTypeDir = method_setImplementation(mPathDir, (IMP)kt_hooked_pathForResourceTypeDir);
        }
        Method mUrl = class_getInstanceMethod(bundleCls, @selector(URLForResource:withExtension:));
        if (mUrl) {
            orig_urlForResourceExt = method_setImplementation(mUrl, (IMP)kt_hooked_urlForResourceExt);
        }
        Method mUrlSub = class_getInstanceMethod(bundleCls, @selector(URLForResource:withExtension:subdirectory:));
        if (mUrlSub) {
            orig_urlForResourceExtSub = method_setImplementation(mUrlSub, (IMP)kt_hooked_urlForResourceExtSub);
        }
    }

    Class dictMeta = objc_getMetaClass("NSDictionary");
    if (dictMeta) {
        Method mDictFile = class_getClassMethod([NSDictionary class], @selector(dictionaryWithContentsOfFile:));
        if (mDictFile) {
            orig_dictWithContentsOfFile = method_setImplementation(mDictFile, (IMP)kt_hooked_dictWithContentsOfFile);
        }
    }
}

// MARK: - Fishhook Replacements

static int hooked_open(const char *path, int oflag, ...) {
    mode_t mode = 0;
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_should_hide_path_for_caller(path, caller)) {
        errno = ENOENT;
        return -1;
    }
    if ((oflag & O_ACCMODE) == O_RDONLY &&
        atomic_load_explicit(&sMirrorReady, std::memory_order_acquire) &&
        !kt_should_read_live_bundle_path(path, caller)) {
        kt_wait_for_unity_if_needed(path);
        char resolved[PATH_MAX];
        if (KTCleanMirrorResolvePath(sLiveBundlePath, sMirrorAppDir, path, resolved, sizeof(resolved))) {
            return kt_raw_open(resolved, oflag, mode);
        }
    }
    return kt_raw_open(path, oflag, mode);
}

static int hooked_open_nocancel(const char *path, int oflag, ...) {
    mode_t mode = 0;
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_should_hide_path_for_caller(path, caller)) {
        errno = ENOENT;
        return -1;
    }
    auto fn = orig_open_nocancel ? orig_open_nocancel : (orig_open ? orig_open : ::open);
    if ((oflag & O_ACCMODE) == O_RDONLY &&
        atomic_load_explicit(&sMirrorReady, std::memory_order_acquire) &&
        !kt_should_read_live_bundle_path(path, caller)) {
        kt_wait_for_unity_if_needed(path);
        char resolved[PATH_MAX];
        if (KTCleanMirrorResolvePath(sLiveBundlePath, sMirrorAppDir, path, resolved, sizeof(resolved))) {
            return (oflag & O_CREAT) ? fn(resolved, oflag, mode) : fn(resolved, oflag);
        }
    }
    return (oflag & O_CREAT) ? fn(path, oflag, mode) : fn(path, oflag);
}

static int hooked_openat(int fd, const char *path, int oflag, ...) {
    mode_t mode = 0;
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    char fullBuf[PATH_MAX];
    const char *absPath = nullptr;
    if (kt_build_abs_at(fd, path, fullBuf, sizeof(fullBuf), &absPath) &&
        kt_should_hide_path_for_caller(absPath, caller)) {
        errno = ENOENT;
        return -1;
    }
    if ((oflag & O_ACCMODE) == O_RDONLY) {
        char resolved[PATH_MAX];
        if (kt_resolve_at(fd, path, caller, resolved, sizeof(resolved))) {
            return kt_raw_openat(AT_FDCWD, resolved, oflag, mode);
        }
    }
    return kt_raw_openat(fd, path, oflag, mode);
}

static FILE *hooked_fopen(const char *path, const char *mode) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_should_hide_path_for_caller(path, caller)) {
        errno = ENOENT;
        return nullptr;
    }
    if (kt_is_readonly_fopen_mode(mode) &&
        atomic_load_explicit(&sMirrorReady, std::memory_order_acquire) &&
        !kt_should_read_live_bundle_path(path, caller)) {
        kt_wait_for_unity_if_needed(path);
        char resolved[PATH_MAX];
        if (KTCleanMirrorResolvePath(sLiveBundlePath, sMirrorAppDir, path, resolved, sizeof(resolved))) {
            return kt_raw_fopen(resolved, mode);
        }
    }
    return kt_raw_fopen(path, mode);
}

static FILE *hooked_fopen_extsn(const char *path, const char *mode) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_should_hide_path_for_caller(path, caller)) {
        errno = ENOENT;
        return nullptr;
    }
    auto fn = orig_fopen_extsn ? orig_fopen_extsn : (orig_fopen ? orig_fopen : ::fopen);
    if (kt_is_readonly_fopen_mode(mode) &&
        atomic_load_explicit(&sMirrorReady, std::memory_order_acquire) &&
        !kt_should_read_live_bundle_path(path, caller)) {
        kt_wait_for_unity_if_needed(path);
        char resolved[PATH_MAX];
        if (KTCleanMirrorResolvePath(sLiveBundlePath, sMirrorAppDir, path, resolved, sizeof(resolved))) {
            return fn(resolved, mode);
        }
    }
    return fn(path, mode);
}

static int hooked_stat(const char *path, struct stat *st) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_should_hide_path_for_caller(path, caller)) {
        errno = ENOENT;
        return -1;
    }
    if (atomic_load_explicit(&sMirrorReady, std::memory_order_acquire) &&
        !kt_should_read_live_bundle_path(path, caller)) {
        kt_wait_for_unity_if_needed(path);
        char resolved[PATH_MAX];
        if (KTCleanMirrorResolvePath(sLiveBundlePath, sMirrorAppDir, path, resolved, sizeof(resolved))) {
            return kt_raw_stat(resolved, st);
        }
    }
    return kt_raw_stat(path, st);
}

static int hooked_lstat(const char *path, struct stat *st) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_should_hide_path_for_caller(path, caller)) {
        errno = ENOENT;
        return -1;
    }
    if (atomic_load_explicit(&sMirrorReady, std::memory_order_acquire) &&
        !kt_should_read_live_bundle_path(path, caller)) {
        kt_wait_for_unity_if_needed(path);
        char resolved[PATH_MAX];
        if (KTCleanMirrorResolvePath(sLiveBundlePath, sMirrorAppDir, path, resolved, sizeof(resolved))) {
            return kt_raw_lstat(resolved, st);
        }
    }
    return kt_raw_lstat(path, st);
}

static int hooked_fstatat(int fd, const char *path, struct stat *st, int flag) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    char fullBuf[PATH_MAX];
    const char *absPath = nullptr;
    if (kt_build_abs_at(fd, path, fullBuf, sizeof(fullBuf), &absPath) &&
        kt_should_hide_path_for_caller(absPath, caller)) {
        errno = ENOENT;
        return -1;
    }
    char resolved[PATH_MAX];
    if (kt_resolve_at(fd, path, caller, resolved, sizeof(resolved))) {
        return kt_raw_fstatat(AT_FDCWD, resolved, st, flag);
    }
    return kt_raw_fstatat(fd, path, st, flag);
}

static int hooked_access(const char *path, int amode) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_should_hide_path_for_caller(path, caller)) {
        errno = ENOENT;
        return -1;
    }
    if ((amode == F_OK || amode == R_OK) &&
        atomic_load_explicit(&sMirrorReady, std::memory_order_acquire) &&
        !kt_should_read_live_bundle_path(path, caller)) {
        kt_wait_for_unity_if_needed(path);
        char resolved[PATH_MAX];
        if (KTCleanMirrorResolvePath(sLiveBundlePath, sMirrorAppDir, path, resolved, sizeof(resolved))) {
            return kt_raw_access(resolved, amode);
        }
    }
    return kt_raw_access(path, amode);
}

static int hooked_faccessat(int fd, const char *path, int amode, int flag) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    char fullBuf[PATH_MAX];
    const char *absPath = nullptr;
    if (kt_build_abs_at(fd, path, fullBuf, sizeof(fullBuf), &absPath) &&
        kt_should_hide_path_for_caller(absPath, caller)) {
        errno = ENOENT;
        return -1;
    }
    if (amode == F_OK || amode == R_OK) {
        char resolved[PATH_MAX];
        if (kt_resolve_at(fd, path, caller, resolved, sizeof(resolved))) {
            return kt_raw_faccessat(AT_FDCWD, resolved, amode, flag);
        }
    }
    return kt_raw_faccessat(fd, path, amode, flag);
}

static DIR *hooked_opendir(const char *path) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_should_hide_path_for_caller(path, caller)) {
        errno = ENOENT;
        return nullptr;
    }
    kt_wait_for_unity_if_needed(path);
    char resolvedDir[PATH_MAX];
    if (kt_resolve_dir_mirror(path, caller, resolvedDir, sizeof(resolvedDir))) {
        return kt_raw_opendir(resolvedDir);
    }
    return kt_raw_opendir(path);
}

static uint32_t hooked_dyld_image_count(void) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_is_module_hidden_caller(caller)) {
        uint32_t visible = 0;
        kt_resolve_visible_dyld_index(UINT32_MAX, nullptr, &visible);
        return visible;
    }
    return orig_dyld_image_count ? orig_dyld_image_count() : _dyld_image_count();
}

static const char *hooked_dyld_get_image_name(uint32_t image_index) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_is_module_hidden_caller(caller)) {
        uint32_t realIdx = 0;
        if (!kt_resolve_visible_dyld_index(image_index, &realIdx, nullptr)) {
            return nullptr;
        }
        return orig_dyld_get_image_name ? orig_dyld_get_image_name(realIdx) : _dyld_get_image_name(realIdx);
    }
    return orig_dyld_get_image_name ? orig_dyld_get_image_name(image_index) : _dyld_get_image_name(image_index);
}

static const struct mach_header *hooked_dyld_get_image_header(uint32_t image_index) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_is_module_hidden_caller(caller)) {
        uint32_t realIdx = 0;
        if (!kt_resolve_visible_dyld_index(image_index, &realIdx, nullptr)) {
            return nullptr;
        }
        return orig_dyld_get_image_header ? orig_dyld_get_image_header(realIdx) : _dyld_get_image_header(realIdx);
    }
    return orig_dyld_get_image_header ? orig_dyld_get_image_header(image_index) : _dyld_get_image_header(image_index);
}

static intptr_t hooked_dyld_get_image_vmaddr_slide(uint32_t image_index) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_is_module_hidden_caller(caller)) {
        uint32_t realIdx = 0;
        if (!kt_resolve_visible_dyld_index(image_index, &realIdx, nullptr)) {
            return 0;
        }
        return orig_dyld_get_image_vmaddr_slide ? orig_dyld_get_image_vmaddr_slide(realIdx)
                                                : _dyld_get_image_vmaddr_slide(realIdx);
    }
    return orig_dyld_get_image_vmaddr_slide ? orig_dyld_get_image_vmaddr_slide(image_index)
                                            : _dyld_get_image_vmaddr_slide(image_index);
}

static int hooked_dladdr(const void *addr, Dl_info *info) {
    int ok = orig_dladdr ? orig_dladdr(addr, info) : dladdr(addr, info);
    if (!ok || !info) return ok;
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_is_module_hidden_caller(caller) && kt_is_hidden_module_path(info->dli_fname)) {
        memset(info, 0, sizeof(*info));
        return 0;
    }
    return ok;
}

static void *hooked_dlopen(const char *path, int mode) {
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (path && kt_is_module_hidden_caller(caller) && kt_is_hidden_module_path(path)) {
        return nullptr;
    }
    return kt_raw_dlopen(path, mode);
}

// MARK: - Pure C Streaming ZIP Reader

static inline uint16_t read_le16(const uint8_t *p) {
    return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
}

static inline uint32_t read_le32(const uint8_t *p) {
    return static_cast<uint32_t>(p[0]) |
           (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

static bool kt_mkdir_p(const char *path, mode_t mode) {
    char tmp[PATH_MAX];
    size_t len = strlcpy(tmp, path, sizeof(tmp));
    if (len == 0 || len >= sizeof(tmp)) return false;
    for (char *p = tmp + 1; *p; ++p) {
        if (*p == '/') {
            *p = '\0';
            if (mkdir(tmp, mode) != 0 && errno != EEXIST) return false;
            *p = '/';
        }
    }
    return (mkdir(tmp, mode) == 0 || errno == EEXIST);
}

static bool kt_is_safe_relpath(const char *name, size_t expectedLen) {
    if (!name || !name[0] || name[0] == '/' || name[0] == '\\') return false;
    if (strlen(name) != expectedLen) return false;
    const char *seg = name;
    while (*seg) {
        const char *slash = strchr(seg, '/');
        size_t len = slash ? static_cast<size_t>(slash - seg) : strlen(seg);
        if (len == 2 && seg[0] == '.' && seg[1] == '.') return false;
        if (strchr(seg, '\\') != nullptr) return false;
        if (!slash) break;
        seg = slash + 1;
    }
    return true;
}

static bool kt_write_all(int fd, const uint8_t *buf, size_t len) {
    size_t written = 0;
    while (written < len) {
        ssize_t n = write(fd, buf + written, len - written);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return false;
        }
        written += static_cast<size_t>(n);
    }
    return true;
}

static bool kt_stream_stored(int srcFd, uint64_t srcOff, uint32_t size, int dstFd) {
    uint8_t buf[65536];
    uint32_t remaining = size;
    uint64_t off = srcOff;
    while (remaining > 0) {
        size_t chunk = remaining > sizeof(buf) ? sizeof(buf) : remaining;
        ssize_t n = pread(srcFd, buf, chunk, static_cast<off_t>(off));
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return false;
        }
        if (!kt_write_all(dstFd, buf, static_cast<size_t>(n))) return false;
        off += static_cast<uint64_t>(n);
        remaining -= static_cast<uint32_t>(n);
    }
    return true;
}

static bool kt_stream_deflated(int srcFd, uint64_t srcOff, uint32_t compSize, int dstFd) {
    uint8_t inBuf[65536];
    uint8_t outBuf[65536];

    z_stream zs;
    memset(&zs, 0, sizeof(zs));
    if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) return false;

    uint32_t remaining = compSize;
    uint64_t off = srcOff;
    bool ok = true;
    int ret = Z_OK;

    while (ret != Z_STREAM_END) {
        if (zs.avail_in == 0 && remaining > 0) {
            size_t chunk = remaining > sizeof(inBuf) ? sizeof(inBuf) : remaining;
            ssize_t n = pread(srcFd, inBuf, chunk, static_cast<off_t>(off));
            if (n <= 0) {
                if (n < 0 && errno == EINTR) continue;
                ok = false;
                break;
            }
            zs.next_in = inBuf;
            zs.avail_in = static_cast<uInt>(n);
            off += static_cast<uint64_t>(n);
            remaining -= static_cast<uint32_t>(n);
        }
        if (zs.avail_in == 0 && remaining == 0) {
            ok = false;
            break;
        }
        do {
            zs.next_out = outBuf;
            zs.avail_out = sizeof(outBuf);
            ret = inflate(&zs, Z_NO_FLUSH);
            if (ret == Z_BUF_ERROR && zs.avail_in == 0 && remaining > 0) {
                ret = Z_OK;
                break;
            }
            if (ret != Z_OK && ret != Z_STREAM_END) {
                ok = false;
                break;
            }
            size_t have = sizeof(outBuf) - zs.avail_out;
            if (have > 0 && !kt_write_all(dstFd, outBuf, have)) {
                ok = false;
                break;
            }
        } while (zs.avail_out == 0 && ret != Z_STREAM_END && ok);

        if (!ok) break;
    }

    inflateEnd(&zs);
    return ok;
}

static bool kt_extract_zip_impl(const char *zipPath, const char *destDir, KtExtractMode mode, const char *onlyEntry) {
    if (!zipPath || !destDir || !zipPath[0] || !destDir[0]) return false;

    int fd = kt_raw_open(zipPath, O_RDONLY);
    if (fd < 0) return false;

    struct stat st{};
    if (fstat(fd, &st) != 0 || st.st_size < 22) {
        close(fd);
        return false;
    }
    uint64_t fileSize = static_cast<uint64_t>(st.st_size);
    size_t scanSize = fileSize > 65557ULL ? 65557ULL : static_cast<size_t>(fileSize);
    uint64_t scanStart = fileSize - scanSize;

    uint8_t *tailBuf = static_cast<uint8_t *>(malloc(scanSize));
    if (!tailBuf) {
        close(fd);
        return false;
    }
    if (pread(fd, tailBuf, scanSize, static_cast<off_t>(scanStart)) != static_cast<ssize_t>(scanSize)) {
        free(tailBuf);
        close(fd);
        return false;
    }

    ssize_t eocdPos = -1;
    for (ssize_t i = static_cast<ssize_t>(scanSize) - 22; i >= 0; --i) {
        if (read_le32(tailBuf + i) == 0x06054b50U) {
            uint16_t cmtLen = read_le16(tailBuf + i + 20);
            if (static_cast<size_t>(i) + 22 + cmtLen == scanSize) {
                eocdPos = i;
                break;
            }
        }
    }
    if (eocdPos < 0) {
        free(tailBuf);
        close(fd);
        return false;
    }

    uint16_t entryCount = read_le16(tailBuf + eocdPos + 10);
    uint32_t cdSize = read_le32(tailBuf + eocdPos + 12);
    uint32_t cdOffset = read_le32(tailBuf + eocdPos + 16);
    free(tailBuf);

    if (static_cast<uint64_t>(cdOffset) + static_cast<uint64_t>(cdSize) > fileSize || cdSize == 0) {
        close(fd);
        return false;
    }

    uint8_t *cdBuf = static_cast<uint8_t *>(malloc(cdSize));
    if (!cdBuf) {
        close(fd);
        return false;
    }
    if (pread(fd, cdBuf, cdSize, static_cast<off_t>(cdOffset)) != static_cast<ssize_t>(cdSize)) {
        free(cdBuf);
        close(fd);
        return false;
    }

    if (!onlyEntry && !kt_mkdir_p(destDir, 0755)) {
        free(cdBuf);
        close(fd);
        return false;
    }

    bool ok = true;
    bool extractedOnly = false;
    bool createdDataDir = false;
    size_t pos = 0;
    for (uint16_t idx = 0; idx < entryCount && pos + 46 <= cdSize; ++idx) {
        if (read_le32(cdBuf + pos) != 0x02014b50U) {
            ok = false;
            break;
        }
        uint16_t method = read_le16(cdBuf + pos + 10);
        uint32_t compSize = read_le32(cdBuf + pos + 20);
        uint32_t uncompSize = read_le32(cdBuf + pos + 24);
        uint16_t nameLen = read_le16(cdBuf + pos + 28);
        uint16_t extraLen = read_le16(cdBuf + pos + 30);
        uint16_t commentLen = read_le16(cdBuf + pos + 32);
        uint32_t extAttr = read_le32(cdBuf + pos + 38);
        uint32_t localOff = read_le32(cdBuf + pos + 42);

        if (pos + 46 + nameLen + extraLen + commentLen > cdSize) {
            ok = false;
            break;
        }

        char relName[PATH_MAX];
        if (nameLen == 0 || nameLen >= sizeof(relName)) {
            pos += 46 + nameLen + extraLen + commentLen;
            continue;
        }
        memcpy(relName, cdBuf + pos + 46, nameLen);
        relName[nameLen] = '\0';
        pos += 46 + nameLen + extraLen + commentLen;

        if (!kt_is_safe_relpath(relName, nameLen)) continue;

        uint16_t unixMode = static_cast<uint16_t>((extAttr >> 16) & 0xFFFF);
        if (S_ISLNK(unixMode)) continue;

        if (onlyEntry) {
            if (strcmp(relName, onlyEntry) != 0) continue;
        } else if (mode == kExtractCoreOnly) {
            if (strncmp(relName, "kgvn.app/Data/", 14) == 0 || strcmp(relName, "kgvn.app/Data") == 0) {
                if (!createdDataDir) {
                    char dataStub[PATH_MAX];
                    if (snprintf(dataStub, sizeof(dataStub), "%s/kgvn.app/Data", destDir) < (int)sizeof(dataStub)) {
                        kt_mkdir_p(dataStub, 0755);
                        createdDataDir = true;
                    }
                }
                continue;
            }
            if (strcmp(relName, kUnityRelPath) == 0) {
                char unityDir[PATH_MAX];
                if (snprintf(unityDir, sizeof(unityDir), "%s/kgvn.app/Frameworks/UnityFramework.framework", destDir) < (int)sizeof(unityDir)) {
                    kt_mkdir_p(unityDir, 0755);
                }
                continue;
            }
        }

        char dstPath[PATH_MAX];
        if (onlyEntry) {
            if (strlcpy(dstPath, destDir, sizeof(dstPath)) >= sizeof(dstPath)) {
                ok = false;
                break;
            }
        } else if (snprintf(dstPath, sizeof(dstPath), "%s/%s", destDir, relName) >= (int)sizeof(dstPath)) {
            ok = false;
            break;
        }

        if (!onlyEntry && relName[nameLen - 1] == '/') {
            if (!kt_mkdir_p(dstPath, 0755)) {
                ok = false;
                break;
            }
            continue;
        }

        char *lastSlash = strrchr(dstPath, '/');
        if (lastSlash) {
            *lastSlash = '\0';
            bool mkOk = kt_mkdir_p(dstPath, 0755);
            *lastSlash = '/';
            if (!mkOk) {
                ok = false;
                break;
            }
        }

        uint8_t lfh[30];
        if (static_cast<uint64_t>(localOff) + 30 > fileSize ||
            pread(fd, lfh, 30, static_cast<off_t>(localOff)) != 30 ||
            read_le32(lfh) != 0x04034b50U) {
            ok = false;
            break;
        }
        uint16_t lNameLen = read_le16(lfh + 26);
        uint16_t lExtraLen = read_le16(lfh + 28);
        uint64_t dataOff = static_cast<uint64_t>(localOff) + 30ULL + lNameLen + lExtraLen;
        if (dataOff + compSize > fileSize || (method == 0 && dataOff + uncompSize > fileSize)) {
            ok = false;
            break;
        }

        mode_t fmode = ((unixMode & 0111) != 0 || strstr(relName, "Frameworks/") != nullptr) ? 0755 : 0644;
        int outFd = kt_raw_open(dstPath, O_WRONLY | O_CREAT | O_TRUNC, fmode);
        if (outFd < 0) {
            ok = false;
            break;
        }

        bool fileOk = false;
        if (method == 0) {
            fileOk = kt_stream_stored(fd, dataOff, uncompSize, outFd);
        } else if (method == 8) {
            fileOk = kt_stream_deflated(fd, dataOff, compSize, outFd);
        }
        close(outFd);
        if (!fileOk) {
            unlink(dstPath);
            ok = false;
            break;
        }
        if (onlyEntry) {
            extractedOnly = true;
            break;
        }
    }

    free(cdBuf);
    close(fd);
    return onlyEntry ? (ok && extractedOnly) : ok;
}

static void kt_install_fishhook_once() {
    bool expected = false;
    if (!sHooksInstalled.compare_exchange_strong(expected, true)) return;

    // Pre-resolve canonical libSystem/dyld implementations via dlsym so orig_* never points
    // to another image's lazy __stub_helper.
    orig_open = reinterpret_cast<decltype(orig_open)>(dlsym(RTLD_DEFAULT, "open"));
    orig_open_nocancel = reinterpret_cast<decltype(orig_open_nocancel)>(dlsym(RTLD_DEFAULT, "open$NOCANCEL"));
    orig_openat = reinterpret_cast<decltype(orig_openat)>(dlsym(RTLD_DEFAULT, "openat"));
    orig_fopen = reinterpret_cast<decltype(orig_fopen)>(dlsym(RTLD_DEFAULT, "fopen"));
    orig_fopen_extsn = reinterpret_cast<decltype(orig_fopen_extsn)>(dlsym(RTLD_DEFAULT, "fopen$DARWIN_EXTSN"));
    orig_stat = reinterpret_cast<decltype(orig_stat)>(dlsym(RTLD_DEFAULT, "stat"));
    orig_lstat = reinterpret_cast<decltype(orig_lstat)>(dlsym(RTLD_DEFAULT, "lstat"));
    orig_fstatat = reinterpret_cast<decltype(orig_fstatat)>(dlsym(RTLD_DEFAULT, "fstatat"));
    orig_access = reinterpret_cast<decltype(orig_access)>(dlsym(RTLD_DEFAULT, "access"));
    orig_faccessat = reinterpret_cast<decltype(orig_faccessat)>(dlsym(RTLD_DEFAULT, "faccessat"));
    orig_opendir = reinterpret_cast<decltype(orig_opendir)>(dlsym(RTLD_DEFAULT, "opendir"));
    orig_dyld_image_count = reinterpret_cast<decltype(orig_dyld_image_count)>(dlsym(RTLD_DEFAULT, "_dyld_image_count"));
    orig_dyld_get_image_header = reinterpret_cast<decltype(orig_dyld_get_image_header)>(dlsym(RTLD_DEFAULT, "_dyld_get_image_header"));
    orig_dyld_get_image_name = reinterpret_cast<decltype(orig_dyld_get_image_name)>(dlsym(RTLD_DEFAULT, "_dyld_get_image_name"));
    orig_dyld_get_image_vmaddr_slide = reinterpret_cast<decltype(orig_dyld_get_image_vmaddr_slide)>(dlsym(RTLD_DEFAULT, "_dyld_get_image_vmaddr_slide"));
    orig_dladdr = reinterpret_cast<decltype(orig_dladdr)>(dlsym(RTLD_DEFAULT, "dladdr"));
    orig_dlopen = reinterpret_cast<decltype(orig_dlopen)>(dlsym(RTLD_DEFAULT, "dlopen"));

    _dyld_register_func_for_add_image(kt_on_image_added);

    struct kt_rebinding rebs[] = {
        {"open", (void *)hooked_open, (void **)&orig_open},
        {"open$NOCANCEL", (void *)hooked_open_nocancel, (void **)&orig_open_nocancel},
        {"openat", (void *)hooked_openat, (void **)&orig_openat},
        {"fopen", (void *)hooked_fopen, (void **)&orig_fopen},
        {"fopen$DARWIN_EXTSN", (void *)hooked_fopen_extsn, (void **)&orig_fopen_extsn},
        {"stat", (void *)hooked_stat, (void **)&orig_stat},
        {"lstat", (void *)hooked_lstat, (void **)&orig_lstat},
        {"fstatat", (void *)hooked_fstatat, (void **)&orig_fstatat},
        {"access", (void *)hooked_access, (void **)&orig_access},
        {"faccessat", (void *)hooked_faccessat, (void **)&orig_faccessat},
        {"opendir", (void *)hooked_opendir, (void **)&orig_opendir},
        {"_dyld_image_count", (void *)hooked_dyld_image_count, (void **)&orig_dyld_image_count},
        {"_dyld_get_image_name", (void *)hooked_dyld_get_image_name, (void **)&orig_dyld_get_image_name},
        {"_dyld_get_image_header", (void *)hooked_dyld_get_image_header, (void **)&orig_dyld_get_image_header},
        {"_dyld_get_image_vmaddr_slide", (void *)hooked_dyld_get_image_vmaddr_slide, (void **)&orig_dyld_get_image_vmaddr_slide},
        {"dladdr", (void *)hooked_dladdr, (void **)&orig_dladdr},
        {"dlopen", (void *)hooked_dlopen, (void **)&orig_dlopen},
    };
    kt_rebind_symbols(rebs, sizeof(rebs) / sizeof(rebs[0]));
    kt_install_bundle_swizzles_once();
}

static void kt_extract_unity_phase2(NSString *zipNs, NSString *mirrorRoot, NSString *mirrorAppDir, NSString *expectedStamp) {
    @autoreleasepool {
        NSString *unityTmp = [mirrorRoot stringByAppendingPathComponent:@"UnityFramework.tmp"];
        NSString *unityDir = [mirrorAppDir stringByAppendingPathComponent:@"Frameworks/UnityFramework.framework"];
        NSString *unityDst = [unityDir stringByAppendingPathComponent:@"UnityFramework"];
        unlink(unityTmp.fileSystemRepresentation);
        kt_mkdir_p(unityDir.fileSystemRepresentation, 0755);

        bool extracted = kt_extract_zip_impl(zipNs.fileSystemRepresentation,
                                             unityTmp.fileSystemRepresentation,
                                             kExtractAll,
                                             kUnityRelPath);
        if (extracted) {
            if (rename(unityTmp.fileSystemRepresentation, unityDst.fileSystemRepresentation) == 0) {
                NSString *markerPath = [mirrorRoot stringByAppendingPathComponent:@".kt_mirror_ready"];
                [expectedStamp writeToFile:markerPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
                pthread_mutex_lock(&sUnityMutex);
                sPhase2Done.store(true, std::memory_order_release);
                sPhase2Running.store(false, std::memory_order_release);
                pthread_cond_broadcast(&sUnityCond);
                pthread_mutex_unlock(&sUnityMutex);
                return;
            }
            unlink(unityTmp.fileSystemRepresentation);
        }

        pthread_mutex_lock(&sUnityMutex);
        sPhase2Running.store(false, std::memory_order_release);
        pthread_cond_broadcast(&sUnityCond);
        pthread_mutex_unlock(&sUnityMutex);
    }
}

} // namespace

bool KTCleanMirrorExtractZip(const char *zipPath, const char *destDir) {
    return kt_extract_zip_impl(zipPath, destDir, kExtractAll, nullptr);
}

bool KTCleanMirrorResolvePath(
    const char *bundlePath,
    const char *mirrorAppDir,
    const char *inputPath,
    char *outPath,
    size_t outCap
) {
    if (!bundlePath || !mirrorAppDir || !mirrorAppDir[0] || !inputPath || !outPath || outCap == 0) {
        return false;
    }
    const char *rel = nullptr;
    if (!kt_match_bundle_relative(bundlePath, inputPath, &rel)) {
        return false;
    }
    if (!rel[0] || kt_should_skip_relative(rel)) {
        return false;
    }
    int n = snprintf(outPath, outCap, "%s/%s", mirrorAppDir, rel);
    if (n <= 0 || static_cast<size_t>(n) >= outCap) {
        return false;
    }
    return kt_raw_access(outPath, F_OK) == 0;
}

bool KTCleanMirrorIsReady(void) {
    return sMirrorReady.load(std::memory_order_acquire);
}

bool KTCleanMirrorIsLiveOnlyRelative(const char *rel) {
    return kt_is_aovnet_bundle_relative(rel);
}

bool KTCleanMirrorShouldHidePathForRole(
    const char *bundlePath,
    const char *inputPath,
    bool isAntiTamperCaller,
    bool isAovnetCaller
) {
    if (!bundlePath || !bundlePath[0] || !inputPath) return false;
    if (!isAntiTamperCaller && !isAovnetCaller) return false;
    const char *rel = nullptr;
    if (!kt_match_bundle_relative(bundlePath, inputPath, &rel)) return false;
    if (strcmp(rel, "AoVCheat.zip") == 0) {
        return isAntiTamperCaller;
    }
    return kt_is_injected_only_relative(rel);
}

void KTCleanMirrorInstall(void) {
    bool expected = false;
    if (!sInstallStarted.compare_exchange_strong(expected, true)) return;

    @autoreleasepool {
        NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
        if (bundlePath.length > 0) {
            strlcpy(sLiveBundlePath, bundlePath.fileSystemRepresentation, sizeof(sLiveBundlePath));
        }

        kt_install_fishhook_once();

        if (!sLiveBundlePath[0]) return;
        NSString *zipNs = [NSString stringWithFormat:@"%s/AoVCheat.zip", sLiveBundlePath];
        struct stat zipSt{};
        if (kt_raw_stat(zipNs.fileSystemRepresentation, &zipSt) != 0 || zipSt.st_size < 1024) {
            return;
        }

        NSArray<NSString *> *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        NSString *cacheDir = caches.firstObject;
        if (!cacheDir.length) return;

        NSString *mirrorRoot = [cacheDir stringByAppendingPathComponent:@"KTCleanMirror"];
        NSString *mirrorTmp = [cacheDir stringByAppendingPathComponent:@"KTCleanMirror.tmp"];
        NSString *markerPath = [mirrorRoot stringByAppendingPathComponent:@".kt_mirror_ready"];
        NSString *coreMarkerPath = [mirrorRoot stringByAppendingPathComponent:@".kt_core_ready"];
        NSString *appSub = [mirrorRoot stringByAppendingPathComponent:@"kgvn.app"];
        NSString *unitySub = [appSub stringByAppendingPathComponent:@"Frameworks/UnityFramework.framework/UnityFramework"];
        NSString *expectedStamp = [NSString stringWithFormat:@"%s%lld:%ld",
                                   kMirrorStampPrefix,
                                   static_cast<long long>(zipSt.st_size),
                                   static_cast<long>(zipSt.st_mtime)];

        NSString *existingStamp = [NSString stringWithContentsOfFile:markerPath encoding:NSUTF8StringEncoding error:nil];
        if (existingStamp && [existingStamp isEqualToString:expectedStamp] &&
            kt_raw_access(appSub.fileSystemRepresentation, F_OK) == 0 &&
            kt_raw_access(unitySub.fileSystemRepresentation, F_OK) == 0) {
            strlcpy(sMirrorAppDir, appSub.fileSystemRepresentation, sizeof(sMirrorAppDir));
            kt_load_clean_info_plist_from(sMirrorAppDir);
            sPhase2Done.store(true, std::memory_order_release);
            sMirrorReady.store(true, std::memory_order_release);
            return;
        }

        NSString *existingCoreStamp = [NSString stringWithContentsOfFile:coreMarkerPath encoding:NSUTF8StringEncoding error:nil];
        if (existingCoreStamp && [existingCoreStamp isEqualToString:expectedStamp] &&
            kt_raw_access(appSub.fileSystemRepresentation, F_OK) == 0) {
            strlcpy(sMirrorAppDir, appSub.fileSystemRepresentation, sizeof(sMirrorAppDir));
            kt_load_clean_info_plist_from(sMirrorAppDir);
            sMirrorReady.store(true, std::memory_order_release);
            sPhase2Running.store(true, std::memory_order_release);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
                kt_extract_unity_phase2(zipNs, mirrorRoot, appSub, expectedStamp);
            });
            return;
        }

        struct statvfs vfs{};
        if (statvfs(cacheDir.fileSystemRepresentation, &vfs) == 0) {
            uint64_t avail = static_cast<uint64_t>(vfs.f_bavail) * static_cast<uint64_t>(vfs.f_frsize);
            // Data/ is skipped (identical to live IPA), leaving ~284 MB uncompressed for core + UnityFramework.
            constexpr uint64_t kNeededBytes = 320ULL * 1024ULL * 1024ULL;
            if (avail < kNeededBytes) {
                return;
            }
        }

        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:mirrorTmp error:nil];

        // Phase 1 (synchronous, ~43 MB core metadata + anogs/anort/kgvn): ready before anti-tamper launches.
        if (!kt_extract_zip_impl(zipNs.fileSystemRepresentation,
                                 mirrorTmp.fileSystemRepresentation,
                                 kExtractCoreOnly,
                                 nullptr)) {
            [fm removeItemAtPath:mirrorTmp error:nil];
            return;
        }

        NSString *tmpAppDir = [mirrorTmp stringByAppendingPathComponent:@"kgvn.app"];
        if (kt_raw_access(tmpAppDir.fileSystemRepresentation, F_OK) != 0) {
            [fm removeItemAtPath:mirrorTmp error:nil];
            return;
        }

        NSString *tmpCoreMarker = [mirrorTmp stringByAppendingPathComponent:@".kt_core_ready"];
        [expectedStamp writeToFile:tmpCoreMarker atomically:YES encoding:NSUTF8StringEncoding error:nil];

        [fm removeItemAtPath:mirrorRoot error:nil];
        if (rename(mirrorTmp.fileSystemRepresentation, mirrorRoot.fileSystemRepresentation) != 0) {
            [fm removeItemAtPath:mirrorTmp error:nil];
            return;
        }

        strlcpy(sMirrorAppDir, appSub.fileSystemRepresentation, sizeof(sMirrorAppDir));
        kt_load_clean_info_plist_from(sMirrorAppDir);
        sMirrorReady.store(true, std::memory_order_release);

        // Phase 2 (background QOS_CLASS_USER_INTERACTIVE): extract clean UnityFramework (~240 MB).
        sPhase2Running.store(true, std::memory_order_release);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            kt_extract_unity_phase2(zipNs, mirrorRoot, appSub, expectedStamp);
        });
    }
}
