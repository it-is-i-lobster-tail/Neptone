// Package main is built with -buildmode=c-archive into NeptoneTLS.xcframework.
//
// It carries NeptoneD's own TLS policy (internal/transport, a verbatim,
// script-synced copy) into the iOS app:
//
//   - NTEnroll performs enrollment trust-order steps 3–5 against the enrollment
//     listener with the server root pinned by its SHA-256 from the QR code.
//   - NTStart runs a loopback HTTP/1.1 proxy on 127.0.0.1 that forwards /v1/
//     requests to configured listeners over the strict mTLS profile, guarded by a
//     per-launch secret (Bearer header or /_t/<token>/ capability path).
//
// The device private key never enters Go: signing calls back into Swift.
// Every export returns JSON; on failure {"error":{kind,message,...}}.
package main

/*
#include <stdlib.h>
#include "neptonetls_callbacks.h"
*/
import "C"

import (
	"context"
	"encoding/json"
	"runtime"
	"sync"
	"time"
	"unsafe"
)

func main() {} // required by c-archive

type signFn = C.nt_sign_fn

var (
	mu        sync.Mutex
	instances = map[int]*proxy{}
	nextID    = 1
)

func respond(out **C.char, v any, f *failure) C.int {
	if f != nil {
		b, _ := json.Marshal(map[string]any{"error": f})
		*out = C.CString(string(b))
		return -1
	}
	b, _ := json.Marshal(v)
	*out = C.CString(string(b))
	return 0
}

// NTEnroll redeems an enrollment code (blocking; call off the main thread).
//
//export NTEnroll
func NTEnroll(reqJSON *C.char, out **C.char) C.int {
	var rq enrollRequest
	if err := json.Unmarshal([]byte(C.GoString(reqJSON)), &rq); err != nil {
		return respond(out, nil, fail("invalid_input", err.Error()))
	}
	res, f := enroll(context.Background(), rq, time.Now)
	return respond(out, res, f)
}

// NTStart starts a loopback proxy for the enrolled device. Returns the handle
// (> 0) or -1.
//
//export NTStart
func NTStart(cfgJSON *C.char, fn C.nt_sign_fn, ctx unsafe.Pointer, out **C.char) C.int {
	var sc startConfig
	if err := json.Unmarshal([]byte(C.GoString(cfgJSON)), &sc); err != nil {
		return respond(out, nil, fail("invalid_input", err.Error()))
	}
	p, res, f := start(sc, fn, ctx, time.Now())
	if f != nil {
		return respond(out, nil, f)
	}
	mu.Lock()
	id := nextID
	nextID++
	instances[id] = p
	mu.Unlock()
	res.Handle = id
	respond(out, res, nil)
	return C.int(id)
}

//export NTStop
func NTStop(h C.int) {
	mu.Lock()
	p := instances[int(h)]
	delete(instances, int(h))
	mu.Unlock()
	if p != nil {
		p.close()
	}
}

//export NTSetMediaPorts
func NTSetMediaPorts(h C.int, audiobooks, music, podcasts C.ushort) {
	mu.Lock()
	p := instances[int(h)]
	mu.Unlock()
	if p != nil {
		p.ports.Store(&mediaPorts{uint16(audiobooks), uint16(music), uint16(podcasts)})
	}
}

//export NTCloseIdle
func NTCloseIdle(h C.int) {
	mu.Lock()
	p := instances[int(h)]
	mu.Unlock()
	if p != nil {
		p.tr.CloseIdleConnections()
	}
}

// verifyRenewalRequest is the input of NTVerifyIssued.
type verifyIssuedRequest struct {
	ChainPEM      string `json:"chain_pem"`
	ServerCAPEM   string `json:"server_ca_pem"`
	PinnedRootPEM string `json:"pinned_root_pem"`
	PublicKey     string `json:"public_key"`
	DeviceURI     string `json:"device_uri"`
	NotAfter      int64  `json:"not_after"`
}

// NTVerifyIssued checks a renewal response: server_ca_pem is byte-identical to
// the pinned root, and the chain is a valid device credential for the new key.
//
//export NTVerifyIssued
func NTVerifyIssued(reqJSON *C.char, out **C.char) C.int {
	var rq verifyIssuedRequest
	if err := json.Unmarshal([]byte(C.GoString(reqJSON)), &rq); err != nil {
		return respond(out, nil, fail("invalid_input", err.Error()))
	}
	return respond(out, map[string]bool{"ok": true}, verifyIssued(rq, time.Now()))
}

//export NTVersion
func NTVersion() *C.char {
	return C.CString("neptonetls " + runtime.Version() + " " + runtime.GOOS + "/" + runtime.GOARCH)
}

//export NTFree
func NTFree(p *C.char) { C.free(unsafe.Pointer(p)) }
