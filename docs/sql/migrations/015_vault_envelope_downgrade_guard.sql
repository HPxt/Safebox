-- SafeBox 015: impedir downgrade do formato do envelope do cofre no banco
--
-- Contexto: docs/vault-protocol-spec.md §4B.2 e §4B.4 (regra 5).
-- Clientes web anteriores ao spec 1.1, quando encontram um cofre vault-snapshot-v3,
-- falham na leitura e regravam o cofre inteiro so com o item novo, em formato v2.
-- O fallback do web grava direto no Supabase (PostgREST), entao a checagem do
-- backend (VaultSnapshotService) nao cobre esse caminho. Este trigger cobre todos.
--
-- Regra: um UPDATE nao pode trocar o snapshot por um formato de rank menor.
--   rank: legado (array JSON) = 1, vault-snapshot-v2 = 2, vault-snapshot-v3 = 3,
--         qualquer outra coisa = 0.
-- Exceções intencionais:
--   - gravar NULL (limpar o cofre, VaultSnapshotRepository.clearVault) e permitido;
--   - INSERT nao e checado (nao ha linha anterior para comparar).
-- Zero-knowledge: le apenas o campo "version" do envelope; nada e decifrado.
--
-- Vale para todos os papeis (anon, authenticated e service_role).
-- Erro: SQLSTATE 23514 (check_violation), mensagem 'vault envelope downgrade rejected'.

CREATE OR REPLACE FUNCTION public.prevent_vault_envelope_downgrade()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  payloads text[];
  ranks int[] := ARRAY[0, 0];
  doc jsonb;
  i int;
BEGIN
  IF TG_TABLE_NAME = 'credentials' THEN
    payloads := ARRAY[OLD.enc_blob, NEW.enc_blob];
  ELSIF TG_TABLE_NAME = 'vaults' THEN
    payloads := ARRAY[OLD.encrypted_data::text, NEW.encrypted_data::text];
  ELSE
    RAISE EXCEPTION 'prevent_vault_envelope_downgrade: unexpected table %', TG_TABLE_NAME;
  END IF;

  -- Limpar o cofre (NULL) e permitido.
  IF payloads[2] IS NULL THEN
    RETURN NEW;
  END IF;

  FOR i IN 1..2 LOOP
    IF payloads[i] IS NOT NULL THEN
      BEGIN
        doc := payloads[i]::jsonb;
      EXCEPTION WHEN invalid_text_representation THEN
        doc := NULL;
      END;

      ranks[i] := CASE
        WHEN doc IS NULL THEN 0
        WHEN jsonb_typeof(doc) = 'array' THEN 1
        WHEN jsonb_typeof(doc) = 'object' THEN
          CASE doc->>'version'
            WHEN 'vault-snapshot-v2' THEN 2
            WHEN 'vault-snapshot-v3' THEN 3
            ELSE 0
          END
        ELSE 0
      END;
    END IF;
  END LOOP;

  IF ranks[2] < ranks[1] THEN
    RAISE EXCEPTION 'vault envelope downgrade rejected'
      USING ERRCODE = '23514',
            DETAIL = format('stored format rank %s, submitted format rank %s', ranks[1], ranks[2]),
            HINT = 'Update the client: this vault uses a newer envelope format (docs/vault-protocol-spec.md §4B).';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS prevent_vault_envelope_downgrade ON public.credentials;
CREATE TRIGGER prevent_vault_envelope_downgrade
  BEFORE UPDATE OF enc_blob ON public.credentials
  FOR EACH ROW
  WHEN (OLD.enc_blob IS DISTINCT FROM NEW.enc_blob)
  EXECUTE FUNCTION public.prevent_vault_envelope_downgrade();

DO $$
BEGIN
  IF to_regclass('public.vaults') IS NOT NULL THEN
    EXECUTE 'DROP TRIGGER IF EXISTS prevent_vault_envelope_downgrade ON public.vaults';
    EXECUTE 'CREATE TRIGGER prevent_vault_envelope_downgrade
      BEFORE UPDATE OF encrypted_data ON public.vaults
      FOR EACH ROW
      WHEN (OLD.encrypted_data IS DISTINCT FROM NEW.encrypted_data)
      EXECUTE FUNCTION public.prevent_vault_envelope_downgrade()';
  END IF;
END $$;

-- Funcao de trigger nao faz parte da API publica (mesmo padrao da 010).
REVOKE ALL ON FUNCTION public.prevent_vault_envelope_downgrade() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.prevent_vault_envelope_downgrade() FROM anon;
REVOKE ALL ON FUNCTION public.prevent_vault_envelope_downgrade() FROM authenticated;

-- ---------------------------------------------------------------------------
-- Pos-checagem (rodar depois de aplicar):
--   SELECT tgrelid::regclass, tgname, tgenabled
--   FROM pg_trigger
--   WHERE tgname = 'prevent_vault_envelope_downgrade';
--   -- esperado: public.credentials (e public.vaults, se existir), tgenabled = 'O'
--
--   SELECT has_function_privilege('authenticated',
--     'public.prevent_vault_envelope_downgrade()', 'EXECUTE');
--   -- esperado: false
--
-- Rollback (se necessario):
--   DROP TRIGGER IF EXISTS prevent_vault_envelope_downgrade ON public.credentials;
--   DROP TRIGGER IF EXISTS prevent_vault_envelope_downgrade ON public.vaults;
--   DROP FUNCTION IF EXISTS public.prevent_vault_envelope_downgrade();
-- ---------------------------------------------------------------------------
