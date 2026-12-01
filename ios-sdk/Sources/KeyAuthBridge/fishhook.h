// ios-sdk/Sources/KeyAuthBridge/include/fishhook.h
// Derived from Facebook fishhook (BSD-3-Clause).
#ifndef KT_FISHHOOK_H
#define KT_FISHHOOK_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

struct kt_rebinding {
    const char *name;
    void *replacement;
    void **replaced;
};

int kt_rebind_symbols(struct kt_rebinding rebindings[], size_t rebindings_nel);

#ifdef __cplusplus
}
#endif

#endif
