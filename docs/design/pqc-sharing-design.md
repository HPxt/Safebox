# SafeBox: compartilhamento pós-quântico de itens (desenho, Fase 3)

**Status:** desenho. Não há código, migração nem mudança de RLS associados a este documento.
**Data:** 03/12/2026
**Depende de:** `docs/vault-protocol-spec.md` 1.1 (envelope `vault-snapshot-v3`, AAD com prefixo de tamanho) e o relatório interno de prontidão pós-quântica (dez/2026, não versionado).

---

## 1. Objetivo e não-objetivos

**Objetivo:** permitir que um usuário compartilhe um item do cofre (senha, cartão, nota) com outro usuário SafeBox sem que o servidor (backend, Supabase, Vercel) consiga ler o item ou se passar por um dos dois. Isso precisa valer também contra um adversário que **grava o tráfego hoje** e o decifra quando existir um computador quântico (HNDL).

**Não-objetivos (por ora):**
- Esconder do servidor *quem* compartilha com *quem* (os metadados ficam visíveis).
- Revogar o que o destinatário já viu: ele pode ter copiado o segredo, e nenhuma cripto desfaz isso.
- Compartilhar pastas inteiras ou ter cofres de equipe (dá para construir em cima deste desenho depois).

**Por que é aqui que entram ML-KEM e ML-DSA:** o cofre pessoal é 100% simétrico (AES-256 com chave derivada da senha) e não precisa de criptografia assimétrica. Já o compartilhamento exige que A cifre algo **para B sem conhecer nenhum segredo de B**. Isso é encapsulamento de chave (KEM), e um KEM clássico (ECDH) cairia com um CRQC. Daí o **X-Wing** (ML-KEM-768 + X25519). Para B saber que a chave pública é mesmo de A, e não uma que o servidor colocou no lugar, entram as **assinaturas** ML-DSA-65 + Ed25519.

## 2. Visão geral

```
                 ┌──────────────── seed de identidade (32 B), cifrada com a chave do cofre ───────────────┐
                 │                                                                                      │
 usuário A ──►  HKDF ─► X-Wing (sk_A, pk_A)       ML-DSA-65 (sk_A, pk_A)       Ed25519 (sk_A, pk_A)   (idem para B)
                                                         │                            │
                                                         └── assinam o "bundle" público de A ──┘
                                                              fingerprint = SHA-256(bundle)

 compartilhar item I de A para B:
   1. item_key  = 32 bytes aleatórios                     (uma chave por item)
   2. item_ct   = AES-256-GCM(item_key, item, AAD_item)    (o item compartilhado vive fora do snapshot do cofre)
   3. (kem_ct, ss) = X-Wing.Encaps(pk_xwing_B)            (só B consegue Decaps)
   4. wrap_key  = HKDF-SHA256(ss, info = contexto || ids || fingerprint_B)
   5. wrapped   = AES-256-GCM(wrap_key, item_key, AAD_share)
   6. sig_A     = ML-DSA-65 + Ed25519 sobre o registro de compartilhamento
   B: verifica sig_A e o fingerprint de A → Decaps → wrap_key → item_key → decifra o item
```

## 3. Componentes

### 3.1 Identidade do usuário (um par de chaves híbrido por usuário)

- **Seed de identidade:** 32 bytes aleatórios gerados no primeiro uso do compartilhamento. Dela saem três seeds independentes, com separação de domínio:
  - `seed_xwing  = HKDF-SHA256(seed, salt = "", info = "safebox/identity/xwing/v1", 32)`
  - `seed_mldsa  = HKDF-SHA256(seed, salt = "", info = "safebox/identity/mldsa65/v1", 32)` (o ξ de 32 B do FIPS 204)
  - `seed_ed25519 = HKDF-SHA256(seed, salt = "", info = "safebox/identity/ed25519/v1", 32)`
- **Armazenamento da seed:** cifrada com a **chave do cofre** (a mesma derivada pela KDF do spec §2), em AES-256-GCM com AAD = `LP("safebox/identity-aad/v1") || LP(key_version) || LP(userId)`, no mesmo formato de prefixo de tamanho do §4A.3. O servidor guarda só o ciphertext. Isso traz consequências:
  - **Troca de senha-mestra:** a seed precisa ser **recifrada** com a chave nova, junto com o snapshot do cofre e no mesmo fluxo de rollback de `MasterPasswordSettings`.
  - **Senha-mestra perdida:** perde-se a identidade, e os compartilhamentos recebidos ficam ilegíveis (igual ao cofre).
