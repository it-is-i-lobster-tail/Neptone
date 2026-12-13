# Neptone backend implementation plan

December 12, 2026 · Proposed v1 · Go, iOS and Helm

**Build the smallest server that can remember where you stopped listening.** Add a Neptone source on an iPhone, open a book, seek across files, pause offline and resume on another device. The listener sees one timeline even if the book spans six discs. Reorganizing the library must preserve that position. An older device reconnecting must never silently undo it.

Start with audiobooks, fresh accounts and a read-only library. Ship one Go service, one native API and one production Helm chart. Require hybrid post-quantum key establishment on every Neptone network connection from the first prototype. A client that cannot meet this requirement cannot connect.

## Review decisions

| Finding in the original plan | Neptone decision | Consequence |
| --- | --- | --- |
| 48 compatibility routes, 15 events and an upstream recording rig dominate the work. | Remove ABS emulation, version spoofing, Socket.IO and scanner parity. | Only the native Neptone client is supported. No account, progress or download migration. |
| A suite framework, React dashboard, uploads and multiple auth systems precede first playback. | Keep the listening experience in Swift. Manage access declaratively and publish media offline. | Adding books requires an operator workflow. No public administration surface. |
| TLS at ingress leaves internal HTTP, probes and external dependencies unresolved. | Terminate TLS once, in Go. Remove runtime service calls, including the networked parser. | No terminating CDN, OIDC, webhooks, external metadata, remote metrics or podcast fetches. |
| Deployment and recovery arrive late. A backup job competes for the database volume. | Start on Kubernetes. Back up from the running writer and rehearse restore before release. | One active pod, planned downtime for upgrades, no HA claim. |
| Line counts, image sizes and idle memory are estimates. | Measure a real library, TLS handshakes, streaming and restore on the target cluster. | Publish tested capacity and limits with each release. |

Music, podcasts, third-party providers, playlists, social features, transcoding, a web UI and Compose have no v1 implementation budget. Add a second media kind only after a real listening flow demonstrates which code to share. Keep the existing app's demo providers independent.

## First release gate — prove the connection

