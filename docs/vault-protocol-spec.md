# SafeBox Vault Protocol Specification

**Version**: 1.1  
**Status**: Canonical (source of truth for all clients)  
**Applies to**: Web client (TypeScript), iOS client (Swift v1+)

---

## 1. Overview

The SafeBox vault uses a zero-knowledge encryption model: the server stores only opaque ciphertext and a hash for integrity verification. The server cannot decrypt the vault. Decryption happens exclusively on the client, in memory, using a key derived from the user's master password.

This document specifies the exact cryptographic pipeline and serialization contract that **all clients must implement identically**, bit-for-bit.

---

## 2. Key Derivation Pipeline

### 2.1 Inputs

| Parameter | Type | Source |
|---|---|---|
| `password` | UTF-8 string | User input |
| `kdf_salt` | Base64 string (32 bytes) | `users.kdf_salt` in Supabase |
| `kdf_params` | JSON object | `users.kdf_params` in Supabase |

**Unicode normalization**: NONE. The password bytes are used as-is. Clients MUST NOT apply NFC, NFD, NFKC or any trimming.

### 2.2 Step 1 — PBKDF2-HMAC-SHA256 (pre-hash)

```
pbkdf2_key = PBKDF2-HMAC-SHA256(
  password  = password.utf8Bytes,
  salt      = saltBytes[0 .. 15],      // first 16 bytes only
  c         = 100_000,
  dkLen     = 32
)
```

- Input salt: the **first 16 bytes** of the decoded `kdf_salt`
- Output: 32 bytes

### 2.3 Step 2 — Input composition (critical)

```
b64_pbkdf2      = base64_standard_encode(pbkdf2_key)  // with padding, no line breaks
combined_password = b64_pbkdf2 || password             // string concatenation
```

- `base64_standard_encode`: RFC 4648 alphabet (`A-Za-z0-9+/`), with `=` padding, **no** line breaks
- The resulting `combined_password` is a UTF-8 string that becomes the Argon2id password input

### 2.4 Step 3 — Argon2id

```
aes_key_bytes = Argon2id(
  password    = combined_password.utf8Bytes,
  salt        = saltBytes[0 .. 31],    // all 32 bytes
  m           = kdf_params.memorySize, // in KiB
  t           = kdf_params.iterations,
  p           = kdf_params.parallelism,
  tagLen      = kdf_params.hashLength  // always 32
)
```

- Salt: **all 32 bytes** (NOT just the 16 used in PBKDF2)
- Parameters come from `users.kdf_params`; clients MUST NOT hardcode them
- Output: 32 bytes → used directly as AES-256-GCM key

### 2.5 KDF Parameter Levels

| Level | memorySize (KiB) | iterations | parallelism | hashLength |
|---|---|---|---|---|
| LOW | 65536 | 3 | 4 | 32 |
| MEDIUM | 98304 | 4 | 4 | 32 |
| HIGH | 131072 | 5 | 4 | 32 |
| ULTRA | 262144 | 6 | 4 | 32 |

The active level is stored in `users.kdf_params`. If iOS detects a level that causes >5s KDF time on the device, it should display a "deriving key…" progress indicator but MUST NOT change the parameters.

---

## 3. Encryption (AES-256-GCM)

### 3.1 Parameters

| Parameter | Value |
|---|---|
| Algorithm | AES-256-GCM |
| Key | 32 bytes from Argon2id output |
| Nonce / IV | 12 bytes (96 bits), random per encrypt |
| Tag length | 16 bytes (128 bits) |
| AAD | None for `vault-snapshot-v2` and legacy. `vault-snapshot-v3` uses the AAD defined in §4A.3 |

### 3.2 Nonce generation

- Web: `crypto.getRandomValues(new Uint8Array(12))`
- iOS: `SecRandomCopyBytes(kSecRandomDefault, 12, &buf)`

### 3.3 Ciphertext format

Web Crypto API (`crypto.subtle.encrypt`) appends the 16-byte GCM tag to the ciphertext:

```
encryptedBytes = ciphertext || tag    // 128-bit tag appended
encryptedBase64 = base64_standard_encode(encryptedBytes)
```

iOS `AES.GCM.SealedBox` separates `.ciphertext` and `.tag`. When encoding for the wire, concatenate them in the same order:

```swift
let wireBytes = sealed.ciphertext + sealed.tag
let encryptedBase64 = wireBytes.base64EncodedString()
```

When decoding on iOS, split the last 16 bytes as tag:

```swift
let tagStart = combined.count - 16
let ciphertext = combined[0 ..< tagStart]
let tag = combined[tagStart...]
let sealed = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
```

---

## 4. Vault Snapshot Envelope (vault-snapshot-v2)

### 4.1 Structure

```json
{"version":"vault-snapshot-v2","nonce":"<base64>","encrypted":"<base64>"}
```

### 4.2 Serialization rules (all required, no exceptions)

1. **Key order**: `version`, `nonce`, `encrypted` — exactly this order
2. **No whitespace** after `:` or `,`
3. **UTF-8 encoding**, no BOM
4. **No pretty-printing**

These rules make the JSON output deterministic across clients. Any deviation changes the `dataHash`, which breaks parity and test vectors. The backend rejects a write when the submitted `dataHash` does not match the submitted `encryptedData` string.

### 4.3 dataHash computation

```
dataHash = hex_lower(SHA-256(encryptedData.utf8Bytes))
```

Where `encryptedData` is the full JSON string of the envelope (e.g. `{"version":"vault-snapshot-v2","nonce":"...","encrypted":"..."}`).

- Hex output: lowercase, no prefix, no separators
- Example: `9a5fcdd85e01f3c382d81f7373b99102a4d9e9b0dcaa917f9eb6ada7c1229095`

---

## 4A. Vault Snapshot Envelope (vault-snapshot-v3)

`vault-snapshot-v3` adds **crypto-agility** and **AAD** to the envelope. It does not change the key derivation (§2), the KDF parameters, the salt, the nonce size, the tag size or the `dataHash` definition (§4.3). A v3 envelope is decrypted with the same key as a v2 envelope.

### 4A.1 Structure

```json
{"version":"vault-snapshot-v3","alg":"A256GCM","kdf":"pbkdf2-sha256+argon2id","nonce":"<base64>","encrypted":"<base64>"}
```

| Field | Value in v3 | Meaning |
|---|---|---|
| `version` | `"vault-snapshot-v3"` | Envelope format. |
| `alg` | `"A256GCM"` | Content cipher: AES-256-GCM, 12-byte nonce, 16-byte tag, `encrypted = base64(ciphertext \|\| tag)` exactly as in §3. |
| `kdf` | `"pbkdf2-sha256+argon2id"` | Identifies the key derivation **algorithm** of §2. The **parameters** stay in `users.kdf_params` (single source of truth) and are NOT copied into the envelope. |
| `nonce` | base64, 12 bytes decoded | Random per encrypt (§3.2). |
| `encrypted` | base64 | `ciphertext \|\| tag`. |

Registry rule (**fail closed**): a client MUST reject a v3 envelope whose `alg` or `kdf` is not one of the values above. A future algorithm is introduced as a new registered value (or a new `version`) together with code, spec and vectors; clients never "guess" or fall back.

### 4A.2 Serialization rules

Same as §4.2, with the key order fixed as: `version`, `alg`, `kdf`, `nonce`, `encrypted`. No whitespace, UTF-8 without BOM, no pretty-printing. Values are JSON strings (in practice pure ASCII; standard JSON string escaping applies).

`dataHash` is computed exactly as in §4.3, over the full v3 canonical JSON string.

### 4A.3 Additional authenticated data (AAD)

```
AAD = LP("safebox/vault-aad/v1")
   || LP(version)
   || LP(alg)
   || LP(kdf)
   || LP(userId)

LP(x) = uint32_big_endian(byte_length(utf8(x))) || utf8(x)
```

Rules:

