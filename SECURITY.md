# Security Policy

Home Jarvis is designed to run inside private households with direct access to smart-home devices, microphones, cameras, and local macOS hosts. We treat security and privacy bugs as highest-priority issues.

---

## Supported Versions

| Version / Branch | Supported |
| :--- | :---: |
| `main` | Yes |
| Latest tagged release | Yes |
| Older commits / untagged snapshots | No |

---

## Reporting a Vulnerability

**Please do not open a public GitHub issue or pull request for exploitable security or privacy vulnerabilities.**

Report vulnerabilities privately through **GitHub Security Advisories**:

- Submit a private report at: **https://github.com/shamcleren/home-jarvis/security/advisories/new**

### What to Include

To help us reproduce and fix the issue quickly, please include:

- Affected component or file (e.g., `DataPolicy`, `ExecutionPolicy`, `JarvisLink`, `CameraGateway`, `LANAudioBroadcaster`, `LibrarySearch`, or Keychain handling).
- Clear step-by-step reproduction instructions or a minimal proof of concept.
- Security or privacy impact (e.g., unauthorized cloud egress in Local mode, confirmation bypass on `lock.*`, path traversal, or credential exposure).
- **Sanitized** logs only—strip personal home paths, LAN/Tailscale IPs, tokens, Apple Team IDs, and device serials.

### Response Expectations

- We aim to acknowledge private vulnerability reports within **72 hours**.
- Once confirmed, we will work on a fix, coordinate disclosure timing with the reporter, and credit the reporter in the advisory (unless anonymity is requested).

---

## Security Architecture Summary

Home Jarvis enforces defense in depth across five primary boundaries (see [Docs/Architecture.md](Docs/Architecture.md) for full diagrams):

1. **`DataPolicy` Local Air-Gap Egress Gate**
   - In `DataPolicy.local` (default), all public cloud AI endpoints (text, vision, and Realtime voice) and external HTTP MCP servers are hard-blocked at the policy layer.
   - Loopback (`127.0.0.1` / `localhost` / `::1`) is allowed for local inference; LAN RFC1918 / `.local` endpoints require explicit opt-in.
   - Opt-in self-hosted Tailscale remote access (`100.64.0.0/10` / `.ts.net`) tunnels encrypted client voice frames directly home with **zero** cloud AI egress.
2. **`ExecutionPolicy` & Compile-Time Privileged Action Tokens**
   - Smart-home writes (`HomeResolvedStep`), on-demand camera captures (`CameraResolvedLook`), and speaker announcements (`SpeakerResolvedAnnouncement`) use `internal init` tokens so external callers cannot bypass `ExecutionPolicy`.
   - High-risk operations—door locks (`lock.*`), security panels (`alarm_control_panel.*`), destructive/high-risk Mac actions, quiet-hours broadcasts, and whole-home multi-speaker announcements—**always** require explicit confirmation, even in `autonomous` mode.
   - `child` and `guest` member roles enforce hard capability restrictions; negated or quoted utterances are inhibited in code before any network call.
3. **Per-URL Keychain Credential Isolation & Encrypted LAN Transport**
   - API credentials are stored in macOS Keychain scoped per service base URL (e.g., `local.homejarvis.mac.compatible.<baseURL>`, `local.homejarvis.mac.camera.<baseURL>`), ensuring that changing an endpoint URL never sends a saved secret to a different host.
   - iPhone-to-Mac traffic uses TLS-PSK over the local network; pairing QR codes never embed cloud API keys.
4. **`CameraGateway` In-Memory Zero-Disk Processing & Privacy-Switch Pre-Check**
   - On-demand `camera_look` captures single frames with a 15-second timeout, 8 MB size cap, and redirects disabled, then decodes and downscales (`<= 1280 px`) strictly in RAM via `ImageIO` with **zero disk writes**.
   - Before capturing, `CameraGateway` performs a read-only Home Assistant privacy/power switch pre-check (dual semantics) and rejects capture when masked or powered off—never auto-unmasking a camera.
5. **Ephemeral LAN Broadcasts, Read-Only Search Containment & Redacted Auditing**
   - `LANAudioBroadcaster` serves temporary in-memory WAV audio over a short-lived `NWListener` gated by a 128-bit single-use token, 25-second TTL, and strict RFC1918/loopback client filtering.
   - `LibrarySearch` and `LocalKnowledgeVault` enforce directory whitelists, symlink/path-traversal containment, and secret-file blacklists.
   - `AuditLogStore` automatically redacts API keys, Bearer tokens, `user:pass@` URLs, and `data:image/...;base64,...` image payloads.