**Security contract.** Require TLS 1.3 with only `X25519MLKEM768` (group 4588) for every network session controlled by Neptone. This combines X25519 with ML-KEM-768. It protects key establishment against harvest-now-decrypt-later attacks. Conventional certificate signatures still authenticate the server. Do not describe this as post-quantum authentication. If the deployment requires quantum-resistant signatures too, block its release until the entire certificate chain, handshake signatures and supported clients pass that separate requirement. [NIST key establishment](https://csrc.nist.gov/pubs/fips/203/final) and [digital signatures](https://csrc.nist.gov/pubs/fips/204/final) are separate standards.

```text
Neptone iOS ── TLS 1.3 + X25519MLKEM768 ──► TCP passthrough ──► neptoned:8443
                one handshake, no HTTP intermediary                  │
                                                      read-only library + catalog
                                                      private SQLite state
                                                      separate backup volume
```

| Path | Enforcement | Proof required |
| --- | --- | --- |
| Pairing, refresh, library, artwork, progress, downloads, streaming and retries | One origin, one client transport, one server listener. Refuse redirects, cleartext, alternative origins and weaker retries. | Record the negotiated group for each flow through the deployed endpoint. A classical-only server must receive zero application bytes from the app. |
| Health, maintenance, logging and backup | Exec probes run the binary locally. Use local files, stdout and mounted volumes. No network health endpoint, scraper, remote shell service or backup client. | Enumerate listening sockets and trace egress during startup, playback, rotation and backup. |
| Indexing | Run a separate offline tool with networking disabled. Publish a validated catalog alongside the files. | Indexer works without DNS, credentials, server, database or API access. |
| Future integrations | Disabled until both ends and every intermediate hop can enforce the same policy. | Require a connection inventory, negative tests and a new security review before adding egress. |

**Server.** Pin a supported patched Go toolchain exposing [ConnectionState.CurveID and tls.Config](https://pkg.go.dev/crypto/tls#Config). Use a single shared configuration constructed in code.

```go
&tls.Config{
    MinVersion:             tls.VersionTLS13,
    MaxVersion:             tls.VersionTLS13,
    CurvePreferences:       []tls.CurveID{tls.X25519MLKEM768},
    SessionTicketsDisabled: true,
    GetCertificate:         certificates.Current,
    VerifyConnection: func(s tls.ConnectionState) error {
        if s.Version != tls.VersionTLS13 || s.CurveID != tls.X25519MLKEM768 || s.DidResume {
            return errors.New("unsupported TLS negotiation")
        }
        return nil
    },
}
```

This is a configuration sketch. Use full handshakes, no early data, no QUIC and no secondary listener. Reuse established connections. Bound handshakes, idle time, headers, request sizes and concurrent streams. Apply per-write idle deadlines to long streams. Keep the group allowlist out of Helm values and environment overrides. Fail startup on an invalid key pair, expired certificate or wrong hostname. Load projected Secret updates atomically, retain the last valid pair only until expiry, alert on rotation failure and refuse new handshakes at expiry.

**iOS feasibility is the first engineering task.** The project targets iOS 26. Test a physical device at the minimum OS and current OS. Require hostname and chain validation and a client transport that can restrict the group before sending credentials or content. A successful request to a strict server proves only half the requirement. Test a trusted server offering only classical TLS 1.3 as well. [App Transport Security](https://developer.apple.com/documentation/security/preventing-insecure-network-connections) alone is insufficient evidence.

Try native networking first. If it cannot enforce the group, evaluate a small Go transport using the same policy and platform trust validation. Route player byte requests through that transport via a resource loader or play a protected downloaded file. Never give the player a separate unchecked network URL. Test lock-screen playback, seeking, background suspension and reconnect. If no supported path passes, stop release and report the incompatibility. Never add a compatibility switch.

**Cluster boundary.** Helm controls the workload. It cannot enforce cryptography in a device resolver, Kubernetes API, registry, CSI driver, network filesystem, certificate issuer or backup replication service. Inventory those connections separately, including load-balancer health checks and log forwarding. Prefer local disks, offline provisioning and no extra network hops. Disable network health checks or use a verified strict TLS checker. For an installation requiring PQC on *all infrastructure traffic*, require evidence for every such connection or eliminate it. An unverified dependency blocks sign-off. A passing application handshake alone cannot certify that cluster.

## Product contract

Use `Neptone/MediaItem.swift`, `Neptone/ListeningSession.swift` and `Neptone/Features/Settings/SourceSettings.swift` as integration points. The app currently uses mock data and in-memory state. Budget for real playback, persistent sources and sync. Keep previews and fixtures usable without a server.

- Add a native Neptone source with an HTTPS origin, pairing credential and connection test. Distinguish an empty library from an unreachable source, failed trust, unsupported transport and revoked access.
- Return stable opaque IDs, title, authors, narrator, series, artwork reference, duration, ordered chapters and ordered file segments. Use integer milliseconds on the wire. Convert once to Swift seconds. Namespace cached IDs by source and account. Resolve remote artwork separately from bundled asset names.
- The app owns the queue, playback rate, sleep timer, local downloads and pending edits. The server owns library access, catalog identity, saved positions and bookmarks. Refresh on foreground, before resuming and after reconnect. No persistent event channel.
- Make “Continue listening” a query over unfinished positions ordered by server commit time. Show the chapter and remaining time. A completed book stays finished until an explicit replay.

### Minimal API

Define the contract in `backend/api/neptone.yaml`. Use Go `net/http`, one error envelope with stable codes and request IDs, bounded cursor pagination and additive changes within `/v1`. Never expose filesystem paths. Test Swift decoding against the same fixtures used by Go.

| Route under /v1 | Behavior |
| --- | --- |
| POST /pair, POST /refresh, DELETE /session | Redeem an invitation, rotate a session or revoke this device. |
| GET /books, GET /books/{id} | Search by title, author or series, filter by library or unfinished state, fetch the complete timeline and media revision. |
| GET or HEAD /books/{id}/cover and /books/{id}/files/{fileID} | Authorize every request, including HEAD and partial content. Serve private bytes with strong ETags. |
| GET or PUT /me/progress/{bookID} | Read or conditionally replace a position, completion flag and media revision. |
| GET /me/bookmarks/{bookID}, PUT or DELETE /me/bookmarks/{bookID}/{id} | List, save and remove individual bookmarks with client-generated IDs and conditional writes. |

**Sync without lost rewinds.** Return an ETag for each progress record. Create with `If-None-Match: *`, update with `If-Match`, reject missing conditions with 428. Each mutation carries a unique operation ID. In one transaction check authorization, deduplicate retries, validate the timeline and position, compare the revision, then write and increment. Reject changed payloads reusing an ID. Retain deduplication results for the documented retry window. A stale write still fails after that window.

Coalesce unsent checkpoints per book while preserving the original base revision. Serialize writes per device and book. Save locally on pause, seek, backgrounding, completion and periodic checkpoints. On 412, fetch current state and offer both chapter positions. Apply the listener's choice against the fresh revision. Never choose by phone clock or maximum position. A changed timeline requires reconciliation before applying an old position.

**Acceptance example.** Both phones read revision 8 at 42 minutes. A rewinds to 35 minutes and saves revision 9. B reconnects at 48 minutes with revision 8. B sees both positions, A's rewind survives, and choosing 48 minutes creates revision 10 exactly once even after a retry.

### Access and recovery

- Provision a non-secret access file mapping immutable user IDs to allowed library IDs. Mount a separate existing Secret containing hashes of expiring, single-use, high-entropy device invitations. Generate them offline with `neptoned invite`, deliver privately and consume atomically in SQLite. No default user, setup endpoint, passwords or credentials in logs or Helm release history.
- Issue opaque 256-bit random bearer tokens. Store only hashes server-side and use iOS Keychain on device. Start with 15-minute access and 30-day absolute session lifetime. Rotate refresh credentials transactionally, detect reuse and revoke the family. Serialize refresh on device. A lost refresh response may require pairing again.
- Rate-limit pairing and refresh by source and globally. Ignore forwarded headers. Check session and grants on each request and scope every query, including covers, search counts and bookmarks. Return 404 for inaccessible objects. Never accept tokens in URLs. Redact request bodies, search terms and credentials.
- Reload valid grant changes atomically. Removing access cancels active streams and denies future reads. Support operator revocation by device ID in the access file. Fail closed on invalid access configuration. Sign-out removes local credentials and cached content. Explain that an offline device cannot receive immediate revocation.

## Library publication and storage

Keep the parser outside the serving pod. Ship `neptone-index` as an operator tool. Run it on the media host against a read-only source with a separate staging directory, no network, no service credentials and bounded CPU, memory, output, time and concurrency. Pin a network-disabled ffprobe/ffmpeg build. Use fixed arguments without a shell and restrict input protocols to local files. Process only supported audio and artwork. Never run a parser on a playback request.

1. **Index.** One book per folder, merge numbered disc folders, order by disc and track then natural filename. Start with tested MP3 and AAC in M4A/M4B. Prefer embedded tags over folder names. Generate bounded JPEG artwork and a chapter per file when chapters are absent. Report unsupported codecs and corrupt files explicitly.
2. **Preserve identity.** Carry forward random book and file IDs in a versioned manifest. Hash file bytes for strong validators. Match moves by unique content and ordered tracks. Ambiguous duplicates require operator review. Replacing audio changes the media revision. Never infer identity solely from path, inode or modification time.
3. **Publish.** Write an immutable generation with a library ID, schema version, relative paths, sizes, hashes and timeline. Validate before atomically switching the current pointer on the same filesystem. Keep the previous generation until readers drain. Produce an added, changed, missing and failed report. A failed scan never replaces the current catalog.
4. **Import.** Check the generation locally on a configurable interval. Treat manifests as untrusted. Bound counts and lengths, reject duplicate IDs, invalid chapter ranges, symlinks, special files and escaping paths. Open regular files under a dedicated `os.Root` per library. Verify hashes before activating new content. Stage changes then atomically switch the active catalog. Preserve progress for missing books. Reject unexpected empty or wrong-library generations and retain the last good index.
5. **Play.** Map a book position to a segment and file-relative time. For example, at 65 minutes with a 60-minute first file, open file two at five minutes. Serve by authorized ID using `http.ServeContent`, set the ETag explicitly and test 200, 206, 304, 416 and If-Range. Resume interrupted downloads only with matching validators. Verify the final digest before marking available offline.

Use one SQLite database on a filesystem with reliable local locking and durability. Enable foreign keys per connection, WAL, bounded busy waits, a serialized writer and short transactions. Keep the database off NFS and SMB. Separate rebuildable catalog rows from durable user state. Use embedded numbered SQL migrations and parameterized queries. Add search indexing only when measured query latency warrants it.

## Production Helm chart

Place the Go module in `backend/` and a single application chart in `deploy/helm/neptone/`. Keep the Swift project at the repository root. No umbrella chart, subcharts, operator, external database or always-on worker.

| Resource | Required behavior |
| --- | --- |
| StatefulSet | One replica, one serving container, graceful drain on termination, bounded startup and shutdown. No autoscaler. Reject a second writer with an exclusive data lock. Never force-delete a pod until its node is fenced. |
| Service | ClusterIP TCP 443 to 8443. Operator supplies an L4 passthrough path and explicit source allowlist. No HTTP Ingress, TLS offload, injected proxy, public management port or plaintext probe. |
| Storage | Existing retained CSI ReadWriteOncePod data claim, separate read-only published media claims and independent writable backup claim. Bounded scratch emptyDir. Refuse missing or aliased mounts. Document node affinity and replacement steps for local disks. |
| Identity and isolation | Dedicated ServiceAccount, no API permissions or mounted token. Restricted Pod Security admission, fixed nonzero UID/GID, read-only root, RuntimeDefault seccomp, drop ALL capabilities, no escalation, host namespaces or hostPath. |
| NetworkPolicy | Deny ingress and egress by default. Allow only approved sources to TCP 8443. No DNS exception. Verify source addresses after load balancing, node paths, metadata blocking and actual CNI enforcement. |
| Configuration | Explicit hostname, Secret and claim references, library IDs, grants, resource budgets, backup schedule and retention. Reject unknown keys, mutable image tags, unsafe overrides and invalid combinations with schema and template checks. No raw pod patches or arbitrary environment injection. |
| Health | Exec startup, readiness and liveness via the same binary reading local process state. Startup tolerates migration. Readiness checks fresh heartbeat, TLS, grants, database and usable catalog. Liveness checks a stalled process only. A missing disk must never create a restart loop. |
| Operations | Structured stdout events for negotiated groups, refusal counts, stream errors, catalog age, backup age, free space and certificate expiry. No listening history in logs. Provide alert rules and an incident runbook for the operator's existing monitoring. |

Require a cluster preflight before installation. Check [CSI single-pod access](https://kubernetes.io/docs/concepts/storage/persistent-volumes/#access-modes), [Restricted admission](https://kubernetes.io/docs/concepts/security/pod-security-standards/#restricted), storage permissions, certificate SANs, no sidecar injection and [NetworkPolicy limitations](https://kubernetes.io/docs/concepts/services-networking/network-policies/). Policies are additive and node traffic has exceptions. Require host firewall or equivalent controls where needed. Schema validation cannot verify live cluster behavior.

Set CPU, memory and ephemeral storage requests and limits. Reserve headroom for SQLite, buffers and TLS outside the Go heap. Limit concurrent streams per user and globally. Benchmark cold handshakes and memory under load before setting release defaults. Document the supported Kubernetes, Helm, CNI, CSI and iOS versions from passing tests.

### Backup, upgrade and rollback

- Proposed targets for a single household deployment are at most 24 hours of lost state and recovery within one hour. Validate both on representative hardware. Track media backups separately.
- Schedule a consistent SQLite snapshot from the writer every 12 hours and before migration. Use SQLite's [online backup API](https://sqlite.org/backup.html) through a tested driver or [VACUUM INTO](https://sqlite.org/lang_vacuum.html#vacuuminto). Check free space, write a new temporary file, verify integrity and checksum, sync and rename. Retain seven daily copies and the last pre-upgrade copy. Alert on failure. Require encrypted storage and an independent offline or verified PQC-protected off-node copy.
- Store the matching chart, image digest, configuration version and catalog generation with the recovery inventory. Keep provisioning secrets separate. Treat snapshots containing token hashes as sensitive. Drain writes before the upgrade snapshot. Refuse migration if backup fails or the schema is newer. Apply migrations transactionally before readiness.
- On failure, stop and fence the writer, preserve failed state, restore the matching snapshot to a fresh claim and reinstall the matching release. Invalidate restored sessions and invitations, issue fresh credentials, remount the matching library and verify playback and progress. Helm rollback alone cannot undo schema changes. Rehearse this with a lost node and a failed migration.

## Delivery order and release evidence

| Stage | Work | Exit test |
| --- | --- | --- |
| 0 — Transport | Minimal Go listener, Swift test client, one audio fixture and chart skeleton on the target network. | A physical iPhone streams and seeks through passthrough. Both sides reject classical-only peers and TLS 1.2. The app rejects bad trust, redirects and fallback. Capture group evidence without secrets. |
| 1 — First listen | Offline indexer, SQLite, invitations, native source, browse, cover and segmented playback. | Install from empty state under Restricted admission. Pair, find a book and cross a disc boundary with the screen locked. A second account cannot discover or stream it. |
| 2 — Continuity | Conditional progress, bookmarks, protected downloads, reconnect and revocation. | Two-device rewind example passes. Test expired tokens mid-download, duplicate writes, airplane mode, file moves, missing mounts and changed editions. |
| 3 — Production | Complete chart, runbooks, backups, alerting, supply chain and sizing. | Install, rotate certificates, upgrade from the previous schema, simulate disk exhaustion and node loss, then restore on a clean claim within target. Verify all network paths again. |

**Continuous checks.** Run formatting, vet, static analysis, race and vulnerability checks. Fuzz manifests, path handling and range requests. Run authorization and concurrency tests on real SQLite files. Test Swift contract fixtures and negative TLS cases on every transport change. Run Helm lint, render valid and invalid values, validate manifests and install on a cluster with enforcing networking and real CSI storage. Include denied egress, unexpected ingress, a second writer and forced certificate rotation.

**Release evidence.** Pin build tools and base images by digest or verified checksum. Publish signed multi-architecture images and OCI chart with SBOM and provenance. Verify signatures at admission or before installation. Record dependency and image scan results. Run a proposed baseline of 10,000 books, four simultaneous streams, repeated seeks, progress writes, catalog refresh and backup together. Publish p95 first-byte and sync latency, peak memory, throttling, stream interruptions and restore time. Require zero lost acknowledged writes during normal operation, zero unauthorized reads and zero successful downgraded sessions. Label untested platforms unsupported.

**Start here.** Prove stage 0 before building the scanner or expanding the API. The highest-risk assumption is whether the real iOS playback path can enforce the required handshake on every connection.
