-- ============================================================================
-- REALLOUCAS - NFC-e do PDV fora do TRG_MSNF_VALIDAR_SEQ_NUMNOTA (28/10/2026)
--
-- Sintoma: as NFC-e com chave dos caixas 11 e 12 (filial 14) nao viram MSNF.
-- msapolo_gerar_nf_log, a cada 5 minutos desde 26/10 14:41:
--   ORA-20000: Numero de Nota Fora da Sequencia
--   ORA-06512: em "REALLOUCAS.TRG_MSNF_VALIDAR_SEQ_NUMNOTA", line 25
--
-- Causa: o gatilho so aceita a nota N se a N-1 da mesma filial/serie ja
-- estiver na MSNF (sem olhar especie nem a msinutilizacaonfe). No PDV a
-- numeracao da NFC-e e' consumida antes da SEFAZ, e buraco e' normal
-- (rejeicao, falha de CSC, contingencia). Um buraco trava em cascata:
--   caixa 12 serie 2: notas 2-5 nunca autorizadas (falha de CSC em 26/10)
--                     -> 6 a 17 presas (inclui a 15, venda 61)
--   caixa 11 serie 1: nota 9 -> 10 a 16 presas
--
-- O que este script faz:
--   0. diagnostico (so leitura)
--   1. guarda o fonte atual do gatilho em msapolo_backup_fonte
--   2. recria o gatilho igual, so tirando a especie 65 da validacao
--      (a mesma regra que ja existe para 'CP')
--   3. reprocessa as vendas presas (job parado durante a chamada, para os
--      dois nao gerarem MSNF em dobro)
--   4. conferencia
--
-- Continua valendo: inutilizar na SEFAZ os numeros que ficaram sem nota
-- (serie 2: 2 a 5; serie 1: 9 - confirmar antes no caixa 11 que o 9 nao foi
-- autorizado) pela ROT4057.
--
-- DESFAZER: docs/TRG_MSNF_VALIDAR_SEQ_NUMNOTA-REALLOUCAS-antes-28-10.sql
--   (ou o fonte guardado no passo 1: SELECT texto FROM msapolo_backup_fonte
--    WHERE nome = 'TRG_MSNF_VALIDAR_SEQ_NUMNOTA' ORDER BY dthora, linha)
--
-- COMO RODAR (sqlplus entende o "/" de fim de bloco PL/SQL):
--   sqlplus REALLOUCAS@SERVREAL:1521/GOLD @atualizacao-REALLOUCAS-28-10-trigger-seq.sql
-- No DBeaver: Executar script (Alt+X), nunca Ctrl+Enter.
-- ============================================================================

SET SERVEROUTPUT ON
SET LINESIZE 250
SET PAGESIZE 200
COL retorno FOR A100
COL ultimo_retorno FOR A100
COL obs FOR A40

-- ---------------------------------------------------------------------------
-- 0. Diagnostico (antes)
-- ---------------------------------------------------------------------------
SELECT object_name, status, TO_CHAR(last_ddl_time, 'dd/mm/yyyy hh24:mi') ultimo_ddl
  FROM user_objects WHERE object_name = 'TRG_MSNF_VALIDAR_SEQ_NUMNOTA';

-- Vendas do PDV presas, com a nota da chave e o ultimo retorno
SELECT v.numtrans, v.numcaixa, v.numcupom, v.codoper,
       SUBSTR(v.chavenfe, 23, 3) serie, TO_NUMBER(SUBSTR(v.chavenfe, 26, 9)) nota,
       v.valorvenda,
       (SELECT SUBSTR(MAX(g.retorno) KEEP (DENSE_RANK LAST ORDER BY g.dthora), 1, 100)
          FROM msapolo_gerar_nf_log g WHERE g.numtrans_pdv = v.numtrans) ultimo_retorno
  FROM msapolo_venda v
 WHERE v.numtrans_erp IS NULL
 ORDER BY v.numcaixa, v.numtrans;


-- ---------------------------------------------------------------------------
-- 1. Backup do fonte atual no proprio banco
-- ---------------------------------------------------------------------------
DECLARE
  v_qtd NUMBER;
BEGIN
  SELECT COUNT(*) INTO v_qtd FROM user_tables WHERE table_name = 'MSAPOLO_BACKUP_FONTE';
  IF v_qtd = 0 THEN
    EXECUTE IMMEDIATE
      'CREATE TABLE msapolo_backup_fonte (' ||
      '  dthora DATE DEFAULT SYSDATE NOT NULL,' ||
      '  nome   VARCHAR2(128),' ||
      '  tipo   VARCHAR2(30),' ||
      '  linha  NUMBER,' ||
      '  texto  VARCHAR2(4000))';
    DBMS_OUTPUT.PUT_LINE('msapolo_backup_fonte criada');
  END IF;

  EXECUTE IMMEDIATE
    'INSERT INTO msapolo_backup_fonte (dthora, nome, tipo, linha, texto) ' ||
    'SELECT SYSDATE, name, type, line, text FROM user_source ' ||
    ' WHERE name = ''TRG_MSNF_VALIDAR_SEQ_NUMNOTA'' AND type = ''TRIGGER''';
  DBMS_OUTPUT.PUT_LINE('Backup do gatilho: ' || SQL%ROWCOUNT || ' linhas em msapolo_backup_fonte');
  COMMIT;
