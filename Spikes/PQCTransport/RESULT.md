# Neptone iOS transport spike: results

*Spike branch `wp/transport-spike`, 2026-12-13. Toolchain: Xcode 27.2 (27B52), iPhoneOS/iPhoneSimulator 27.2 SDK, go1.27.5. Simulator: "Neptone • iPhone 13 mini" running iOS 27.2. NeptoneD source: commit `35049b0` (`internal/transport` copied verbatim).*

**Question.** Can an iOS app talk to NeptoneD under its strict transport profile? The profile is:

- TLS 1.3 only.
- Key exchange X25519MLKEM768 only.
- ML-DSA-65 certificate chains on both sides, from distinct private CAs.
- Mutual TLS; the client identity is the URI SAN `urn:neptone:device:<label>`.
- No session tickets, HTTP/1.1, and no fallback to anything weaker.

**Verdict.**

- **Apple's TLS stack cannot do it, on either side.** This was observed, not inferred: iOS 27.2's ClientHello does not offer `mldsa65`.
- **A working path exists and was proven end to end in the simulator:**
  - NeptoneD's own Go TLS client (`internal/transport.Config`, unchanged) is built into an xcframework.
  - The device's ML-DSA-65 key stays in CryptoKit or the Secure Enclave, and Go calls back into Swift to sign.
  - The app reaches it through a loopback HTTP proxy guarded by a token. `URLSession` and `AVPlayer` therefore use plain `http://127.0.0.1` URLs.
- **A second, pure SwiftPM path also completed the strict handshake in the simulator:** swift-nio-ssl 2.38.1 with its vendored BoringSSL. It is the validated plan B.

How sure we are of each claim is marked as follows:

| Label | Meaning |
|---|---|
| **[OBS-SIM]** | Observed here in the iOS 27.2 simulator (or in the swiftc-built host app in the simulator) |
| **[OBS-MAC]** | Observed on this Mac (macOS 27.2) |
| **[DOC]** | Documented by Apple, Go or BoringSSL (URL given) |
| **[SDK]** | Read from the Xcode 27.2 SDK headers or `.swiftinterface` |
| **[ASSUMED]** | Inference, not tested here |

The raw evidence is in `evidence/`:

- `evidence/simulator-tests.txt`: every `SPIKE` line from the final `./run-spike.sh all` run, including server-log excerpts.
- `evidence/hostapp.txt`
- `evidence/nio-probe-simulator.txt`

---

## Q1. System TLS, server side: **FAIL**

### Q1a. URLSession against an ML-DSA-65 server chain: FAIL [OBS-SIM]

The server here is the `probe` listener: ML-DSA-65 chain, any group, client certificate optional. The trust delegate was set to accept anything, so a failure can only come from the TLS stack itself.

What the test saw:

```
URLSession -> FAILED: NSURLErrorDomain -1200 _kCFStreamErrorCodeKey=-9824 _kCFStreamErrorDomainKey=3
  "A TLS error caused the secure connection to fail."
```

The boringssl client log reads `HANDSHAKE_FAILURE_ON_CLIENT_HELLO` / `SSLV3_ALERT_HANDSHAKE_FAILURE` (alert 40).

What the server saw (ClientHello sent by iOS 27.2 URLSession):

```
[probe] ClientHello versions=[0xCACA,TLS 1.3] groups=[GREASE,X25519MLKEM768(0x11ec),X25519,P256,P384,P521]
  sigalgs=[0x0403,0x0804,0x0401,0x0503,0x0805,0x0805,0x0501,0x0806,0x0601,0x0201] alpn=[h2 http/1.1]
[probe] http: TLS handshake error: tls: peer doesn't support any of the certificate's signature algorithms
```

What this means:

- iOS advertises no ML-DSA signature scheme, so 0x0904/0x0905/0x0906 are all absent. The server therefore cannot send an ML-DSA CertificateVerify, and the handshake dies before any trust callback runs.
- The URLSession delegate never received a server-trust challenge.
- This settles the subtlety raised in the brief. Custom trust evaluation cannot help, because the system stack does not speak `mldsa65` in CertificateVerify.

### Q1b. Network.framework `NWConnection` with `sec_protocol_options`: FAIL [OBS-SIM]

- Options used: TLS 1.3 min/max, tickets and resumption off, ALPN `http/1.1`, and a verify block that accepts everything.
- Result: `waiting(-9824: handshake failure)`, and the verify block was never called.
- The server log shows the same ClientHello and the same server-side error as in Q1a.

### Q1c. Does iOS negotiate X25519MLKEM768? Yes. Can it be restricted to that group? No.

Against an ECDSA chain on a server that accepts **only** X25519MLKEM768, URLSession and NWConnection both succeed [OBS-SIM]:

```
[weak-cert] handshake ok version=TLS 1.3 group=X25519MLKEM768(0x11ec)
```

Against a classical server that accepts **only** X25519, URLSession silently falls back and succeeds [OBS-SIM]:

```
URLSession -> SUCCESS ... "tls":{"group":"X25519","version":"TLS 1.3"}
```

There is no API to restrict groups or signature algorithms:

- [SDK] The full `sec_protocol_options_*` set in the iOS 27.2 SDK has setters for ciphersuites, ciphersuite groups, min/max version, verify, challenge, PSK, tickets and ECH. It has nothing for named groups or signature algorithms.
- [SDK] There is no metadata accessor for the negotiated group, so the app cannot even detect a downgrade after the fact. The NWConnection metadata exposes only the version and ciphersuite: `version=0x304 ciphersuite=0x1301`.
- [DOC] Apple documents hybrid ML-KEM as on by default, but only *advertised*, with fallback to classical groups:
  - https://support.apple.com/guide/security/sec100a75d12/web
  - https://support.apple.com/en-gb/122756
  - WWDC25 session 314: https://developer.apple.com/videos/play/wwdc2025/314/

### Q1d. SecTrust with ML-DSA chains: FAIL; our own CryptoKit check: works [OBS-SIM]

- `SecCertificateCreateWithData` parses the ML-DSA leaf.
- `SecCertificateCopyKey` returns `nil`, because there is no SecKey type for ML-DSA.
- `SecTrustEvaluateWithError` with the server CA as the only anchor fails under both `SecPolicyCreateSSL` and `SecPolicyCreateBasicX509`, with:
  `NSOSStatusErrorDomain -67735 "“localhost” certificate is using a broken key size"`
- Our own ML-DSA-65 signature check works on the same bytes: CryptoKit `MLDSA65.PublicKey.isValidSignature` over the TBS data returns **true** (`MLDSAPath.verify`).
- Own path validation is therefore easy to write, but it is moot on the system stack, because the handshake never reaches it.

---

## Q2. System TLS, client side: **FAIL**

**Security.framework has no ML-DSA keys [SDK, OBS-SIM].**

- The iOS 27.2 `kSecAttrKeyType*` set is RSA, EC, ECSECPrimeRandom, and legacy DSA/AES/etc. There are no ML-DSA `SecKeyAlgorithm` values.
- `SecKeyCreateWithData` with a raw ML-DSA-65 public key and type names `ML-DSA-65`, `mldsa65` or `MLDSA65` fails with `OSStatus -50 "Unsupported key type"`.
- The undocumented numeric type `"105"` creates an Ed25519 key, which is irrelevant here.

**PKCS#12 import fails [OBS-SIM].** An OpenSSL 4.1 PKCS#12 containing the ML-DSA-65 key and certificate fails to import:

```
SecPKCS12Import -> OSStatus -26275 "Unable to decode the provided data."
```

**The challenge path cannot work.**

- No `SecIdentity` can be formed for ML-DSA, so `URLCredential(identity:)` and `sec_protocol_options_set_local_identity` cannot be used.
- There is no supported external-signer hook in Security or Network.framework.
- Even with an identity, iOS would still need to negotiate `mldsa65` for the client's CertificateVerify, which it does not offer (Q1a).

**Against the real strict listener [OBS-SIM].**

- Result: `NSURLErrorDomain -1200 [3:-9824]`.
- Server: `tls: peer doesn't support any of the certificate's signature algorithms`.

---

## Q3. Key custody: **PASS** (Secure Enclave hardware backing is device-only)

