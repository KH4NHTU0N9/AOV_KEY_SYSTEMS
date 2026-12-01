// ios-sdk/Sources/KeyAuthBridge/KTCleanMirror.mm
#import <Foundation/Foundation.h>
#include <TargetConditionals.h>
#include <atomic>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>
#include <zlib.h>

#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

#include "KTCleanMirror.h"
#include "fishhook.h"

namespace {

static std::atomic<bool> sHooksInstalled{false};
static std::atomic<bool> sMirrorReady{false};
static std::atomic<bool> sInstallStarted{false};

static std::atomic<uintptr_t> sAnogsStart{0};
static std::atomic<uintptr_t> sAnogsEnd{0};
static std::atomic<uintptr_t> sAnortStart{0};
static std::atomic<uintptr_t> sAnortEnd{0};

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
static const char *(*orig_dyld_get_image_name)(uint32_t) = nullptr;
static int (*orig_dladdr)(const void *, Dl_info *) = nullptr;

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
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; ++i) {
        if (_dyld_get_image_header(i) == mh) {
            imageName = orig_dyld_get_image_name ? orig_dyld_get_image_name(i) : _dyld_get_image_name(i);
            break;
        }
    }
    if (!imageName) return;

    bool isAnogs = (strstr(imageName, "anogs.framework/anogs") != nullptr);
    bool isAnort = (strstr(imageName, "anort.framework/anort") != nullptr);
    if (!isAnogs && !isAnort) return;

    const auto *mh64 = reinterpret_cast<const struct mach_header_64 *>(mh);
    const uint8_t *cmdPtr = reinterpret_cast<const uint8_t *>(mh64 + 1);
    for (uint32_t c = 0; c < mh64->ncmds; ++c) {
        const auto *lc = reinterpret_cast<const struct load_command *>(cmdPtr);
        if (lc->cmd == LC_SEGMENT_64) {
            const auto *seg = reinterpret_cast<const struct segment_command_64 *>(cmdPtr);
            if (strncmp(seg->segname, "__TEXT", 16) == 0) {
                uintptr_t start = static_cast<uintptr_t>(seg->vmaddr + slide);
                uintptr_t end = start + static_cast<uintptr_t>(seg->vmsize);
                if (isAnogs) {
                    sAnogsStart.store(start, std::memory_order_release);
                    sAnogsEnd.store(end, std::memory_order_release);
                } else {
                    sAnortStart.store(start, std::memory_order_release);
                    sAnortEnd.store(end, std::memory_order_release);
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

static inline bool kt_is_hidden_module_path(const char *path) {
    if (!path) return false;
    return (strstr(path, "KTAOV") != nullptr ||
            strstr(path, "KeyAuthSDK") != nullptr ||
            strstr(path, "Runtime9r53i") != nullptr ||
            strstr(path, "MobileSubstrate") != nullptr ||
            strstr(path, "Frida") != nullptr);
}

static bool kt_is_readonly_fopen_mode(const char *mode) {
    if (!mode || mode[0] != 'r') return false;
    return strchr(mode, '+') == nullptr;
}

static bool kt_should_skip_relative(const char *rel) {
    if (!rel || !rel[0]) return false;
    if (strncmp(rel, "Data/", 5) == 0 || strcmp(rel, "Data") == 0) return true;
    if (strcmp(rel, "AoVCheat.zip") == 0) return true;
    if (strncmp(rel, "Frameworks/KTAOV.framework", 26) == 0) return true;
    if (strncmp(rel, "Frameworks/KeyAuthSDK.framework", 31) == 0) return true;
    if (strncmp(rel, "Frameworks/Runtime9r53i.framework", 33) == 0) return true;
    return false;
}

static bool kt_match_bundle_relative(const char *bundlePath, const char *inputPath, const char **outRel) {
    if (!bundlePath || !bundlePath[0] || !inputPath || inputPath[0] != '/') return false;

    const char *candidates[2] = {bundlePath, nullptr};
    if (strncmp(bundlePath, "/private/", 9) == 0) {
        candidates[1] = bundlePath + 8; // "/var/..."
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

static bool kt_resolve_at(int dirfd, const char *path, char *outPath, size_t outCap) {
    if (!atomic_load_explicit(&sMirrorReady, std::memory_order_acquire) || !path) {
        return false;
    }
    char fullBuf[PATH_MAX];
    const char *candidate = path;
    if (path[0] != '/') {
        if (dirfd == AT_FDCWD) {
            return false;
        }
        char dirBuf[PATH_MAX];
        if (fcntl(dirfd, F_GETPATH, dirBuf) != 0) {
            return false;
        }
        if (snprintf(fullBuf, sizeof(fullBuf), "%s/%s", dirBuf, path) >= (int)sizeof(fullBuf)) {
            return false;
        }
        candidate = fullBuf;
    }
    return KTCleanMirrorResolvePath(sLiveBundlePath, sMirrorAppDir, candidate, outPath, outCap);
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
    if ((oflag & O_ACCMODE) == O_RDONLY && atomic_load_explicit(&sMirrorReady, std::memory_order_acquire)) {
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
    auto fn = orig_open_nocancel ? orig_open_nocancel : (orig_open ? orig_open : ::open);
    if ((oflag & O_ACCMODE) == O_RDONLY && atomic_load_explicit(&sMirrorReady, std::memory_order_acquire)) {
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
    if ((oflag & O_ACCMODE) == O_RDONLY) {
        char resolved[PATH_MAX];
        if (kt_resolve_at(fd, path, resolved, sizeof(resolved))) {
            return kt_raw_openat(AT_FDCWD, resolved, oflag, mode);
        }
    }
    return kt_raw_openat(fd, path, oflag, mode);
}

static FILE *hooked_fopen(const char *path, const char *mode) {
    if (kt_is_readonly_fopen_mode(mode) && atomic_load_explicit(&sMirrorReady, std::memory_order_acquire)) {
        char resolved[PATH_MAX];
        if (KTCleanMirrorResolvePath(sLiveBundlePath, sMirrorAppDir, path, resolved, sizeof(resolved))) {
            return kt_raw_fopen(resolved, mode);
        }
    }
    return kt_raw_fopen(path, mode);
}

static FILE *hooked_fopen_extsn(const char *path, const char *mode) {
    auto fn = orig_fopen_extsn ? orig_fopen_extsn : (orig_fopen ? orig_fopen : ::fopen);
    if (kt_is_readonly_fopen_mode(mode) && atomic_load_explicit(&sMirrorReady, std::memory_order_acquire)) {
        char resolved[PATH_MAX];
        if (KTCleanMirrorResolvePath(sLiveBundlePath, sMirrorAppDir, path, resolved, sizeof(resolved))) {
            return fn(resolved, mode);
        }
    }
    return fn(path, mode);
}

static int hooked_stat(const char *path, struct stat *st) {
    if (atomic_load_explicit(&sMirrorReady, std::memory_order_acquire)) {
        char resolved[PATH_MAX];
        if (KTCleanMirrorResolvePath(sLiveBundlePath, sMirrorAppDir, path, resolved, sizeof(resolved))) {
            return kt_raw_stat(resolved, st);
        }
    }
    return kt_raw_stat(path, st);
}

static int hooked_lstat(const char *path, struct stat *st) {
    if (atomic_load_explicit(&sMirrorReady, std::memory_order_acquire)) {
        char resolved[PATH_MAX];
        if (KTCleanMirrorResolvePath(sLiveBundlePath, sMirrorAppDir, path, resolved, sizeof(resolved))) {
            return kt_raw_lstat(resolved, st);
        }
    }
    return kt_raw_lstat(path, st);
}

static int hooked_fstatat(int fd, const char *path, struct stat *st, int flag) {
    char resolved[PATH_MAX];
    if (kt_resolve_at(fd, path, resolved, sizeof(resolved))) {
        return kt_raw_fstatat(AT_FDCWD, resolved, st, flag);
    }
    return kt_raw_fstatat(fd, path, st, flag);
}

static int hooked_access(const char *path, int amode) {
    if (amode == F_OK || amode == R_OK) {
        if (atomic_load_explicit(&sMirrorReady, std::memory_order_acquire)) {
            char resolved[PATH_MAX];
            if (KTCleanMirrorResolvePath(sLiveBundlePath, sMirrorAppDir, path, resolved, sizeof(resolved))) {
                return kt_raw_access(resolved, amode);
            }
        }
    }
    return kt_raw_access(path, amode);
}

static int hooked_faccessat(int fd, const char *path, int amode, int flag) {
    if (amode == F_OK || amode == R_OK) {
        char resolved[PATH_MAX];
        if (kt_resolve_at(fd, path, resolved, sizeof(resolved))) {
            return kt_raw_faccessat(AT_FDCWD, resolved, amode, flag);
        }
    }
    return kt_raw_faccessat(fd, path, amode, flag);
}

static const char *hooked_dyld_get_image_name(uint32_t image_index) {
    const char *name = orig_dyld_get_image_name ? orig_dyld_get_image_name(image_index) : _dyld_get_image_name(image_index);
    if (!name) return nullptr;
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_is_antitamper_caller(caller) && kt_is_hidden_module_path(name)) {
        return "/usr/lib/libSystem.B.dylib";
    }
    return name;
}

static int hooked_dladdr(const void *addr, Dl_info *info) {
    int ok = orig_dladdr ? orig_dladdr(addr, info) : dladdr(addr, info);
    if (!ok || !info) return ok;
    uintptr_t caller = kt_strip_addr(__builtin_return_address(0));
    if (kt_is_antitamper_caller(caller) && kt_is_hidden_module_path(info->dli_fname)) {
        info->dli_fname = "/usr/lib/libSystem.B.dylib";
        info->dli_sname = nullptr;
        info->dli_saddr = nullptr;
    }
    return ok;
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

static bool kt_is_safe_relpath(const char *name) {
    if (!name || !name[0] || name[0] == '/' || name[0] == '\\') return false;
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

static void kt_install_fishhook_once() {
    bool expected = false;
    if (!sHooksInstalled.compare_exchange_strong(expected, true)) return;

    // Pre-resolve canonical libSystem implementations via dlsym so orig_* never points
    // to another image's lazy __stub_helper (which would restore that image's GOT/stub on first call).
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
    orig_dyld_get_image_name = reinterpret_cast<decltype(orig_dyld_get_image_name)>(dlsym(RTLD_DEFAULT, "_dyld_get_image_name"));
    orig_dladdr = reinterpret_cast<decltype(orig_dladdr)>(dlsym(RTLD_DEFAULT, "dladdr"));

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
        {"_dyld_get_image_name", (void *)hooked_dyld_get_image_name, (void **)&orig_dyld_get_image_name},
        {"dladdr", (void *)hooked_dladdr, (void **)&orig_dladdr},
    };
    kt_rebind_symbols(rebs, sizeof(rebs) / sizeof(rebs[0]));
}

static void kt_prepare_mirror_async() {
    @autoreleasepool {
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
        NSString *expectedStamp = [NSString stringWithFormat:@"%lld:%ld",
                                   static_cast<long long>(zipSt.st_size),
                                   static_cast<long>(zipSt.st_mtime)];

        NSString *existingStamp = [NSString stringWithContentsOfFile:markerPath encoding:NSUTF8StringEncoding error:nil];
        if (existingStamp && [existingStamp isEqualToString:expectedStamp]) {
            NSString *appSub = [mirrorRoot stringByAppendingPathComponent:@"kgvn.app"];
            if (kt_raw_access(appSub.fileSystemRepresentation, F_OK) == 0) {
                strlcpy(sMirrorAppDir, appSub.fileSystemRepresentation, sizeof(sMirrorAppDir));
                sMirrorReady.store(true, std::memory_order_release);
                return;
            }
        }

        struct statvfs vfs{};
        if (statvfs(cacheDir.fileSystemRepresentation, &vfs) == 0) {
            uint64_t avail = static_cast<uint64_t>(vfs.f_bavail) * static_cast<uint64_t>(vfs.f_frsize);
            uint64_t needed = static_cast<uint64_t>(zipSt.st_size) * 2ULL + (32ULL * 1024ULL * 1024ULL);
            if (avail < needed) {
                return;
            }
        }

        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:mirrorTmp error:nil];

        if (!KTCleanMirrorExtractZip(zipNs.fileSystemRepresentation, mirrorTmp.fileSystemRepresentation)) {
            [fm removeItemAtPath:mirrorTmp error:nil];
            return;
        }

        NSString *tmpAppDir = [mirrorTmp stringByAppendingPathComponent:@"kgvn.app"];
        if (kt_raw_access(tmpAppDir.fileSystemRepresentation, F_OK) != 0) {
            [fm removeItemAtPath:mirrorTmp error:nil];
            return;
        }

        NSString *tmpMarker = [mirrorTmp stringByAppendingPathComponent:@".kt_mirror_ready"];
        [expectedStamp writeToFile:tmpMarker atomically:YES encoding:NSUTF8StringEncoding error:nil];

        [fm removeItemAtPath:mirrorRoot error:nil];
        if (rename(mirrorTmp.fileSystemRepresentation, mirrorRoot.fileSystemRepresentation) == 0) {
            NSString *finalAppDir = [mirrorRoot stringByAppendingPathComponent:@"kgvn.app"];
            strlcpy(sMirrorAppDir, finalAppDir.fileSystemRepresentation, sizeof(sMirrorAppDir));
            sMirrorReady.store(true, std::memory_order_release);
        } else {
            [fm removeItemAtPath:mirrorTmp error:nil];
        }
    }
}

} // namespace

bool KTCleanMirrorExtractZip(const char *zipPath, const char *destDir) {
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

    if (!kt_mkdir_p(destDir, 0755)) {
        free(cdBuf);
        close(fd);
        return false;
    }

    bool ok = true;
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

        if (!kt_is_safe_relpath(relName)) continue;

        uint16_t unixMode = static_cast<uint16_t>((extAttr >> 16) & 0xFFFF);
        if (S_ISLNK(unixMode)) continue;

        char dstPath[PATH_MAX];
        if (snprintf(dstPath, sizeof(dstPath), "%s/%s", destDir, relName) >= (int)sizeof(dstPath)) {
            ok = false;
            break;
        }

        if (relName[nameLen - 1] == '/') {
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
        if (dataOff + compSize > fileSize) {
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
    }

    free(cdBuf);
    close(fd);
    return ok;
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
        if (kt_raw_access(zipNs.fileSystemRepresentation, F_OK) != 0) {
            return;
        }

        // Fast synchronous check if mirror already extracted from a previous launch
        NSArray<NSString *> *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        NSString *cacheDir = caches.firstObject;
        if (cacheDir.length > 0) {
            NSString *mirrorRoot = [cacheDir stringByAppendingPathComponent:@"KTCleanMirror"];
            NSString *markerPath = [mirrorRoot stringByAppendingPathComponent:@".kt_mirror_ready"];
            NSString *appSub = [mirrorRoot stringByAppendingPathComponent:@"kgvn.app"];
            struct stat zipSt{};
            if (kt_raw_stat(zipNs.fileSystemRepresentation, &zipSt) == 0 &&
                kt_raw_access(markerPath.fileSystemRepresentation, F_OK) == 0 &&
                kt_raw_access(appSub.fileSystemRepresentation, F_OK) == 0) {
                NSString *expectedStamp = [NSString stringWithFormat:@"%lld:%ld",
                                           static_cast<long long>(zipSt.st_size),
                                           static_cast<long>(zipSt.st_mtime)];
                NSString *existingStamp = [NSString stringWithContentsOfFile:markerPath encoding:NSUTF8StringEncoding error:nil];
                if (existingStamp && [existingStamp isEqualToString:expectedStamp]) {
                    strlcpy(sMirrorAppDir, appSub.fileSystemRepresentation, sizeof(sMirrorAppDir));
                    sMirrorReady.store(true, std::memory_order_release);
                    return;
                }
            }
        }

        // Extract on background queue so dyld +launch watchdog is never blocked
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            kt_prepare_mirror_async();
        });
    }
}
