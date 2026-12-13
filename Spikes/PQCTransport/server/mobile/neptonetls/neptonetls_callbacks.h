#ifndef NEPTONETLS_CALLBACKS_H
#define NEPTONETLS_CALLBACKS_H
#include <stddef.h>
#include <stdint.h>

// Signs msg with the device's ML-DSA-65 key (pure ML-DSA, empty context).
// Implemented in Swift (CryptoKit MLDSA65 / SecureEnclave.MLDSA65).
// Returns 0 on success and writes the signature length to *sig_len.
typedef int (*nt_sign_fn)(void *ctx, const uint8_t *msg, size_t msg_len,
                          uint8_t *sig, size_t sig_cap, size_t *sig_len);

static inline int nt_call_sign(nt_sign_fn fn, void *ctx, const uint8_t *msg, size_t msg_len,
                               uint8_t *sig, size_t sig_cap, size_t *sig_len) {
    return fn(ctx, msg, msg_len, sig, sig_cap, sig_len);
}

#endif