- **Por que derivar tudo de uma seed só:** há um único segredo de 32 B para proteger, sincronizar e recifrar. Os três pares são reconstruídos de forma determinística em qualquer dispositivo (web e iOS).
  - **Gate:** confirmar que as duas bibliotecas aceitam gerar as chaves a partir da seed. O noble aceita `keygen(seed)`. No CryptoKit, o inicializador por *seed representation* de `MLDSA65.PrivateKey` e de `XWingMLKEM768X25519.PrivateKey` **não foi verificado** neste documento. Se não existir, a alternativa é guardar as chaves privadas serializadas, e não só a seed.

### 3.2 Bundle público e fingerprint

```json
{"v":"safebox-identity-v1","userId":"<uuid>","keyVersion":1,
 "xwing":"<b64 1216 B>","mldsa65":"<b64 1952 B>","ed25519":"<b64 32 B>","createdAt":"<ISO8601>"}
```

- Serialização canônica (mesma regra do spec §4.2: ordem fixa, sem espaços).
- **Assinatura composta:** `sig = (ML-DSA-65.Sign(bundle), Ed25519.Sign(bundle))`. Um bundle só é válido **se as duas assinaturas verificarem** (AND, nunca OR). Assim, um atacante precisa quebrar as duas: o ML-DSA protege contra o CRQC e o Ed25519 protege contra uma falha ainda não descoberta no ML-DSA.
- **Fingerprint:** `SHA-256(bundle_canônico)`, exibido como 60 dígitos em 12 blocos de 5 (como os *safety numbers* do Signal) e como QR code.

**Atenção:** a autoassinatura **não** impede que o servidor troque a chave. Um servidor malicioso pode gerar um bundle inteiro novo, com assinaturas válidas e o `userId` de B. O que impede a troca é:
1. **Verificação fora de banda:** A e B comparam o fingerprint pessoalmente (QR) ou por outro canal.
2. **Pinagem (TOFU):** o cliente de A guarda o fingerprint de B na primeira vez que o vê, num registro cifrado dentro do próprio cofre de A, e bloqueia o compartilhamento se ele mudar, até haver nova verificação.
3. **Rotação encadeada:** um bundle novo (`keyVersion + 1`) só é aceito automaticamente se vier assinado também pelas chaves do bundle pinado anterior. Sem isso, vale o mesmo alerta de "a chave do contato mudou".
4. **Futuro (opcional):** um log de transparência de chaves (no estilo CONIKS ou Key Transparency) para detectar substituição mesmo antes da verificação manual.

**Risco residual explícito:** no **primeiro** compartilhamento com alguém ainda não verificado, quem protege é só o TOFU. O app deve mostrar "não verificado" com destaque e oferecer a verificação por QR antes de compartilhar.

### 3.3 Chave por item e onde o item compartilhado fica

Hoje o cofre é **um único snapshot cifrado** (spec §4/§4A), e não dá para compartilhar um item de dentro dele sem expor o resto. Por isso:

- Um item compartilhado passa a existir **fora do snapshot**, como objeto próprio `shared-item-v1`:
  ```
  item_ct = AES-256-GCM(item_key, item_json,
            AAD = LP("safebox/shared-item-aad/v1") || LP(itemId) || LP(itemVersion) || LP("A256GCM"))
  ```
- O snapshot do dono passa a guardar só uma **referência** ao item (`itemId`) e a `item_key`, protegidas pelo envelope v3 do dono.
- A `item_key` tem 32 bytes de CSPRNG e é **nova a cada revogação** (seção 5.4).

### 3.4 Encapsulamento para o destinatário (KEM-DEM)

Registro de compartilhamento `share-record-v1` (um por destinatário e por item):

| Campo | Conteúdo |
|---|---|
| `v` | `"safebox-share-v1"` |
| `kem` | `"xwing-mlkem768-x25519"` |
| `kdf` | `"hkdf-sha256"` |
| `aead` | `"A256GCM"` |
| `sig` | `"mldsa65+ed25519"` |
| `itemId`, `itemVersion` | identificam o item e a versão compartilhados |
| `senderId`, `senderKeyVersion` | quem compartilhou e qual bundle dele assina |
| `recipientId`, `recipientKeyVersion`, `recipientFingerprint` | para quem, e com qual chave pinada |
| `kemCt` | 1120 B (X-Wing) |
| `wrapNonce`, `wrappedItemKey` | 12 B e 32 + 16 B |
| `sigMlDsa`, `sigEd25519` | 3309 B e 64 B, sobre todos os campos acima em forma canônica |

