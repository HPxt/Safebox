-- SafeBox 015: impedir downgrade do formato do envelope do cofre no banco
--
-- Contexto: docs/vault-protocol-spec.md §4B.2 e §4B.4 (regra 5).
-- Clientes web anteriores ao spec 1.1, quando encontram um cofre vault-snapshot-v3,
-- falham na leitura e regravam o cofre inteiro so com o item novo, em formato v2,
-- com um UPDATE direto no Supabase (PostgREST). A checagem do backend
-- (VaultSnapshotService) nao cobre esse caminho; este trigger cobre todo UPDATE
-- do snapshot, venha de onde vier.
--
-- Regra: um UPDATE nao pode trocar o snapshot por um formato de rank menor.
--   rank: legado (array JSON) = 1, vault-snapshot-v2 = 2, vault-snapshot-v3 = 3,
--         qualquer outra coisa (inclusive valor que nao e JSON) = 0.
--
-- Escopo e limites (intencionais):
--   - so UPDATE do snapshot e checado. Gravar NULL (limpar o cofre,
--     VaultSnapshotRepository.clearVault), DELETE e INSERT nao sao checados: limpar
--     ou apagar e depois regravar e um reset deliberado, nao o modo de falha dos
--     clientes antigos;
--   - o trigger olha so o rotulo "version" do envelope. Nao e controle de
--     integridade: quem tem a sessao do dono ja pode sobrescrever o cofre (RLS);
--   - se o valor guardado nao tem rank (nao e JSON, formato desconhecido ou o
--     parse falha por qualquer motivo), nada e bloqueado: nao ha o que proteger,
--     e um valor ruim ja gravado nao trava as edicoes do usuario;
--   - um valor novo que nao pode ser analisado vale rank 0 (e e recusado sobre
--     um cofre com rank > 0).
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
  old_doc jsonb;
  new_doc jsonb;
  old_rank int;
  new_rank int;
BEGIN
  -- 1) Valor guardado (OLD) primeiro: sem rank, nao ha o que proteger.
  IF TG_TABLE_NAME = 'credentials' THEN
    IF NEW.enc_blob IS NULL OR OLD.enc_blob IS NULL THEN
      RETURN NEW;
    END IF;
    BEGIN
      old_doc := OLD.enc_blob::jsonb;
    EXCEPTION WHEN others THEN
      RETURN NEW;
    END;
  ELSIF TG_TABLE_NAME = 'vaults' THEN
    IF NEW.encrypted_data IS NULL OR OLD.encrypted_data IS NULL THEN
      RETURN NEW;
    END IF;
    old_doc := OLD.encrypted_data;
  ELSE
    RAISE EXCEPTION 'prevent_vault_envelope_downgrade: unexpected table %', TG_TABLE_NAME;
  END IF;

  old_rank := CASE
    WHEN jsonb_typeof(old_doc) = 'array' THEN 1
    WHEN jsonb_typeof(old_doc) = 'object' THEN
      CASE old_doc->>'version'
        WHEN 'vault-snapshot-v2' THEN 2
        WHEN 'vault-snapshot-v3' THEN 3
        ELSE 0
      END
    ELSE 0
  END;

  IF old_rank = 0 THEN
    RETURN NEW;
  END IF;

  -- 2) Valor novo (NEW): o que nao puder ser analisado vale rank 0.
  IF TG_TABLE_NAME = 'credentials' THEN
    BEGIN
      new_doc := NEW.enc_blob::jsonb;
    EXCEPTION WHEN others THEN
      new_doc := NULL;
    END;
  ELSE
    new_doc := NEW.encrypted_data;
  END IF;

  new_rank := CASE
    WHEN new_doc IS NULL THEN 0
    WHEN jsonb_typeof(new_doc) = 'array' THEN 1
    WHEN jsonb_typeof(new_doc) = 'object' THEN
      CASE new_doc->>'version'
        WHEN 'vault-snapshot-v2' THEN 2
        WHEN 'vault-snapshot-v3' THEN 3
        ELSE 0
      END
    ELSE 0
  END;

  IF new_rank < old_rank THEN
    RAISE EXCEPTION 'vault envelope downgrade rejected'
      USING ERRCODE = '23514',
            DETAIL = format('stored format rank %s, submitted format rank %s', old_rank, new_rank),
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
-- Pos-checagem (rodar depois de aplicar, em staging e em producao):
--   SELECT tgrelid::regclass, tgname, tgenabled
--   FROM pg_trigger
--   WHERE tgname = 'prevent_vault_envelope_downgrade';
--   -- esperado: public.credentials (e public.vaults, se existir), tgenabled = 'O'
--
--   SELECT has_function_privilege('authenticated',
--     'public.prevent_vault_envelope_downgrade()', 'EXECUTE');
--   -- esperado: false
--
-- Recuperacao de UM usuario (ex.: precisa voltar um cofre v3 para v2 depois de
-- desligar a escrita v3), feita por um operador com service_role, sem desligar o
-- trigger para todos:
--   1. UPDATE public.credentials SET enc_blob = NULL, data_hash = NULL,
--        version = version + 1 WHERE user_id = '<uuid>' AND enc_blob IS NOT NULL;
--   2. o usuario regrava o cofre pelo app (ou restaura um backup v2).
--   Lembrar que o piso anti-downgrade do aparelho (localStorage/UserDefaults)
--   tambem precisa ser limpo nesse aparelho.
--
-- Rollback (remove a protecao para todos):
--   DROP TRIGGER IF EXISTS prevent_vault_envelope_downgrade ON public.credentials;
--   DROP TRIGGER IF EXISTS prevent_vault_envelope_downgrade ON public.vaults;
--   DROP FUNCTION IF EXISTS public.prevent_vault_envelope_downgrade();
-- ---------------------------------------------------------------------------