1. Every field is **length-prefixed** (4-byte big-endian unsigned length, then the UTF-8 bytes), so no separator ambiguity is possible (`"ab"+"c"` ≠ `"a"+"bc"`).
2. The first field is the fixed context label `safebox/vault-aad/v1` (domain separation). A different AAD layout requires a new label.
3. `version`, `alg` and `kdf` are the **values of the parsed envelope fields**, never the raw JSON bytes. This keeps the AAD stable when a store reorders keys (the legacy `vaults` table is JSONB, which reorders keys).
4. `userId` is the authenticated Supabase user id (`auth.users.id`) **of the current session**, never a value read from the envelope or from the payload. It MUST be the canonical UUID form: clients lowercase it and then require `^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`; anything else is rejected before encrypt or decrypt. (Swift's `UUID().uuidString` is uppercase; that is why lowercasing is mandatory.)
5. The AAD is passed to AES-GCM as `additionalData` (Web Crypto) / `authenticating:` (CryptoKit / swift-crypto). It is not stored anywhere; both sides recompute it.

Worked example (`userId = 3f2b8c1e-9a4d-4e6b-8c7f-1a2b3c4d5e6f`, 122 bytes):

```
00000014 73616665626f782f7661756c742d6161642f7631                      "safebox/vault-aad/v1"
00000011 7661756c742d736e617073686f742d7633                            "vault-snapshot-v3"
00000007 4132353647434d                                                "A256GCM"
00000016 70626b6466322d7368613235362b6172676f6e326964                  "pbkdf2-sha256+argon2id"
00000024 33663262386331652d396134642d346536622d386337662d316132623363346435653666  userId
```

What the AAD guarantees:

- A v3 ciphertext only decrypts for the user it was written for (defense in depth today, since keys are already per user; essential once keys can be shared, see `docs/design/pqc-sharing-design.md`).
- Changing `version`, `alg` or `kdf` in a stored envelope makes decryption fail. In particular, a v3 ciphertext relabelled as v2 (no AAD) does not decrypt.

What it does **not** guarantee: a malicious server can still return an **older, genuine** snapshot of the same user (rollback). The floor in §4B.4 only detects a rollback to an older **format** on a device that has already seen the newer one.

## 4B. Compatibility, write switch and downgrade rules

### 4B.1 Reading

Clients MUST read: `vault-snapshot-v3`, `vault-snapshot-v2` and the legacy array (§7). Any other `version` is rejected (`Unsupported vault payload format`). Format ranks: legacy = 1, v2 = 2, v3 = 3.

### 4B.2 Writing and the coordinated switch

- Writes produce **v3** when the v3 write switch is on, or when the vault is already v3 for this user (§4B.4). Otherwise they produce **v2**, exactly as in spec 1.0.
- The switch exists so that **no client writes v3 before every client can read it**. It is turned on in a coordinated release, after web and iOS implement this section and pass the vectors:
  - Web: build-time env `REACT_APP_VAULT_WRITE_V3=true` (`VAULT_WRITE_V3_ENABLED` in `frontend/src/services/vaultEnvelope.ts`). Default: off.
  - iOS: `VaultEnvelopeWritePolicy.writeV3Enabled` in `SafeBoxCrypto`. Default: off.
- **Preconditions before turning the switch on (all required):**
  1. Every client still in use reads v3. Pre-1.1 **web** clients are dangerous, not just unable to read: they set the vault version before decrypting and, on `createCredential`, swallow the read error and replace the whole vault with the new item. If such a client meets a v3 vault, it deletes the user's data.
  2. A server-side guard that rejects replacing a v3 snapshot with a lower format must cover every **update** of the snapshot. The backend guard (§4B.4 rule 4) does not cover the web's direct-to-Supabase fallback, which is the path used in production while no backend is deployed. Migration `015` (§4B.4 rule 5) provides it: it must be **applied in staging and then in production, and its post-checks run**, before the switch is turned on.
  3. Web and iOS pass the shared v3 vectors bit for bit, and the iOS app (not only `SafeBoxCore`) has been built and tested on a device.

### 4B.3 Lazy migration

There is no bulk migration. With the switch on, a v2 (or legacy) vault becomes v3 on its **next normal save** (create, edit, delete, import, master-password change). Unsaved vaults stay v2 indefinitely and remain readable.

### 4B.4 Anti-downgrade

1. **Client floor.** Each client keeps, per user and per device, the highest format it has successfully decrypted or written (the *floor*). Web: `localStorage["safebox_vault_envelope_floor:<userId>"]`. iOS: `UserDefaults` key `safebox.vault.envelope-floor.<userId>`. The floor is not secret.
2. A read whose format rank is **below the floor** fails with a downgrade error and is not decrypted.
3. A write never uses a format below `max(floor, format of the vault currently loaded)`. Once a vault is v3, a client never writes v2 over it, even with the switch off.
4. **Backend.** On `PUT /api/vault`, and on backup restore, the backend parses only the envelope's top-level `version` field of the stored and of the submitted snapshot (no decryption, no plaintext; zero-knowledge preserved) and rejects with `409 Conflict` a write whose rank is lower than the stored one.
5. **Database guard.** `docs/sql/migrations/015_vault_envelope_downgrade_guard.sql` adds a `BEFORE UPDATE` trigger on `credentials.enc_blob` and `vaults.encrypted_data` that applies the same rank rule to every **update** of the snapshot, from any writer (anon, authenticated, service_role), including the web's direct-to-Supabase fallback. It rejects with SQLSTATE `23514` (`vault envelope downgrade rejected`). **Out of scope, on purpose:** writing `NULL` (clearing), `DELETE` and `INSERT` are not checked, so clearing or deleting a v3 vault and then writing v2 is a deliberate reset, not the pre-1.1 client failure mode. A stored value with no rank (not JSON, unknown format) is not protected, so a bad stored value never locks the user out. The trigger checks the `version` label only; it is not an integrity control.

### 4B.5 `userId` stability

The AAD binds a v3 vault to `auth.users.id`. That id does not change on email change, login-password change, master-password change or KDF rotation. It **does** change if users are recreated in another Supabase project: any project migration MUST preserve `auth.users.id` (e.g. `pg_dump`/restore of `auth.users`), otherwise v3 vaults become undecryptable.

## 5. Vault Payload (inner plaintext)

### 5.1 Format

The plaintext is a **JSON array** of credential objects. There is no outer wrapper object.

```json
[<credential>, <credential>, ...]
```

### 5.2 Credential field definitions

| Field | Type | Nullable | Serialization rule |
|---|---|---|---|
| `id` | string | no | always present |
| `userId` | string | no | always present |
| `title` | string | no | always present |
| `username` | string | yes (omit) | omit if not set (`undefined`) |
| `email` | string | yes (omit) | omit if not set |
| `encryptedPassword` | string | no | always present (password field) |
| `website` | string | yes (omit) | omit if not set |
| `notes` | string | yes (`null`) | `null` is preserved; omit only if `undefined` |
| `categoryId` | string | yes (omit) | omit if undefined |
| `folderId` | string | yes (omit) | omit if undefined |
| `tags` | string[] | yes (omit) | omit if undefined |
| `isFavorite` | boolean | no | always present |
| `isHidden` | boolean | no | always present |
| `createdAt` | ISO 8601 string | no | always present |
| `updatedAt` | ISO 8601 string | no | always present |
| `itemType` | string | yes (omit) | omit if undefined |
| `totpSecret` | string \| null | yes (`null` preserved) | `null` is preserved |
| `requireMasterPassword` | boolean | yes (omit) | omit if undefined |
| `cardHolderName` | string \| null | yes (`null` preserved) | `null` is preserved |
| `cardNumber` | string \| null | yes (`null` preserved) | `null` is preserved |
| `cardBrand` | string \| null | yes (`null` preserved) | `null` is preserved |
| `cardExpMonth` | string \| null | yes (`null` preserved) | `null` is preserved |
| `cardExpYear` | string \| null | yes (`null` preserved) | `null` is preserved |
| `cardCvv` | string \| null | yes (`null` preserved) | `null` is preserved |
| `version` | number | stripped | ALWAYS omit (set to `undefined` before serialization) |

> **Critical**: the `version` field is present on `Credential` objects in memory (set to the vault version by the service layer) but MUST be stripped (`set to undefined`) before serializing into the vault payload. Failing to strip it does not break decryption, but it pollutes the plaintext payload, breaks parity with the canonical vectors, and can create cross-client divergence. The backend validates `dataHash` against the submitted `encryptedData` string; it does not know the plaintext fields inside the encrypted vault.

> **Critical**: fields typed as `string | null` have semantic meaning for `null`. `null` means "user explicitly set this to empty/removed". Do NOT convert `null` to `""` or omit the key.

> **Forward compatibility**: if a client finds fields not listed in this table, it MUST preserve them on round-trip (passthrough strategy) unless the user explicitly edits/removes those fields.

### 5.3 Key ordering in the payload

The web client uses `JSON.stringify` on a spread object, which preserves insertion order (ECMAScript 2015+). The order is determined by the property order of the `Credential` object spread.

For iOS, when re-serializing a credential that came from the server **without edits**, the safest strategy is **passthrough** — store the original parsed JSON and re-emit it as-is. This avoids any ordering divergence.

When creating or editing a credential, use the canonical key order from the table above (which matches the `Credential` interface declaration order in `frontend/src/types/index.ts`).

---

## 6. Wire Protocol (backend API)

### 6.1 GET /api/vault

Response:

```json
{
  "id": "uuid",
  "encryptedData": "{\"version\":\"vault-snapshot-v2\",\"nonce\":\"...\",\"encrypted\":\"...\"}",
  "dataHash": "hex64chars",
  "version": 3,
  "createdAt": "ISO8601",
  "updatedAt": "ISO8601",
  "storageMode": "credentials"
}
```

- `encryptedData` is a **JSON-encoded string** (the envelope JSON is itself a string value in the response object). On iOS: `let envelopeJSON = vaultApiResponse.encryptedData`
- `dataHash` is used to detect tampering; clients SHOULD verify it matches `SHA-256(encryptedData.utf8)`

### 6.2 PUT /api/vault

Request body:

```json
{
  "encryptedData": "{...envelope JSON...}",
  "dataHash": "hex64chars",
  "expectedVersion": 3
}
```

- `expectedVersion` enables optimistic locking; backend returns `409 VAULT_VERSION_CONFLICT` if the current DB version differs

### 6.3 POST /api/vault (first save)

Same body as PUT but without `expectedVersion`.

---

## 7. Legacy Vault Format

The `vaults` table (legacy) stores `encrypted_data` as a JSONB column, not a string. The service layer handles this by `JSON.stringify`-ing the JSONB value before passing it to the decrypt pipeline.

iOS clients MUST support reading the legacy format for users migrating from the web. Detection: if `decryptVaultPayload` receives an `encryptedData` that, when parsed, is an **array** (not an object with `version: "vault-snapshot-v2"`), it is a legacy snapshot.

Per-item behavior MUST match the current web implementation:

- If an item has both `encryptedPassword` **and** `passwordNonce`, decrypt that item password.
- Otherwise, preserve the item as-is (do not fail, do not drop fields).

For v1, iOS **read** support for legacy format is required. **Write** (creating/editing) never produces the legacy format: it produces `vault-snapshot-v2` or `vault-snapshot-v3` according to §4B.2.

> **Known gap (2026-12)**: the iOS client does not implement legacy (array) reading yet; it reads `vault-snapshot-v2` and `vault-snapshot-v3` only. Tracked as a known gap in the internal post-quantum readiness review (Dec 2026).

---

## 8. Test Vectors

Test vectors are maintained in `.cursor/skills/swift-crypto-parity/test-vectors.json`.

The file contains `kdfVectors`, `aeadVectors` (`vault-snapshot-v2`) and `aeadV3Vectors` (`vault-snapshot-v3`, with `userId`, AAD hex and the full canonical envelope). The iOS copy at `ios/SafeBoxCore/Tests/SafeBoxCryptoTests/Fixtures/test-vectors.json` MUST be byte-identical.

To regenerate (deterministic, same output if pipeline unchanged):

```bash
node .cursor/skills/swift-crypto-parity/generate-vectors.mjs
```

Frontend automated tests:

```bash
npm --prefix frontend test -- --watchAll=false --testPathPattern="vault-protocol"
```

---

## 9. Change Control

Any change to this document requires:

1. Update `test-vectors.json` (re-run generator)
2. Update and pass frontend Jest tests
3. Update iOS Swift implementation in the same PR
4. PR description references this spec and explains the motivation

**Never** change the serialization format without a coordinated version bump across all clients.

### 9.1 Revision history

| Version | Date | Change |
|---|---|---|
| 1.0 | — | Initial canonical spec (`vault-snapshot-v2`, legacy read). |
| 1.1 | 2026-12-03 | Adds `vault-snapshot-v3` (declared `alg`/`kdf`, AAD bound to `version`, `alg`, `kdf` and `userId`), the coordinated write switch, lazy migration and anti-downgrade rules (§4A, §4B). KDF parameters, salt and nonce sizes and the `dataHash` definition are unchanged. Motivation: internal post-quantum readiness review (Dec 2026, not versioned). |