```
(kemCt, ss) = X-Wing.Encaps(recipient.xwing_pk)
wrap_key    = HKDF-SHA256(ikm = ss, salt = "",
                info = LP("safebox/share-wrap/v1") || LP(itemId) || LP(itemVersion)
                    || LP(senderId) || LP(recipientId) || LP(recipientFingerprint), L = 32)
wrapped     = AES-256-GCM(wrap_key, nonce = wrapNonce, item_key,
                AAD = LP("safebox/share-aad/v1") || LP(v) || LP(kem) || LP(kdf) || LP(aead) || LP(itemId) || LP(recipientId))
```

Decisões:
- **KEM-DEM próprio em vez de HPKE:**
  - O CryptoKit tem a ciphersuite HPKE `XWingMLKEM768X25519_SHA256_AES_GCM_256`, mas na web não há HPKE com X-Wing numa biblioteca auditada.
  - Um KEM-DEM simples (Encaps → HKDF → AES-GCM), com vetores compartilhados, é implementável igual nos dois clientes.
  - Pode ser revisto se as duas plataformas passarem a ter HPKE-X-Wing interoperável e testado com vetores.
- **Fail closed:** `kem`, `kdf`, `aead` e `sig` ficam numa lista fixa, e qualquer outro valor é rejeitado (a mesma regra do §4A.1). É a agilidade criptográfica: um algoritmo futuro entra como valor novo registrado.
- **Autenticação do remetente:** o X-Wing é anônimo (qualquer um pode encapsular para B). Por isso A assina o registro, e B só aceita registros cuja assinatura composta verifique contra o bundle **pinado** de A.

## 4. Tamanhos (bytes)

| Primitiva | Chave pública | Chave privada | Ciphertext / assinatura | Segredo |
|---|---|---|---|---|
| X-Wing (ML-KEM-768 + X25519) | 1216 | 32 (seed) | 1120 | 32 |
| ML-KEM-768 (componente) | 1184 | 2400 (ou seed de 64) | 1088 | 32 |
| X25519 (componente) | 32 | 32 | 32 | 32 |
| ML-DSA-65 | 1952 | 4032 (ou seed de 32) | 3309 | — |
| Ed25519 | 32 | 32 (seed) | 64 | — |
| Assinatura composta ML-DSA-65 + Ed25519 | 1984 | — | 3373 | — |

Estimativas por objeto (antes do base64, que soma ~33%):
- **Bundle público:** 1216 + 1952 + 32 + ~120 de metadados ≈ **3,3 KB**. Assinado: ≈ **6,7 KB**.
- **Registro de compartilhamento** (por destinatário e por item): 1120 + 12 + 48 + 3373 + ~200 de metadados ≈ **4,7 KB** (≈ 6,3 KB em base64).
- **Seed de identidade cifrada:** 32 + 16 de tag + 12 de nonce = **60 B**.

## 5. Fluxos

1. **Criar identidade** (primeiro uso): gera a seed → deriva os pares → publica o bundle assinado → guarda a seed cifrada com a chave do cofre.
2. **Verificar contato:** os dois abrem a tela "verificar", leem o QR um do outro (ou comparam os 60 dígitos) → o fingerprint fica pinado como "verificado".
3. **Compartilhar:** A busca o bundle de B → verifica as duas assinaturas → compara com o fingerprint pinado (ou faz TOFU com aviso) → gera ou usa a `item_key` → cria e assina o `share-record-v1` → envia.
4. **Revogar:** apaga o registro de B **e** gira a chave: nova `item_key`, recifra o item, recria os registros para quem continua. Apagar sem girar não basta, porque B pode ter guardado a `item_key`.
5. **Rotacionar a própria identidade:** gera um bundle `keyVersion + 1`, assinado pelas chaves novas **e** pelas antigas → os contatos aceitam automaticamente.
6. **Troca de senha-mestra:** recifra a seed de identidade no mesmo fluxo atômico do snapshot.