END;
/


-- ---------------------------------------------------------------------------
-- 2. O gatilho: igual ao de antes, com '65' junto do 'CP' na linha 13
-- ---------------------------------------------------------------------------
CREATE OR REPLACE TRIGGER TRG_MSNF_VALIDAR_SEQ_NUMNOTA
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

  -- NFC-e (65) fora: a numeracao e' do PDV/SEFAZ e buraco e' normal
  -- (rejeicao, falha de CSC, contingencia); o buraco se resolve inutilizando
  if (nvl(:new.tpimp,0) not in(3,5) ) and (:new.numnota>1) and (:new.serie) not in ('.','D') and (:new.especie not in ('CP','65')) and (:new.status in ('A','C'))  then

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
  --- 28/10/2026 NFC-e (especie 65) do PDV ApoloWeb fora da validacao

end;
/

SHOW ERRORS TRIGGER TRG_MSNF_VALIDAR_SEQ_NUMNOTA

SELECT object_name, status, TO_CHAR(last_ddl_time, 'dd/mm/yyyy hh24:mi') ultimo_ddl
  FROM user_objects WHERE object_name = 'TRG_MSNF_VALIDAR_SEQ_NUMNOTA';


-- ---------------------------------------------------------------------------
-- 3. Reprocessar as vendas presas
--    A MSAPOLO_GERAR_NF nao trava a venda enquanto monta a MSNF: se o job
--    rodar junto, os dois geram nota. O job fica desligado durante a
--    varredura; se ele estiver rodando neste instante, ele mesmo processa.
--    O bloco seguinte religa o job sempre, mesmo que este de erro.
-- ---------------------------------------------------------------------------
DECLARE
  v_p   NUMBER;
  v_r   NUMBER;
  v_qtd NUMBER;
BEGIN
  SELECT COUNT(*) INTO v_qtd FROM user_scheduler_jobs
   WHERE job_name = 'MSAPOLO_JOB_GERAR_NF';
  IF v_qtd > 0 THEN
    DBMS_SCHEDULER.DISABLE('MSAPOLO_JOB_GERAR_NF', force => TRUE);
    SELECT COUNT(*) INTO v_qtd FROM user_scheduler_running_jobs
     WHERE job_name = 'MSAPOLO_JOB_GERAR_NF';
  END IF;

  IF v_qtd > 0 THEN
    DBMS_OUTPUT.PUT_LINE('Job rodando agora: ele processa as vendas. Confira o passo 4 daqui a 1 minuto.');
  ELSE
    MSAPOLO_PROCESSAR_PENDENTES(v_p, v_r, 500);
    DBMS_OUTPUT.PUT_LINE('Processadas: ' || v_p || '  Recusadas: ' || v_r);
  END IF;
EXCEPTION
  WHEN OTHERS THEN
    DBMS_OUTPUT.PUT_LINE('ERRO no reprocessamento: ' || SQLERRM);
END;
/

BEGIN
  DBMS_SCHEDULER.ENABLE('MSAPOLO_JOB_GERAR_NF');
  DBMS_OUTPUT.PUT_LINE('MSAPOLO_JOB_GERAR_NF religado');
EXCEPTION
  WHEN OTHERS THEN
    DBMS_OUTPUT.PUT_LINE('MSAPOLO_JOB_GERAR_NF nao religado: ' || SQLERRM ||
                         ' - sem o job as vendas do PDV nao viram MSNF sozinhas');
END;
/


-- ---------------------------------------------------------------------------
-- 4. Conferencia
-- ---------------------------------------------------------------------------
SELECT job_name, enabled, state FROM user_scheduler_jobs
 WHERE job_name = 'MSAPOLO_JOB_GERAR_NF';

-- NFC-e geradas agora (series 1 e 2 da filial 14)
SELECT n.serie, n.numnota, n.numtrans, n.posicao, n.codcob, n.vltotal, n.obs
  FROM msnf n
 WHERE n.codfilial = '14'
   AND n.especie = '65'
   AND n.numnota > 0
   AND n.dtultalter >= TRUNC(SYSDATE)
 ORDER BY n.serie, n.numnota;

-- A venda 61 (NFC-e 15 do caixa 12)
SELECT v.numtrans, v.numtrans_erp, n.serie, n.numnota, n.chavenfe
  FROM msapolo_venda v, msnf n
 WHERE v.numtrans = 61
   AND n.numtrans (+) = v.numtrans_erp;

-- O que sobrou. Esperado: so as vendas SEM chave (caixa 11 cupom 16, caixa 12
-- cupons 2 e 3, caixa 99 cupom 1841 - nunca autorizadas, esperam a chave) e
-- o orcamento do caixa 99 (sem serie_nfce)
SELECT v.numtrans, v.numcaixa, v.numcupom, v.codoper,
       CASE WHEN NVL(TRIM(v.chavenfe), 'x') = 'x' THEN 'sem chave' ELSE 'com chave' END chave,
       (SELECT SUBSTR(MAX(g.retorno) KEEP (DENSE_RANK LAST ORDER BY g.dthora), 1, 100)
          FROM msapolo_gerar_nf_log g WHERE g.numtrans_pdv = v.numtrans) ultimo_retorno
  FROM msapolo_venda v
 WHERE v.numtrans_erp IS NULL
 ORDER BY v.numcaixa, v.numtrans;
