-- ============================================================================
-- BACKUP: TRG_MSNF_VALIDAR_SEQ_NUMNOTA do REALLOUCAS como estava em 28/10/2026,
-- antes de docs/atualizacao-REALLOUCAS-28-10-trigger-seq.sql.
-- Extraido com DBMS_METADATA.GET_DDL (criado 07/06/2019, ultimo DDL 20/10/2026).
--
-- DESFAZER = rodar este arquivo:
--   sqlplus REALLOUCAS@SERVREAL:1521/GOLD @TRG_MSNF_VALIDAR_SEQ_NUMNOTA-REALLOUCAS-antes-28-10.sql
-- ============================================================================
  CREATE OR REPLACE TRIGGER "REALLOUCAS"."TRG_MSNF_VALIDAR_SEQ_NUMNOTA"
 BEFORE
 INSERT OR UPDATE
 ON MSNF
 REFERENCING OLD AS OLD NEW AS NEW
 FOR EACH ROW
declare
  i integer;
  v_numnota integer;
  pragma autonomous_transaction;
begin

  if (nvl(:new.tpimp,0) not in(3,5) ) and (:new.numnota>1) and (:new.serie) not in ('.','D') and (:new.especie<>'CP') and (:new.status in ('A','C'))  then

    if (:new.tipo='S') or (:new.tipo='E' and (nvl(:new.devolucao,'N')='S') )   then

      if (nvl(:new.numnota,0) <> nvl(:old.numnota,0)) or
         (nvl(:new.serie,'0') <> nvl(:old.serie,'0')) or
         (:new.codfilial<>:old.codfilial) then

         select count(*) into i from msnf where serie= :new.serie;
         if  i=0 then
           return;
         end if;

         v_numnota:= :new.numnota-1;
         select count(*) into i
         from msnf where codfilial = :new.codfilial and serie = :new.serie and numnota = v_numnota and numtrans <> :new.numtrans;

        if i=0 then
           raise_application_error(-20000,'Numero de Nota Fora da Sequencia');
        end if;

      end if;

    end if;

  end if;

  --- Criado em 18/04/2019
  --- 14/05/2019 Ajustado

end;
/
ALTER TRIGGER "REALLOUCAS"."TRG_MSNF_VALIDAR_SEQ_NUMNOTA" ENABLE;



SHOW ERRORS TRIGGER TRG_MSNF_VALIDAR_SEQ_NUMNOTA
