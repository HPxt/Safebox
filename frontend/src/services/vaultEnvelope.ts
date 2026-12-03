/**
 * Vault envelope codec: legacy array, vault-snapshot-v2 and vault-snapshot-v3.
 *
 * Source of truth: docs/vault-protocol-spec.md (v1.1, §4, §4A, §4B).
 * Any change here requires regenerating .cursor/skills/swift-crypto-parity/test-vectors.json
 * and keeping ios/SafeBoxCore/Sources/SafeBoxCrypto/VaultEnvelopeCodec.swift in parity.
 */
import CryptoService from './cryptoService'

export const VAULT_ENVELOPE_V2 = 'vault-snapshot-v2' as const
export const VAULT_ENVELOPE_V3 = 'vault-snapshot-v3' as const
export const VAULT_V3_ALG = 'A256GCM' as const
export const VAULT_V3_KDF = 'pbkdf2-sha256+argon2id' as const
export const VAULT_AAD_CONTEXT = 'safebox/vault-aad/v1'

/**
 * Coordinated v3 write switch (spec §4B.2). Off by default: no client may write v3
 * before every client (web and iOS) can read it. Turned on at build time with
 * REACT_APP_VAULT_WRITE_V3=true.
 */
export const VAULT_WRITE_V3_ENABLED: boolean = process.env.REACT_APP_VAULT_WRITE_V3 === 'true'

export type VaultEnvelopeV2 = {
  version: typeof VAULT_ENVELOPE_V2
  nonce: string
  encrypted: string
}

export type VaultEnvelopeV3 = {
  version: typeof VAULT_ENVELOPE_V3
  alg: typeof VAULT_V3_ALG
  kdf: typeof VAULT_V3_KDF
  nonce: string
  encrypted: string
}

export type VaultEnvelopeFormat = 'legacy' | 'v2' | 'v3'

export const VAULT_FORMAT_RANK: Record<VaultEnvelopeFormat, number> = {
  legacy: 1,
  v2: 2,
  v3: 3,
}

export type ParsedVaultPayload =
  | { format: 'legacy'; items: unknown[] }
  | { format: 'v2'; envelope: VaultEnvelopeV2 }
  | { format: 'v3'; envelope: VaultEnvelopeV3 }

export type VaultEnvelopeErrorCode =
  | 'UNSUPPORTED_FORMAT'
  | 'UNSUPPORTED_ALGORITHM'
  | 'INVALID_ENVELOPE'
  | 'INVALID_USER_ID'
  | 'DOWNGRADE'

export class VaultEnvelopeError extends Error {
  readonly code: VaultEnvelopeErrorCode

  constructor(code: VaultEnvelopeErrorCode, message: string) {
    super(message)
    this.name = 'VaultEnvelopeError'
    this.code = code
  }
}

const CANONICAL_UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/

/** Spec §4A.3 rule 4: lowercase, then require the canonical UUID form. */
export function canonicalUserId(userId: string): string {
  const normalized = typeof userId === 'string' ? userId.toLowerCase() : ''
  if (!CANONICAL_UUID.test(normalized)) {
    throw new VaultEnvelopeError('INVALID_USER_ID', 'Invalid user id for vault AAD')
  }
  return normalized
}

function lengthPrefixed(value: string): Uint8Array {
  const bytes = new TextEncoder().encode(value)
  const out = new Uint8Array(4 + bytes.length)
  new DataView(out.buffer).setUint32(0, bytes.length, false)
  out.set(bytes, 4)
  return out
}

/**
 * AAD = LP(context) || LP(version) || LP(alg) || LP(kdf) || LP(userId)
 * LP(x) = uint32_be(len(utf8(x))) || utf8(x)
 */
export function buildVaultAad(fields: {
  version: string
  alg: string
  kdf: string
  userId: string
}): Uint8Array {
  const parts = [
    VAULT_AAD_CONTEXT,
    fields.version,
    fields.alg,
    fields.kdf,
    canonicalUserId(fields.userId),
  ].map(lengthPrefixed)

  const total = parts.reduce((sum, part) => sum + part.length, 0)
  const aad = new Uint8Array(total)
  let offset = 0
  for (const part of parts) {
    aad.set(part, offset)
    offset += part.length
  }
  return aad
}

/** Canonical JSON (spec §4.2 / §4A.2): fixed key order, no whitespace. */
export function serializeVaultEnvelope(envelope: VaultEnvelopeV2 | VaultEnvelopeV3): string {
  const field = (key: string, value: string) => `${JSON.stringify(key)}:${JSON.stringify(value)}`

  if (envelope.version === VAULT_ENVELOPE_V3) {
    return '{' + [
      field('version', envelope.version),
      field('alg', envelope.alg),
      field('kdf', envelope.kdf),
      field('nonce', envelope.nonce),
      field('encrypted', envelope.encrypted),
    ].join(',') + '}'
  }

  return '{' + [
    field('version', envelope.version),
    field('nonce', envelope.nonce),
    field('encrypted', envelope.encrypted),
  ].join(',') + '}'
}

const isNonEmptyString = (value: unknown): value is string => typeof value === 'string' && value.length > 0