## 6. Bibliotecas candidatas (status verificado em 03/12/2026)

| Plataforma | Biblioteca | Uso | Status de auditoria (verificado na fonte) |
|---|---|---|---|
| Web | `@noble/post-quantum` 0.7.1 (27/08/2026) | X-Wing (`ml_kem768_x25519`), ML-DSA-65 (`ml_dsa65`) | **Sem auditoria independente.** O README diz: "has not been independently audited yet". Há uma autoauditoria na 0.6.1 (abr/2026) e um estudo de reprodutibilidade ACVP sobre a 0.7.0, que **não é auditoria**. **Não promete tempo constante.** O X-Wing é testado contra o `draft-connolly-cfrg-xwing-kem-10`. |
| Web | `@noble/curves` 2.4.0 | Ed25519 | **Auditada:** Trail of Bits (v2.3.0, ago/2026, escopo total), Cure53 (v1.6.0, set/2024) e Kudelski (v1.2.0, set/2023). |
| Web | `@noble/hashes` 2.4.0 | HKDF-SHA256, SHA-256, SHA3 | **Auditada** pela Cure53 (v1.0.0, jan/2022). `sha3-addons` e `argon2` ficaram fora do escopo. Faz autoauditorias com IA desde abr/2026. |
| iOS | CryptoKit (iOS/macOS 26+) | `XWingMLKEM768X25519`, `MLDSA65`, `MLKEM768`, `Curve25519.Signing`, HPKE `XWingMLKEM768X25519_SHA256_AES_GCM_256` | Biblioteca do sistema da Apple. Pela documentação da Apple: o X-Wing implementa o **`draft-connolly-cfrg-xwing-kem-06`**; existem `SecureEnclave.MLKEM768` e `SecureEnclave.MLDSA65`; **não existe** X-Wing no Secure Enclave. |

### 6.1 Gates obrigatórios antes de escrever código

1. **Interoperabilidade X-Wing draft-06 (CryptoKit) × draft-10 (noble): não verificada.** Antes de qualquer código de produção, gere vetores cruzados (Encaps no noble → Decaps no CryptoKit e vice-versa, e chaves derivadas da mesma seed). Se divergirem:
   - (a) implementar o combinador X-Wing no iOS a partir de `MLKEM768` + `Curve25519.KeyAgreement` + SHA3-256, seguindo o mesmo draft do noble; ou
   - (b) fixar as duas pontas na versão publicada como RFC.
   O gate é o mesmo do `swift-crypto-parity`: vetores idênticos bit a bit nos dois clientes.
2. **Deployment target:** o iOS está em **16.0**, e as APIs pós-quânticas do CryptoKit exigem **iOS 26**. Há duas opções, e a escolha é do dono:
   - (a) liberar o compartilhamento só em iOS 26+ (`if #available(iOS 26, *)`), mostrando "atualize o iOS" nos aparelhos mais antigos;
   - (b) avaliar se o `swift-crypto` (já é dependência, 3.15.1) expõe ML-KEM, ML-DSA e X-Wing em `_CryptoExtras` com a mesma interface. **Isso não foi verificado.**
3. **Secure Enclave:** como a identidade é **por usuário** e precisa existir também na web, as chaves privadas **não podem** ficar presas no Secure Enclave. Uma evolução possível são chaves de dispositivo (ML-DSA-65 no Secure Enclave) certificadas pela identidade do usuário. Isso fica fora deste desenho.
4. **Tempo constante na web:** o noble avisa que não garante tempo constante. O risco é menor num cliente que assina poucas vezes, sob ação do usuário, e sem um adversário que meça tempo localmente. Mesmo assim, fica registrado. Reavaliar quando houver ML-KEM/ML-DSA nativos no WebCrypto ou uma alternativa WASM auditada.

## 7. Modelo de ameaças

Ativos: o conteúdo dos itens compartilhados, as `item_key`, as seeds de identidade, a integridade das chaves públicas e o grafo de compartilhamento (metadados).

