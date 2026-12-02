// ios-sdk/Sources/KeyAuthBridge/include/KTCleanMirror.h
#ifndef KT_CLEAN_MIRROR_H
#define KT_CLEAN_MIRROR_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Installs dyld caller-range tracking, fishhook POSIX/dyld redirection, and AoVCheat.zip extraction.
void KTCleanMirrorInstall(void);

/// Returns true once AoVCheat.zip has been verified/extracted and clean-mirror redirection is active.
bool KTCleanMirrorIsReady(void);

/// Returns true when a bundle-relative path must remain anchored to the live bundle for non-antitamper callers.
bool KTCleanMirrorIsLiveOnlyRelative(const char *rel);

/// Returns true when inputPath inside live bundlePath must be hidden (ENOENT) for the given caller role.
bool KTCleanMirrorShouldHidePathForRole(
    const char *bundlePath,
    const char *inputPath,
    bool isAntiTamperCaller,
    bool isAovnetCaller
);

/// Streams a standard ZIP archive safely into destDir (rejecting path traversal).
bool KTCleanMirrorExtractZip(const char *zipPath, const char *destDir);

/// Resolves inputPath inside live bundlePath to clean mirror path under mirrorAppDir if applicable.
bool KTCleanMirrorResolvePath(
    const char *bundlePath,
    const char *mirrorAppDir,
    const char *inputPath,
    char *outPath,
    size_t outCap
);

#ifdef __cplusplus
}
#endif

#endif