/** Spec §4B.1: legacy, v2 and v3 are readable; everything else is rejected (fail closed). */
export function parseVaultPayload(encryptedData: string): ParsedVaultPayload {
  const parsed: unknown = JSON.parse(encryptedData)

  if (Array.isArray(parsed)) {
    return { format: 'legacy', items: parsed }
  }

  if (!parsed || typeof parsed !== 'object') {
    throw new VaultEnvelopeError('UNSUPPORTED_FORMAT', 'Unsupported vault payload format')
  }

  const record = parsed as Record<string, unknown>

  if (record.version === VAULT_ENVELOPE_V2) {
    if (!isNonEmptyString(record.nonce) || !isNonEmptyString(record.encrypted)) {
      throw new VaultEnvelopeError('INVALID_ENVELOPE', 'Invalid vault envelope')
    }
    return {
      format: 'v2',
      envelope: { version: VAULT_ENVELOPE_V2, nonce: record.nonce, encrypted: record.encrypted },
    }
  }

  if (record.version === VAULT_ENVELOPE_V3) {
    if (record.alg !== VAULT_V3_ALG || record.kdf !== VAULT_V3_KDF) {
      throw new VaultEnvelopeError('UNSUPPORTED_ALGORITHM', 'Unsupported vault envelope algorithm')
    }
    if (!isNonEmptyString(record.nonce) || !isNonEmptyString(record.encrypted)) {
      throw new VaultEnvelopeError('INVALID_ENVELOPE', 'Invalid vault envelope')
    }
    return {
      format: 'v3',
      envelope: {
        version: VAULT_ENVELOPE_V3,
        alg: VAULT_V3_ALG,
        kdf: VAULT_V3_KDF,
        nonce: record.nonce,
        encrypted: record.encrypted,
      },
    }
  }

  throw new VaultEnvelopeError('UNSUPPORTED_FORMAT', 'Unsupported vault payload format')
}

export async function encryptVaultV2(plaintext: string, key: CryptoKey, nonce?: string): Promise<VaultEnvelopeV2> {
  const result = await CryptoService.encrypt(plaintext, key, nonce)
  return { version: VAULT_ENVELOPE_V2, nonce: result.nonce, encrypted: result.encrypted }
}

export async function decryptVaultV2(envelope: VaultEnvelopeV2, key: CryptoKey): Promise<string> {
  return CryptoService.decrypt(envelope.encrypted, key, envelope.nonce)
}

export async function encryptVaultV3(
  plaintext: string,
  key: CryptoKey,
  userId: string,
  nonce?: string,
): Promise<VaultEnvelopeV3> {
  const aad = buildVaultAad({ version: VAULT_ENVELOPE_V3, alg: VAULT_V3_ALG, kdf: VAULT_V3_KDF, userId })
  const result = await CryptoService.encrypt(plaintext, key, nonce, aad)
  return {
    version: VAULT_ENVELOPE_V3,
    alg: VAULT_V3_ALG,
    kdf: VAULT_V3_KDF,
    nonce: result.nonce,
    encrypted: result.encrypted,
  }
}

/** The AAD is rebuilt from the parsed envelope fields and the session userId (never from the payload). */
export async function decryptVaultV3(envelope: VaultEnvelopeV3, key: CryptoKey, userId: string): Promise<string> {
  const aad = buildVaultAad({ version: envelope.version, alg: envelope.alg, kdf: envelope.kdf, userId })
  return CryptoService.decrypt(envelope.encrypted, key, envelope.nonce, aad)
}

// ---------------------------------------------------------------------------
// Anti-downgrade floor (spec §4B.4). Not secret; stored per user and per device.
// ---------------------------------------------------------------------------

const FLOOR_KEY_PREFIX = 'safebox_vault_envelope_floor:'

const isKnownRank = (rank: number): boolean =>
  Object.values(VAULT_FORMAT_RANK).includes(rank)

export function getEnvelopeFloor(userId: string): number {
  try {
    const raw = localStorage.getItem(FLOOR_KEY_PREFIX + canonicalUserId(userId))
    const rank = raw === null ? 0 : Number.parseInt(raw, 10)
    return isKnownRank(rank) ? rank : 0
  } catch {
    return 0
  }
}

export function raiseEnvelopeFloor(userId: string, format: VaultEnvelopeFormat): void {
  const rank = VAULT_FORMAT_RANK[format]
  if (rank <= getEnvelopeFloor(userId)) {
    return
  }
  try {
    localStorage.setItem(FLOOR_KEY_PREFIX + canonicalUserId(userId), String(rank))
  } catch {
    // Storage unavailable: the in-memory checks in credentialsService still apply.
  }
}

export function assertNotBelowFloor(userId: string, format: VaultEnvelopeFormat): void {
  if (VAULT_FORMAT_RANK[format] < getEnvelopeFloor(userId)) {
    throw new VaultEnvelopeError(
      'DOWNGRADE',
      'Vault envelope downgrade detected: this device already read a newer vault format',
    )
  }
}

/**
 * Spec §4B.2/§4B.4: write v3 when the switch is on, or when this user's vault is already v3
 * (persisted floor or the vault currently loaded). Never write below that.
 */
export function chooseWriteFormat(
  userId: string,
  currentFormat: VaultEnvelopeFormat | null,
  writeV3Enabled: boolean = VAULT_WRITE_V3_ENABLED,
): 'v2' | 'v3' {
  const floor = Math.max(
    getEnvelopeFloor(userId),
    currentFormat ? VAULT_FORMAT_RANK[currentFormat] : 0,
  )
  return writeV3Enabled || floor >= VAULT_FORMAT_RANK.v3 ? 'v3' : 'v2'
}