| # | Ameaça | Ator | Mitigação | Risco residual |
|---|---|---|---|---|
| T1 | Gravar registros de compartilhamento hoje e decifrar com um CRQC (HNDL) | rede ou servidor | X-Wing: segue seguro se **ML-KEM-768 ou X25519** resistir | Baixo |
| T2 | Servidor troca a chave pública de B pela dele (MITM do compartilhamento) | servidor ou Supabase | Fingerprint verificado fora de banda, pinagem TOFU, rotação encadeada | Primeiro compartilhamento sem verificação (TOFU) |
| T3 | Forjar a assinatura do bundle ou do registro com um CRQC | futuro | Assinatura composta: precisa quebrar ML-DSA-65 **e** Ed25519 | Baixo |
| T4 | Injetar um compartilhamento falso "de A" para B | servidor ou outro usuário | Registro assinado pela identidade pinada de A | Baixo |
| T5 | Reenviar um registro antigo (versão velha do item) | servidor | `itemVersion` assinada; o cliente mantém a maior versão vista | O servidor pode **suprimir** registros (disponibilidade) |
| T6 | Downgrade de algoritmo no registro | servidor | Campos de algoritmo no AAD e na assinatura; lista fixa (fail closed) | Baixo |
| T7 | Revogação ineficaz | ex-destinatário | Gira a `item_key` e recifra; recria os registros para quem fica | Quem já viu, viu |
| T8 | Senha-mestra comprometida | atacante com a senha | Igual ao cofre. A seed de identidade cai junto; o procedimento é rotacionar a identidade (fluxo 5) e girar as chaves dos itens | Alto, como no cofre |
| T9 | Cliente web comprometido (JS servido malicioso, XSS) | quem controla o JS entregue | CSP, SRI; certificados PQ dependem dos provedores (Vercel, CAs) | Alto e inerente a cofres web |
| T10 | Vazamento de metadados (quem compartilha com quem, quando, quanto) | servidor | Não mitigado (não-objetivo) | Aceito |
| T11 | Canal lateral de tempo nas operações em JS | adversário local | Poucas operações, sempre por ação do usuário | Baixo, registrado |
| T12 | Interop draft-06 × draft-10 gera falha ou, pior, um KEM inconsistente | implementação | Gate 6.1.1 com vetores cruzados | Bloqueante até ser resolvido |

## 8. Modelo de dados (proposta; **migração só com aprovação**)

```
user_identity_keys(user_id uuid, key_version int, public_bundle text, sig_mldsa65 bytea, sig_ed25519 bytea,
                   enc_identity_seed text, created_at timestamptz, primary key (user_id, key_version))
shared_items(item_id uuid primary key, owner_id uuid, item_version int, item_ct text, updated_at timestamptz)
item_shares(id uuid primary key, item_id uuid, recipient_id uuid, share_record text, created_at timestamptz)
```

RLS esperada:
- `public_bundle`: leitura para qualquer usuário autenticado; escrita só pelo próprio dono.
- `enc_identity_seed`: só o dono lê e escreve.
- `item_shares`: o dono escreve; o destinatário lê o que é dele.
- `shared_items`: o dono escreve; quem tem um `item_shares` ativo lê.

Nada disto foi criado.

## 9. Perguntas em aberto

1. O CryptoKit aceita criar chaves `MLDSA65` e `XWingMLKEM768X25519` a partir de uma seed de 32 B? (seção 3.1)
2. Qual versão do X-Wing fixar enquanto não sai a RFC? (gate 6.1.1)
3. O compartilhamento fica só em iOS 26+, ou o `_CryptoExtras` do swift-crypto atende o iOS 16? (gate 6.1.2)
4. A verificação de fingerprint é obrigatória antes do primeiro compartilhamento ou só recomendada? (T2)

## Fontes

- Apple CryptoKit, `XWingMLKEM768X25519` (cita o draft-connolly-cfrg-xwing-kem-06), `MLDSA65`, `MLKEM768`, `SecureEnclave`, `HPKE.Ciphersuite`: https://developer.apple.com/documentation/cryptokit
- `@noble/post-quantum` README, seção Security: https://github.com/paulmillr/noble-post-quantum
- `@noble/curves` README, seção Security: https://github.com/paulmillr/noble-curves
- `@noble/hashes` README, seção Security: https://github.com/paulmillr/noble-hashes
- X-Wing: https://datatracker.ietf.org/doc/html/draft-connolly-cfrg-xwing-kem-10
- FIPS 203 (ML-KEM) e FIPS 204 (ML-DSA): https://csrc.nist.gov/pubs/fips/203/final e https://csrc.nist.gov/pubs/fips/204/final
