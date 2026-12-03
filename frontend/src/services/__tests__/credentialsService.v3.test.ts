/**
 * credentialsService + vault-snapshot-v3: read paths (legacy/v2/v3), sticky v3 writes,
 * anti-downgrade and "an unreadable vault is never overwritten".
 * Supabase and the backend are mocked; nothing here talks to a network.
 */
import CryptoService from '../cryptoService'
import { backendRequest } from '../backendApi'
import { supabase } from '../../config/supabase'
import { credentialsService } from '../credentialsService'
import { VAULT_ENVELOPE_V2, VAULT_ENVELOPE_V3, raiseEnvelopeFloor } from '../vaultEnvelope'

jest.mock('../../config/supabase', () => ({
  supabase: {
    auth: { getSession: jest.fn(), getUser: jest.fn() },
    from: jest.fn(),
  },
}))

jest.mock('../backendApi', () => ({
  backendRequest: jest.fn(),
}))

// eslint-disable-next-line @typescript-eslint/no-var-requires
const vectors = require('../../../../.cursor/skills/swift-crypto-parity/test-vectors.json')

const v3Vector = vectors.aeadV3Vectors[0]
const v2Vector = vectors.aeadVectors[0]
const kdf = vectors.kdfVectors.find((k: { name: string }) => k.name === v3Vector.kdfVectorRef)

const mockedBackend = backendRequest as jest.MockedFunction<typeof backendRequest>
const mockedGetSession = supabase.auth.getSession as unknown as jest.Mock

const vaultRecord = (encryptedData: string, version = 5) => ({
  id: 'vault-row-1',
  encryptedData,
  dataHash: 'unused-by-client-read',
  version,
  createdAt: '2026-01-01T00:00:00.000Z',
  updatedAt: '2026-01-01T00:00:00.000Z',
  storageMode: 'credentials' as const,
})

const signInAs = (userId: string) => {
  mockedGetSession.mockResolvedValue({ data: { session: { user: { id: userId, email: 'a@example.com' } } } })
}

const writesSent = () => mockedBackend.mock.calls.filter(([, init]) => init?.method === 'PUT' || init?.method === 'POST')

describe('credentialsService with vault-snapshot-v3', () => {
  beforeAll(async () => {
    const key = await crypto.subtle.importKey('raw', Buffer.from(kdf.derivedKeyHex, 'hex'), 'AES-GCM', true, ['encrypt', 'decrypt'])
    await CryptoService.storeKey(key)
  })

  beforeEach(() => {
    localStorage.clear()
    mockedBackend.mockReset()
    credentialsService.lockVault()
  })

  test('reads a v3 vault for the right user', async () => {
    signInAs(v3Vector.userId)
    mockedBackend.mockResolvedValueOnce(vaultRecord(v3Vector.canonicalEnvelopeJsonUtf8))

    const credentials = await credentialsService.getCredentials()

    const expected = JSON.parse(v3Vector.plaintextJsonUtf8)
    expect(credentials).toHaveLength(expected.length)
    expect(credentials[0].id).toBe(expected[0].id)
    expect(credentials[0].notes).toBeNull()
  })

  test('a v3 vault does not open under another userId', async () => {
    signInAs(v3Vector.otherUserId)
    mockedBackend.mockResolvedValueOnce(vaultRecord(v3Vector.canonicalEnvelopeJsonUtf8))

    await expect(credentialsService.getCredentials()).rejects.toBeDefined()
  })

  test('once the vault is v3, saves stay v3 even with the write switch off', async () => {
    signInAs(v3Vector.userId)
    mockedBackend
      .mockResolvedValueOnce(vaultRecord(v3Vector.canonicalEnvelopeJsonUtf8)) // GET inside updateCredential
      .mockImplementationOnce(async (_path, init) => vaultRecord(JSON.parse(String(init?.body)).encryptedData, 6)) // PUT

    const [first] = JSON.parse(v3Vector.plaintextJsonUtf8)
    await credentialsService.updateCredential(first.id, { title: 'Renamed', password: 'new-secret' })

    const [, putInit] = writesSent()[0]
    const body = JSON.parse(String(putInit?.body))
    expect(body.expectedVersion).toBe(5)
    expect(JSON.parse(body.encryptedData).version).toBe(VAULT_ENVELOPE_V3)
  })

  test('a v2 vault keeps being written as v2 while the switch is off (spec 1.0 behaviour)', async () => {
    signInAs(v3Vector.userId)
    mockedBackend
      .mockResolvedValueOnce(vaultRecord(v2Vector.canonicalEnvelopeJsonUtf8))
      .mockImplementationOnce(async (_path, init) => vaultRecord(JSON.parse(String(init?.body)).encryptedData, 6))

    const [first] = JSON.parse(v2Vector.plaintextJsonUtf8)
    await credentialsService.updateCredential(first.id, { title: 'Renamed', password: 'new-secret' })

    const [, putInit] = writesSent()[0]
    expect(JSON.parse(JSON.parse(String(putInit?.body)).encryptedData).version).toBe(VAULT_ENVELOPE_V2)
  })

  test('a v2 vault served after this device saw v3 is rejected and nothing is written', async () => {
    signInAs(v3Vector.userId)
    raiseEnvelopeFloor(v3Vector.userId, 'v3')
    mockedBackend.mockResolvedValue(vaultRecord(v2Vector.canonicalEnvelopeJsonUtf8))

    await expect(credentialsService.getCredentials()).rejects.toThrow('downgrade')
    await expect(credentialsService.createCredential({ title: 'x', password: 'y' })).rejects.toThrow('downgrade')
    expect(writesSent()).toHaveLength(0)
  })

  test('creating an item never replaces a vault that failed to decrypt', async () => {
    signInAs(v3Vector.otherUserId) // wrong user => AES-GCM authentication fails
    mockedBackend.mockResolvedValue(vaultRecord(v3Vector.canonicalEnvelopeJsonUtf8))

    await expect(credentialsService.createCredential({ title: 'x', password: 'y' })).rejects.toBeDefined()
    expect(writesSent()).toHaveLength(0)
  })

  test('legacy array vaults are still readable', async () => {
    signInAs(v3Vector.userId)
    mockedBackend.mockResolvedValueOnce(vaultRecord('[{"id":"legacy-1","title":"Old","encryptedPassword":"plain"}]'))

    const credentials = await credentialsService.getCredentials()
    expect(credentials[0].id).toBe('legacy-1')
  })
})
