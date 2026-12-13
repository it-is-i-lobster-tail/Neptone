package main

/*
#include "neptonetls_callbacks.h"
*/
import "C"

import (
	"crypto"
	"crypto/mldsa"
	"errors"
	"fmt"
	"io"
	"sync/atomic"
	"unsafe"
)

// swiftSigner is the device key as a crypto.Signer. The private key never
// enters Go: each Sign calls back into Swift (SecureEnclave.MLDSA65 or a
// CryptoKit MLDSA65 software key), and the returned signature is verified
// before it can reach the wire.
type swiftSigner struct {
	pub   *mldsa.PublicKey
	fn    C.nt_sign_fn
	ctx   unsafe.Pointer
	count atomic.Int64
	// goSign replaces the Swift callback in Go tests (cgo is unavailable there).
	goSign func(msg []byte) ([]byte, error)
}

func (s *swiftSigner) Public() crypto.PublicKey { return s.pub }

func (s *swiftSigner) Sign(_ io.Reader, msg []byte, opts crypto.SignerOpts) ([]byte, error) {
	if opts != nil && opts.HashFunc() != 0 {
		return nil, errors.New("neptonetls: ML-DSA signer expects the full message (no pre-hash)")
	}
	if o, ok := opts.(*mldsa.Options); ok && o != nil && len(o.Context) != 0 {
		return nil, errors.New("neptonetls: non-empty ML-DSA context not supported")
	}
	if s.fn == nil {
		if s.goSign == nil {
			return nil, errors.New("neptonetls: no signer")
		}
		sig, err := s.goSign(msg)
		if err != nil {
			return nil, err
		}
		if err := mldsa.Verify(s.pub, msg, sig, nil); err != nil {
			return nil, fmt.Errorf("neptonetls: device key signature does not verify: %w", err)
		}
		s.count.Add(1)
		return sig, nil
	}
	sig := make([]byte, mldsa.MLDSA65().SignatureSize()+64)
	var n C.size_t
	var mp *C.uint8_t
	if len(msg) > 0 {
		mp = (*C.uint8_t)(unsafe.Pointer(&msg[0]))
	}
	rc := C.nt_call_sign(s.fn, s.ctx, mp, C.size_t(len(msg)), (*C.uint8_t)(unsafe.Pointer(&sig[0])), C.size_t(len(sig)), &n)
	if rc != 0 || int(n) > len(sig) {
		return nil, fmt.Errorf("neptonetls: device key could not sign (rc=%d)", int(rc))
	}
	sig = sig[:int(n)]
	if err := mldsa.Verify(s.pub, msg, sig, nil); err != nil {
		return nil, fmt.Errorf("neptonetls: device key signature does not verify: %w", err)
	}
	s.count.Add(1)
	return sig, nil
}