| Item | Result |
|---|---|
| CryptoKit `MLDSA65` [SDK, OBS-SIM] | Public key 1952 B, signature 3309 B, seed 32 B. Keygen ≈2.5 ms, sign ≈1.0 ms, verify ≈0.55 ms (simulator on M-series Mac). Signing the same message twice gives different signatures (randomized/hedged). An empty context is distinct from a non-empty one. |
| `SecureEnclave.MLDSA65` [SDK] | Present: `SecureEnclave.MLDSA65.PrivateKey(accessControl:authenticationContext:)`, `init(dataRepresentation:)`, `dataRepresentation`, `signature(for:)` and `signature(for:context:)`, all iOS 26.0+. MLDSA87 also exists; there is no MLDSA44. Docs: https://developer.apple.com/documentation/cryptokit/secureenclave/mldsa65/privatekey |
| Secure Enclave in the simulator [OBS-SIM] | **`SecureEnclave.isAvailable == true`, and key creation and signing work.** The blob is 6036 B and the signature verifies. Whether this is backed by hardware or emulated in software cannot be determined here: [ASSUMED] emulated. Access-control and biometry behaviour, and real-SEP performance, are device-only. |
| Go key ↔ CryptoKit interop [OBS-SIM] | neptone-pki's RFC 9881 seed-only PKCS#8 (`OCTET STRING { [0] 32-byte seed }`) loads into `MLDSA65.PrivateKey(seedRepresentation:)`. The derived public key equals the key in the Go-issued certificate. |
| CSR (PKCS#10) from Swift [OBS-SIM] | `CSRBuilder.deviceCSR` produces a 5374 B DER CSR: empty subject, URI SAN in an extensionRequest, ML-DSA-65 signature. It passes Go's `x509.ParseCertificateRequest` + `CheckSignature` running **inside the app process** (xcframework, `NTCheckCSR`) and the server's identical check. The **real `neptone-pki sign`** issued a 5544 B leaf for it, and CryptoKit verifies that leaf against the client CA. A tampered CSR is rejected: `CheckSignature: x509: ML-DSA verification failure`. |
| Keychain persistence [OBS-SIM] | In a hostless XCTest, `SecItemAdd` fails with `-34018` (missing entitlement). In the swiftc-built host app with simulated entitlements, `SecItemAdd` of the SEP blob (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) returns 0. The key is reloaded on the next launch, and `SecureEnclave.MLDSA65.PrivateKey(dataRepresentation:)` restores the same public key. |

---

## Q4. Fallbacks: **(a) prototyped end to end and PASS; (b) handshake-validated and PASS**

### (a) Go transport as an xcframework, with a loopback proxy: **recommended for v1**

**How it is built.**

- `server/mobile/neptonetls` is built with `go build -buildmode=c-archive` for ios/arm64 and for iossimulator/arm64. The simulator slice gets `LC_BUILD_VERSION platform 7` from the cgo objects.
- The two slices are packaged as `build/NeptoneTLS.xcframework` (`run-spike.sh xcframework`, about 6 s).
- `crypto/mldsa` and ML-DSA in `crypto/tls` are new in Go 1.27 [DOC: https://go.dev/doc/go1.27]. Both work on `GOOS=ios`: Go reports `go1.27.5 ios/arm64` from inside the simulator app.

**The TLS policy is NeptoneD's own code.**

- `transport.Config(cert, roots, name, false)` is called unchanged. It enforces TLS 1.3 min/max, `CurvePreferences=[X25519MLKEM768]`, an ML-DSA-65-only own certificate (`cert.SupportedSignatureAlgorithms=[MLDSA65]`), tickets off and `http/1.1`. Its `VerifyConnection` requires an all-ML-DSA-65 server chain, the EKU and the SAN. The ClientHello still lists Go's default signature schemes, but a classical server chain is refused (Q5).

**The key stays in Swift.**

- `tls.Certificate.PrivateKey` is a Go `crypto.Signer`. Its `Sign` method calls a C function pointer implemented in Swift (`nt_sign_fn`), which calls `SecureEnclave.MLDSA65.PrivateKey.signature(for:)`.
- Go re-verifies every returned signature before putting it on the wire.
- Go 1.27 passes the full message with `HashFunc()==0` (pure ML-DSA, empty context), which matches CryptoKit's `signature(for:)` [OBS-SIM].

**How the app talks to it.**

- `NTStart` opens `127.0.0.1:<random port>` with a per-start 256-bit token. Requests authenticate with either `Authorization: Bearer <token>` or a capability path `/_t/<token>/…` (for AVPlayer, which cannot set headers).
- A wrong token gets 403 [OBS-SIM].
- Upstream TLS failures come back as `502` with an `X-Neptone-Transport-Error` header. The app never gets a downgraded connection.

**Numbers (simulator on Mac loopback, so not representative of a phone).**

| Measure | Value |
|---|---|
| `NTStart` | 0.5–0.7 ms |
| Cold first JSON request, including the PQ handshake | 5 ms |
| Warm request on a kept-alive connection | 0.6 ms |
| Go-measured handshake, including the Swift SEP-API signing callback | median 1.3 ms (1.1–1.9 ms) |
| Throughput through Go TLS + loopback hop | 424–508 MB/s |
| Baseline: Apple TLS direct, classic listener | 737–794 MB/s |

**Binary size [OBS-MAC].**

- The stripped c-archive is 9.0 MB.
- A minimal iOS executable linked with `-dead_strip` against it is **+6.9 MB** (49 KB → 6.9 MB), before App Store compression.

**App Store and static-linking notes.**

- Go and its standard library are BSD-licensed, and static linking is fine.
- The archive imports `execve`, `stat`/`fstat`/`fstatat`, `mach_absolute_time` and `sysctl` (from `nm -u`). Expect to declare required-reason APIs (file timestamp, system boot time) in `PrivacyInfo.xcprivacy` [DOC: https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api].
- [ASSUMED, needs a TestFlight upload] App Store processing accepts the Go static library. Old reports of DWARF problems (https://golang.org/issue/31022) are avoided by `-ldflags="-s -w"`.
- Go's iOS port is not "first class" [DOC: https://go.dev/wiki/PortingPolicy, https://go.dev/wiki/MinimumRequirements].

**Startup cost.** The c-archive starts the Go runtime from a load-time constructor. That cost is not separately measured here (`NTStart` itself is under 1 ms). Measure it with Instruments on a device.

**Behaviour when suspended: not testable here.**

- [OBS-SIM] The simulator does **not** suspend background apps. With no audio playing, the host app kept ticking in the background, and `curl` from the Mac still reached the app's proxy after 15 s.
- With audio playing, playback continued in the background (`state=background player.t` advancing) and the proxy answered.
- Real suspension behaviour on iOS, such as listening sockets becoming defunct while suspended, is device-only (see the device script).

### (b) swift-nio-ssl / BoringSSL: **viable plan B** [OBS-SIM, OBS-MAC]

**Support in the vendored BoringSSL.** swift-nio-ssl 2.38.1 vendors a BoringSSL that defines `SSL_SIGN_ML_DSA_65 0x0905` and `SSL_GROUP_X25519_MLKEM768 0x11ec` [SDK of the package; DOC: https://github.com/apple/swift-nio-ssl, https://boringssl.googlesource.com/boringssl/+/HEAD/include/openssl/ssl.h].

**Probe configuration** (`NIOProbe/`):

- `TLSConfiguration` with TLS 1.3 min/max.
- `curves = [.x25519_MLKEM768]`.
- `verifySignatureAlgorithms = signingSignatureAlgorithms = [0x0905]`. This must be set explicitly, because ML-DSA is not in BoringSSL's default verify list.
- `trustRoots = .certificates([server CA])`. Do not use `.default`: on Apple platforms that path goes through SecTrust, which fails on ML-DSA (Q1d).
- The device key as an `NIOSSLCustomPrivateKey` backed by CryptoKit. BoringSSL hands it the full 130-byte message with algorithm `0x0905`.

**Results in the simulator** (and identical on macOS):

```
NIO[strict]    OK in 7.3 ms: {"device":"urn:neptone:device:nio-probe", ... "group":"X25519MLKEM768","version":"TLS 1.3"}
NIO[weak-kex]  FAILED: SSLV3_ALERT_HANDSHAKE_FAILURE      (server: no key exchanges supported by both)
NIO[weak-cert] FAILED: SSLV3_ALERT_HANDSHAKE_FAILURE      (server: peer doesn't support any of the certificate's signature algorithms)
NIO[wrong-ca]  FAILED: CERTIFICATE_VERIFY_FAILED          (server: remote error: tls: bad certificate)
NIO[classic]   FAILED: SSLV3_ALERT_HANDSHAKE_FAILURE
```

**Why it is plan B rather than the primary.**

- NeptoneD's `VerifyConnection` policy would have to be **re-implemented** in Swift, through a custom verification callback: exact EKU, a DNS-only SAN, an ML-DSA-65-only chain, distinct roots. Two implementations of the policy could drift apart.
- We would still need an HTTP/1.1 client (AsyncHTTPClient) and a loopback server (NIOHTTP1) or an `AVAssetResourceLoader` bridge.
- Only the handshake, one request and the refusal matrix were exercised. Binary size was not measured.

**Why it might be preferable later.** It adds no second language runtime and no cgo, and the whole build is SwiftPM. The app-facing API sketched below does not change if the engine is swapped.

### (c) Others

- No other Swift TLS 1.3 stack with ML-DSA was found.
- wolfSSL (C) advertises ML-DSA in TLS 1.3, but has no maintained Swift wrapper (https://www.wolfssl.com/products/wolfcrypt-post-quantum/).
- OpenSSL 3.5+/4.x for iOS would be a C dependency of similar weight to (b), with no advantage over it. Not evaluated.

---

## Q5. Proof through the working path (Go engine, simulator): **PASS**, with codec caveats

**Request and fail-closed tests** (all [OBS-SIM]; quotes are test output and server-log lines):

| Test | Result |
|---|---|
| JSON request (`testQ5a`) | **PASS.** HTTP 200 `{"device":"urn:neptone:device:sim-spike","tls":{"group":"X25519MLKEM768","version":"TLS 1.3","alpn":"http/1.1"}}`. Server log: ClientHello `versions=[TLS 1.3] groups=[X25519MLKEM768(0x11ec)] sigalgs=[MLDSA44,MLDSA65,MLDSA87,PSS…,ECDSA…,Ed25519,…]`. That sigalg list is Go's default offer; `transport.Config` then rejects any non-ML-DSA-65 chain in `VerifyConnection` (see the weak-cert row). Then `handshake ok version=TLS 1.3 group=X25519MLKEM768 server_sig=mldsa65 client_sig=implied-by-key(ML-DSA) verified_chains=1 peer_chain=[{issuer="Neptone client root" sigalg=ML-DSA-65 ids=[urn:neptone:device:sim-spike]}]`. The key was `SecureEnclave.MLDSA65` (simulator). |
| Ranged GET (`testQ5b`) | **PASS.** `bytes=1000-65535` returned 206, `Content-Range: bytes 1000-65535/482693`, and bytes identical to the file. A suffix range `bytes=-100` through the capability URL also returned 206 with correct bytes. |
| Classical KEX offered (`weak-kex`, X25519 only) | **REFUSED.** 502, `remote error: tls: handshake failure`. Server: `no key exchanges supported by both client and server`. The client offered only X25519MLKEM768. |
| Classical chain (`weak-cert`, ECDSA P-256, hybrid KEX) | **REFUSED.** `tls: failed to verify certificate: x509: certificate signed by unknown authority`. |
| Classic everything (ECDSA + X25519, TLS 1.2 allowed) | **REFUSED.** `remote error: tls: handshake failure`. |
| Wrong server CA (ML-DSA chain from an unrelated CA) | **REFUSED.** `x509: certificate signed by unknown authority`. |
| Wrong client credential | **REFUSED in both places.** `NTStart` rejects a certificate that does not match the signer key. When a server-CA leaf is presented as the client certificate, Go's client sends no certificate (the CA doesn't match the server's acceptable list), and the server says `tls: client didn't provide a certificate`, giving a client-side 502 `certificate required`. |
| AVPlayer playback + seek (`testQ5h`) | **PASS.** AAC-LC M4A through `http://127.0.0.1:<port>/_t/<token>/media/aac_lc.m4a`. Reached `timeControlStatus == .playing` at t=0.31. `seek(to: 20.5, tolerance 0)` finished in 41 ms, then playing and advancing (t=22.3). The audio heard after the seek is from the right place (tap check). Server saw AVPlayer's range requests: `bytes=0-1`, `bytes=0-482692`, `bytes=475136-482692` (moov at the tail), `bytes=21630-475135`. |
| AVPlayer, all 10 formats through the transport (`testQ5i`) | All play and complete a zero-tolerance seek. Accuracy varies by format; see the codec matrix. |
| 200 MB download, client interruption + resume (`testQ5j`) | **PASS.** `URLSessionDownloadTask` cancelled at 80 MB with resume data (8179 B). `downloadTask(withResumeData:)` sent `Range: bytes=83984384-` and `If-Range: "large-209715200-v1"`, then completed 209,715,200 B with **sha256 match**. |
| 200 MB download, **upstream connection loss** at 120 MB (`testQ5m`) | **PASS.** The server aborted the TLS connection. The proxy surfaced this as `NSURLErrorDomain -1005` with resume data (not as a short "successful" file). The resumed download (`Range: bytes=125829120-`, `If-Range`) completed with sha256 match. |
| If-Range semantics (`testQ5k`) | A matching ETag gives 206 with the remainder. A stale ETag gives 200 with the full body. |
| Handshake latency / throughput (`testQ5l`, `testQ5n`) | See the numbers table under (a). |

### Codec matrix [OBS-SIM, iOS 27.2 simulator; software decoders]

**Fixtures.** Each fixture is a 30 s stepped tone with continuous phase, f = 300 + 50·⌊t⌋ Hz, so the decoded frequency identifies the second. Encoders:

- ffmpeg 9.1: AAC-LC, MP3, Ogg Opus, Opus-in-MP4, FLAC, FLAC-in-MP4, ALAC.
- Apple `afconvert`: HE-AAC, HE-AACv2, Opus-in-CAF. ffmpeg cannot encode HE-AAC here, and its CAF muxer rejects Opus.

**What was measured.**

- **AVPlayer seek accuracy.** An `MTAudioProcessingTap` timestamps the audio rendered after `seek(20.5, tol 0)`. The test finds where the tone steps into second 21 and reports how far that is from t=21.000. The method has a constant ≈+37 ms bias, visible on the lossless ALAC/FLAC-in-MP4 baselines, and about ±40 ms run-to-run noise.
- **AVAudioFile.** `framePosition` seeks to 12.5, 25.5 and 3.5 s, decoding 100 ms at each.
- **AVAssetReader.** `timeRange` starting at 12.5 s.

| Format | Plays (local + via transport) | AVPlayer seek (step 20→21 heard at) | AVAudioFile seek | AVAssetReader @12.5 s | Notes |
|---|---|---|---|---|---|
| **AAC-LC / M4A** | yes | +37…49 ms (= baseline) | accurate | accurate | duration 29.977 s |
| **HE-AAC / M4A** | yes | +37…49 ms (= baseline) | accurate | accurate | |
| **HE-AACv2 / M4A** | yes | +37 ms (= baseline) | accurate | accurate | |
| **Opus in MP4** (ffmpeg) | yes | +37 ms (= baseline) | **opens with length 0; setting `framePosition` raises** `com.apple.coreaudio.avfaudio error 1885563711` ('pck?') | accurate | fine for AVPlayer; not for an AVAudioFile/AVAudioEngine pipeline |
| **Opus in CAF** (afconvert) | yes | +37…49 ms (= baseline) | accurate | accurate | accurate in every API tested |
| **Ogg Opus** | **yes** (iOS 27.2 plays Ogg) | **+492…513 ms late** (consistent) | accurate | **lands in second 13 (≥0.5 s late)** | asset duration reported **32.300 s for a 30.000 s file**. `AVURLAsset.audiovisualMIMETypes` includes `audio/ogg`; AudioFile readable types include `Oggf` |
| **MP3** (CBR 128k, LAME) | yes | −5…+123 ms (noisy; worse than AAC) | accurate | **lands in second 16 (3.5 s off)** | |
| **FLAC** (native .flac) | yes | **≈ −0.9 s early** (step 19→20 heard at reported 20.90–20.97) | accurate | accurate | AVPlayer seek inaccurate |
| **FLAC in MP4** | yes | +37…93 ms | accurate | accurate | |
| **ALAC / M4A** | yes | +37…49 ms (= baseline) | accurate | accurate | |

The system decoders reported in the simulator (`kAudioFormatProperty_DecodeFormatIDs`) include `.mp3, aac, aach, aacp, alac, flac, opus, usac, apac`.

**Recommended lossy codec and container for iOS: Opus in MP4 (ISO BMFF), with AAC-LC M4A as the compatibility fallback.**

- Opus-in-MP4 plays and seeks accurately in AVPlayer, including over the transport.
- Write it with the `moov` box first (`-movflags +faststart`) so that progressive range playback does not have to fetch the tail first.
- **Do not use Ogg Opus for iOS.** It plays, but AVPlayer and AVAssetReader seeks land about 0.5 s late, and the reported duration is wrong by more than 2 s. That is unacceptable for audiobook bookmarks.
- If the app later decodes through AVAudioFile/AVAudioEngine (for gapless playback, EQ or speed), use Opus-in-CAF or AAC-LC M4A. Avoid ffmpeg-muxed Opus-MP4 in that pipeline.
- For lossless, prefer ALAC/M4A or FLAC-in-MP4 over native `.flac`.
- NeptoneD today ships AAC and MP3 (its README). MP3 is fine for podcast passthrough, but avoid it where accurate seeking matters.

---

## Recommended Transport architecture

```
 App code ──URLSession──▶ http://127.0.0.1:<rand>/…  (Bearer token)        ┐
 AVPlayer ──────────────▶ http://127.0.0.1:<rand>/_t/<token>/media/…       ├─▶ NeptoneTLS (Go, c-archive)
 Downloads (URLSessionDownloadTask, Range/If-Range resume) ─────────────────┘     transport.Config (NeptoneD, verbatim)
                                                                                  TLS1.3 · X25519MLKEM768 · ML-DSA-65 mTLS
                                                         sign(msg) callback ◀──┘
 DeviceKey: SecureEnclave.MLDSA65 (fallback: CryptoKit MLDSA65 seed) · blob/seed + cert in Keychain (ThisDeviceOnly)
```

### API sketch (Swift)

```swift
public protocol DeviceKey: Sendable {                // SecureEnclave.MLDSA65 or CryptoKit MLDSA65
    var publicKeyRaw: Data { get }
    func sign(_ message: Data) throws -> Data       // pure ML-DSA-65, empty context
}

public actor Transport {
    public static let shared = Transport()
    public enum State { case unenrolled, starting, ready(port: Int), failed(TransportError) }

    // Lifecycle
    public func start(server: ServerProfile) async throws   // loads key + cert from Keychain, NTStart
    public func restartIfUnhealthy() async                  // on foreground / route change: probe /_neptone/stats
    public func stop()

    // Requests (JSON etc.): normal URLSession, plain loopback URL + bearer header
    public func request(_ path: String, method: String = "GET", body: Data? = nil) async throws -> (Data, HTTPURLResponse)
    public func decode<T: Decodable>(_ type: T.Type, from path: String) async throws -> T

    // Media: capability URL usable by AVPlayer/AVURLAsset (no headers needed); re-issue after restart
    public func mediaURL(_ path: String) -> URL               // http://127.0.0.1:p/_t/<token>/media/...

    // Downloads: URLSessionDownloadTask against loopback; resume via resumeData (proxy maps upstream loss to -1005)
    public func download(_ path: String, to file: URL, resumeData: Data?) -> DownloadHandle

    // Enrollment and renewal
    public func makeCSR(deviceLabel: String) throws -> Data  // PKCS#10, ML-DSA-65, URI SAN
    public func install(certificateChain: [Data]) throws     // Keychain; restarts engine
    public var certificateExpiry: Date? { get }
}
```

**Engine boundary.** Today there are four C entry points: `NTStart`, `NTStop`, `NTCloseIdle` and `NTCheckCSR`. They sit behind an internal `TransportEngine` protocol, so swift-nio-ssl (plan B) can replace Go without touching callers.

### Device key

- **Creation.** On first run, create `SecureEnclave.MLDSA65.PrivateKey(accessControl: .privateKeyUsage, AfterFirstUnlockThisDeviceOnly)`.
  - Avoid a biometric requirement. Background reconnects and audio playback with the screen locked need to sign without UI.
  - Store `dataRepresentation` as a Keychain generic password with `ThisDeviceOnly` accessibility, so it is never synced or restored to another device.
  - If `SecureEnclave.isAvailable` is false, or creation throws, fall back to a CryptoKit software key. Store its 32-byte seed the same way, and report the key class to the server in the CSR flow.
- **Enrollment.**
  - The app builds a CSR: Swift DER, `CSRBuilder`.
  - The CSR is carried over an independently authenticated channel, as neptone-pki requires. One option is a pairing code shown by an admin, or the existing `POST /admin/devices` flow.
  - `neptone-pki sign` / NeptoneD issues the certificate, and the app stores it in the Keychain.
- **Use.** Go calls `sign` exactly once per TLS handshake (CertificateVerify). The test counted 29 signatures across 29 handshakes, and connections are kept alive (`MaxIdleConnsPerHost 6`, 60 s idle).
- **Renewal.** neptone-pki caps leaf validity at **1–168 h**, so renewal must be automatic.
  - At about 50–66 % of the lifetime, the app sends a fresh CSR (same SEP key, or a rotated one) over the **existing mTLS channel** to a renewal endpoint.
  - **NeptoneD has no such endpoint yet; its API returns `403 device_expired` after expiry. This needs an architect decision.**
  - A device offline for longer than the certificate lifetime must re-pair.

### Downloads and background

- While the app process is alive (foreground, or playing audio under `UIBackgroundModes=audio`), use a default/ephemeral `URLSession` against the loopback proxy, with resume data persisted.
- Do **not** rely on background `URLSession` (nsurlsessiond). Its transfers go to `127.0.0.1`, which is served by the app process. That process is suspended in the background on a real phone, and the `127.0.0.1` URL and token change per launch [ASSUMED; device test D4].
- For long offline downloads, either:
  - run them while audio plays, or
  - use a user-initiated continued-processing background task. [SDK: `BGContinuedProcessingTask` exists in the iOS 27.2 SDK (BackgroundTasks/BGTask.h); whether it keeps the in-process proxy and downloads running is ASSUMED and must be tested on device.]

### ATS

Declare `NSAppTransportSecurity › NSAllowsLocalNetworking = YES`. This is documented to cover IP-literal and unqualified hosts [DOC: https://developer.apple.com/documentation/bundleresources/information-property-list/nsapptransportsecurity/nsallowslocalnetworking].

[OBS-SIM] In the iOS 27.2 simulator, a host app *without* any ATS keys could already reach `http://127.0.0.1` and `http://localhost` with both URLSession and AVPlayer. Do not rely on that.

---

## Device-only items, with a manual test script for the owner

The simulator cannot settle the following:

- **D1.** Real Secure Enclave backing, access control, and signing latency.
- **D2.** Suspension: the loopback listener's behaviour while the app is backgrounded but not playing, and after it resumes.
- **D3.** Lock-screen playback through the proxy.
- **D4.** Background `URLSession` against loopback.
- **D5.** ATS and Local Network prompts on device.
- **D6.** Network transitions during long downloads.
- **D7.** Real-network handshake and throughput numbers.
- **D8.** App Store processing of the Go static library and the privacy manifest.
- **D9.** Codec seek accuracy with hardware AAC decoders.
- **D10.** Go runtime memory and launch overhead.

### Setup (once, about 20 minutes)

1. On the Mac, find its mDNS name and LAN IP:
   ```
   scutil --get LocalHostName
   ipconfig getifaddr en0
   ```
   The name gives you, for example, `brendons-mac` → `brendons-mac.local`.
2. Generate certificates for that name and start the server on the LAN:
   ```
   cd Spikes/PQCTransport
   SERVER_NAME=brendons-mac.local ./run-spike.sh build
   SERVER_NAME=brendons-mac.local ./run-spike.sh certs
   ./run-spike.sh media
   ./run-spike.sh xcframework
   SERVER_NAME=brendons-mac.local BIND=<LAN-IP> ./run-spike.sh server
   ```
   Leave the last command running. Its log on stderr is your evidence.
3. In Xcode, create **File › New › Project › iOS App** named `SpikeHost` (UIKit, Storyboard), with your team and bundle ID `<you>.neptone.spikehost`.
   - Delete the generated AppDelegate, SceneDelegate and ViewController files and the storyboard reference.
   - Add `HostApp/main.swift` and `Sources/PQCTransportSpike/*.swift` to the target.
   - Add `build/NeptoneTLS.xcframework` under *Frameworks, Libraries…* as **Do Not Embed** (it is a static library).
   - Add `libresolv.tbd`.
4. Make these changes in the target's Info tab:
   - `UIBackgroundModes = [audio]`
   - `NSAppTransportSecurity › NSAllowsLocalNetworking = YES`
   - `NSLocalNetworkUsageDescription = "Spike: reach the test server on this Mac"`
   - In the scene manifest, set `UISceneDelegateClassName = $(PRODUCT_MODULE_NAME).SceneDelegate`
5. In *Scheme › Run › Arguments*, add the argument `full-audio` and these environment variables:
   - `SPIKE_HOST=<LAN-IP>`
   - `SPIKE_SERVER_NAME=brendons-mac.local`
   - `SPIKE_SERVER_CA_B64=` the output of `base64 < out/pki/server-ca/ca.pem | tr -d '\n'`

### Run

Read results in the Xcode console: the lines starting with `HOST[`. On the Mac side, read the `spike-server` stderr.

| # | Steps | Pass criteria |
|---|---|---|
| D1 | Run on the iPhone (`full-audio`). Accept the Local Network prompt. | `SecureEnclave.isAvailable=true`. `Keychain: SecItemAdd(SEP blob …) -> 0`. `transport up … X25519MLKEM768`. The server log shows `handshake ok … group=X25519MLKEM768 … ids=[urn:neptone:device:host-app]`. Stop and run again: `Keychain: reloaded existing SecureEnclave.MLDSA65 key blob`. |
| D3 | With audio playing, lock the phone for 10 minutes. | `tick state=background player.t=…` keeps advancing (the fixture loops). There are no `502` or `X-Neptone-Transport-Error` lines, and the server shows new range GETs as the file loops. |
| D2 | Change the argument to `full-silent`. Run, then press Home. After 30 s, then after 5 minutes, bring the app back. While it is in the background, run on the Mac: `curl -s --max-time 5 -H "Authorization: Bearer <token>" http://<phone-IP>:<port>/api/hello`. The port and token are in Documents/host-proxy.txt, readable via Xcode's *Devices › Download Container*. | **Record** whether the curl fails while suspended (expected) and whether the first request after foregrounding succeeds. If the first request fails with `ECONNREFUSED` or a defunct socket, the engine needs `restartIfUnhealthy()` on `sceneWillEnterForeground`. |
| D4 | Optional, a small code change: start a background-session download of `/_t/<token>/large/209715200` via `URLSessionConfiguration.background`, then background the app without audio. | **Record** whether nsurlsessiond's transfer stalls or fails once the app is suspended (expected), and what happens on relaunch. |
| D5 | Fresh install, `ats` argument. | Note any Local Network prompt for **loopback** (none expected). With and without `NSAllowsLocalNetworking`, record `ATS URLSession http://127.0.0.1 -> HTTP 206` and `ATS AVPlayer … PLAYING`. |
| D6 | During a large download, toggle Wi-Fi off and on (with cellular able to reach the Mac via VPN or similar). | The task fails with resume data, and resuming completes with the right size. |
| D7 | Run the XCTest suite's Q5l equivalent on device (or time `/api/hello` in the app with idle connections closed). | Record handshake p50/p95 and MB/s over Wi-Fi. |
| D8 | Archive and upload `SpikeHost` to TestFlight (internal only), with a `PrivacyInfo.xcprivacy` declaring file-timestamp and system-boot-time reasons. | Upload passes processing and validation with no ITMS errors. |
| D9 | Copy `out/media/*` to the device and run `CodecTests` on device: open `Package.swift` in Xcode, select the iPhone, run tests, and point `SPIKE_OUT` at an app-readable folder. | Compare the "step heard at" offsets with the simulator table. |
| D10 | Instruments › Allocations and App Launch on `SpikeHost`. | Record the Go runtime's resident memory and pre-main time. |

---

## Risks

1. **Two TLS policies if we ever switch to plan B.** The Go engine avoids this today by reusing NeptoneD's code verbatim. `run-spike.sh` warns if the copies drift from `/Users/brendon/repos/NeptoneD`.
2. **Go runtime in the app.**
   - It adds about 7 MB and a second GC and scheduler.
   - cgo callbacks into Swift: the signer is called on Go threads, and the SEP must be callable from any thread.
   - Go's iOS port is "not first class". Toolchain upgrades must track Xcode and the iOS SDK.
   - App Store acceptance is unverified (D8). `execve` appears in the imported symbols.
3. **Loopback-proxy lifecycle.** Suspension and defunct listeners (D2) need a health check and restart. The capability URLs held by AVPlayer change after a restart, so the player must re-create its item at the current position. Any process on the device that learned the port still needs the 256-bit token.
4. **Background downloads.** nsurlsessiond cannot rely on an in-app proxy (D4). Offline downloads are tied to app or audio lifetime, or to a continued-processing task.
5. **Certificate lifetime of at most 168 h, with no renewal endpoint in NeptoneD.** Devices offline for more than 7 days lock out. A renewal and re-pair flow is required.
6. **The simulator Secure Enclave is not proof** of hardware key protection or of performance (D1).
7. **Apple may add ML-DSA to its TLS stack later.** `testQ1a` and `testQ1d` are written to **fail** if iOS starts offering `mldsa65` or SecTrust starts accepting ML-DSA chains. That would be the signal to re-evaluate a URLSession-native path. Even then, restricting groups would still need new API (Q1c).
8. **Codec.** Ogg Opus seek and duration are inaccurate on iOS, and native FLAC seeking in AVPlayer is about 0.9 s off. The server must emit MP4/CAF containers for iOS clients.
9. **Measurement limits.** All numbers come from the simulator on Mac loopback. Tap-based seek offsets carry about +37 ms bias and ±40 ms noise.

---

## How to rerun

```
cd Spikes/PQCTransport
./run-spike.sh            # build Go, fresh PKI, media, xcframework, start server, boot the
                          # "Neptone • iPhone 13 mini" simulator, xcodebuild test (31 tests), host-app probes
./run-spike.sh test -only-testing:PQCTransportSpikeTests/Q5GoTransportTests   # subset
./run-spike.sh hostapp    # ATS / Keychain+SEP / background proxy probes only
# Option (b): with the server running (./run-spike.sh server &):
cd NIOProbe && TEST_RUNNER_SPIKE_OUT=$PWD/../out xcodebuild test -scheme NIOProbe-Package \
  -destination "platform=iOS Simulator,id=BF963E6E-E9BF-4D73-A35E-A5F158C68DF9" -derivedDataPath DerivedData
```

Outputs go to `out/`, which is git-ignored:

- `out/spike-results.log`: every `SPIKE` finding
- `out/server.log`: per-connection ClientHello and handshake lines
- `out/xcodebuild-test.log`
- `out/TestResults-*.xcresult`
- `out/host/*.log`

## Layout

| Path | What |
|---|---|
| `server/internal/transport/`, `server/cmd/neptone-pki/` | Verbatim NeptoneD copies (`server/SOURCE`) |
| `server/cmd/spike-server/` | Test server. Listeners: `strict` :8443, `weak-kex` :8444, `weak-cert` :8445, `wrong-ca` :8446, `probe` :8447, `classic` :8448, and plain `enroll` + media :8440. Serves JSON, ranged media and the deterministic large-file route (`?v=` changes the ETag, `?drop=` simulates connection loss). Logs ClientHello groups and sigalgs, plus negotiated version, group, signature scheme and peer chain per connection. |
| `server/mobile/neptonetls/` | Go c-archive: loopback proxy, Swift signer, `NTCheckCSR` |
| `Sources/PQCTransportSpike/` | Swift façade (`NeptoneTransport`), device keys (SEP/CryptoKit), Keychain store, DER/CSR builder, CryptoKit X.509 signature check |
| `Tests/PQCTransportSpikeTests/` | `Q1Q2SystemTLSTests`, `Q3KeyCustodyTests`, `Q5GoTransportTests`, `CodecTests` (+ `AudioProbe` tap) |
| `HostApp/main.swift` | UIKit host app built by swiftc (ATS, Keychain/SEP persistence, background proxy) |
| `NIOProbe/` | Option (b) swift-nio-ssl probe |
| `evidence/` | Logs from the final runs |
