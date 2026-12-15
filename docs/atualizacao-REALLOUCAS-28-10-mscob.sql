-- ============================================================================
-- REALLOUCAS - cobrancas do PDV no MSCOB (28/10/2026)
--
-- Sintoma: NFC-e 52261069526445000106650020000000151098393015 (filial 14,
-- caixa 12, cupom 15, msapolo_venda.numtrans 61, R$ 313,00 no cartao) subiu do
-- PDV sem erro mas nao virou MSNF.
--
-- Causa: o upload traduz o pagamento do PDV para o codcob do ERP
-- (uSincronizacao.CodCobERP): 01 -> D, 02 -> CH, 03 -> CCRED/CDEBT,
-- 17 -> PIX, 99 -> POSC/POSD. O MSCOB do REALLOUCAS so tem D e CH desses
-- (o cartao daqui e' CAR/CARD/VISA...). Na MSAPOLO_GERAR_NF o codcob que nao
-- existe cai no codcob da NF - que, com um pagamento so, e' o mesmo CCRED - e
-- a FK MSPARCELAS -> MSCOB derruba a venda inteira (ROLLBACK, numtrans_erp
-- continua nulo). Toda venda em cartao, POS ou PIX deste cliente para igual.
--
-- O que este script faz (pode rodar mais de uma vez):
--   0. diagnostico (so leitura) - rode e guarde a saida
--   1. cadastra CCRED, CDEBT, POSC, POSD e PIX no MSCOB, copiando os demais
--      campos (moeda, banco, credor, fluxo de caixa...) de uma cobranca
--      parecida que ja existe aqui; o que ja existir nao e' tocado
--   2. reprocessa a venda 61 (com o job parado durante a chamada, para os
--      dois nao gerarem MSNF em dobro)
--   3. conferencia
--
-- As outras vendas presas pelo mesmo motivo (lista do passo 0) o job
-- MSAPOLO_JOB_GERAR_NF pega sozinho nos proximos 5 minutos.
--
-- Depois: revisar as 5 cobrancas na ROT2003 (credor da operadora, taxa,
-- baixa automatica), porque vieram copiadas do modelo.
--
-- DESFAZER o passo 1 (so se nenhuma parcela usar ainda):
--   DELETE FROM mscob WHERE codcob IN ('CCRED','CDEBT','POSC','POSD','PIX');
--
-- COMO RODAR (sqlplus entende o "/" de fim de bloco PL/SQL):
--   sqlplus REALLOUCAS@SERVREAL:1521/GOLD @atualizacao-REALLOUCAS-28-10-mscob.sql
-- No DBeaver: Executar script (Alt+X), nunca Ctrl+Enter.
-- ============================================================================

SET SERVEROUTPUT ON
SET LINESIZE 250
SET PAGESIZE 200
COL retorno FOR A150
COL cobranca FOR A35

-- ---------------------------------------------------------------------------
-- 0. Diagnostico (antes)
-- ---------------------------------------------------------------------------
-- Por que a venda 61 foi recusada (esperado: ORA-02291 ... MSCOB)
SELECT TO_CHAR(dthora, 'dd/mm hh24:mi:ss') dthora, numtrans_erp, retorno
  FROM msapolo_gerar_nf_log
 WHERE numtrans_pdv = 61
 ORDER BY dthora DESC;

SELECT numtrans, numcupom, numcaixa, valorvenda, numtrans_erp, chavenfe
  FROM msapolo_venda WHERE numtrans = 61;

SELECT numtrans, codcob, valor, codtipotransacao, codbandeira
  FROM msapolo_venda_pagto WHERE numtrans = 61;

-- Os codigos que o PDV manda: quais existem aqui
SELECT codcob, cobranca, tipocob FROM mscob
 WHERE codcob IN ('D','CH','CCRED','CDEBT','POSC','POSD','PIX')
 ORDER BY codcob;

-- Cobrancas de cartao/deposito que servem de modelo no passo 1
SELECT codcob, cobranca, tipocob FROM mscob
 WHERE codcob IN ('CARD','VISA','CAR','VELEC','ELO','POS','DEP','D')
 ORDER BY codcob;

-- FKs que apontam para o MSCOB (confirma o que barra a venda)
SELECT c.table_name, c.constraint_name, c.status
  FROM user_constraints c, user_constraints r
 WHERE c.constraint_type = 'R'
   AND c.r_constraint_name = r.constraint_name
   AND r.table_name = 'MSCOB'
 ORDER BY c.table_name;

-- Todas as vendas do PDV presas por codcob que nao existe no MSCOB
SELECT v.numtrans, v.codfilial, v.numcaixa, v.numcupom, v.valorvenda,
       p.codcob, p.valor
  FROM msapolo_venda v, msapolo_venda_pagto p
 WHERE p.numtrans = v.numtrans
   AND v.numtrans_erp IS NULL
   AND NOT EXISTS (SELECT 1 FROM mscob c WHERE c.codcob = p.codcob)
 ORDER BY v.numtrans;


-- ---------------------------------------------------------------------------
-- 1. Cadastro no MSCOB
--    Cada cobranca nova e' copia de um modelo (o primeiro da lista que
--    existir; D no ultimo caso), trocando codcob, cobranca, id, dtult_alter
--    e, quando a coluna existir, tipocob e codnfe (tPag da NFC-e).
--    O INSERT e' montado pelas colunas do proprio MSCOB (user_tab_columns):
--    nao depende da versao da tabela neste cliente.
-- ---------------------------------------------------------------------------
DECLARE
  TYPE t_cob IS RECORD (
    codcob   VARCHAR2(10),
    cobranca VARCHAR2(40),
    modelos  VARCHAR2(100),   -- em ordem de preferencia, separados por virgula
    tipocob  VARCHAR2(2),     -- NULL = fica o do modelo
    codnfe   VARCHAR2(2)
  );
  TYPE t_lista IS TABLE OF t_cob INDEX BY PLS_INTEGER;
  v_lista  t_lista;
  v_cod    VARCHAR2(10);
  v_mods   VARCHAR2(100);
  v_modelo VARCHAR2(10);
  v_qtd    NUMBER;
  v_cols   VARCHAR2(32767);
  v_sel    VARCHAR2(32767);
  v_expr   VARCHAR2(400);

  PROCEDURE AddCob(p_codcob VARCHAR2, p_cobranca VARCHAR2, p_modelos VARCHAR2,
                p_tipocob VARCHAR2, p_codnfe VARCHAR2) IS
    i PLS_INTEGER := v_lista.COUNT + 1;
  BEGIN
    v_lista(i).codcob   := p_codcob;
    v_lista(i).cobranca := p_cobranca;
    v_lista(i).modelos  := p_modelos;
    v_lista(i).tipocob  := p_tipocob;
    v_lista(i).codnfe   := p_codnfe;
  END;

  FUNCTION Lit(p VARCHAR2) RETURN VARCHAR2 IS
  BEGIN
    RETURN '''' || REPLACE(p, '''', '''''') || '''';
  END;

BEGIN
  --     codcob   cobranca              modelos                tipocob codnfe
  AddCob('CCRED', 'CARTAO CREDITO PDV', 'CARD,VISA,CAR',          '1',  '03');
  AddCob('CDEBT', 'CARTAO DEBITO PDV',  'VELEC,ELO,CARD,CAR',     '1',  '04');
  AddCob('POSC',  'POS CREDITO PDV',    'POS,CARD,CAR',           '1',  '03');
  AddCob('POSD',  'POS DEBITO PDV',     'POS,VELEC,CAR',          '1',  '04');
  AddCob('PIX',   'PIX PDV',            'DEP,D',                  NULL, '17');

  FOR i IN 1 .. v_lista.COUNT LOOP
    -- escalares: elemento de colecao direto no SQL estatico nao e' seguro no 11g
    v_cod  := v_lista(i).codcob;
    v_mods := v_lista(i).modelos || ',D';

    SELECT COUNT(*) INTO v_qtd FROM mscob WHERE codcob = v_cod;
    IF v_qtd > 0 THEN
      DBMS_OUTPUT.PUT_LINE(RPAD(v_cod, 6) || ' ja existia - nao alterado');
      CONTINUE;
    END IF;

    -- primeiro modelo da lista que existir
    v_modelo := NULL;
    FOR m IN (SELECT TRIM(REGEXP_SUBSTR(v_mods, '[^,]+', 1, LEVEL)) cod,
                     LEVEL ordem
                FROM dual
             CONNECT BY REGEXP_SUBSTR(v_mods, '[^,]+', 1, LEVEL) IS NOT NULL
               ORDER BY 2) LOOP
      SELECT COUNT(*) INTO v_qtd FROM mscob WHERE codcob = m.cod;
      IF v_qtd > 0 THEN
        v_modelo := m.cod;
        EXIT;
      END IF;
    END LOOP;

    IF v_modelo IS NULL THEN
      DBMS_OUTPUT.PUT_LINE(RPAD(v_cod, 6) || ' NAO cadastrado: nenhum modelo (' ||
                           v_mods || ') no MSCOB');
      CONTINUE;
    END IF;

    v_cols := NULL;
    v_sel  := NULL;
    FOR c IN (SELECT column_name FROM user_tab_columns
               WHERE table_name = 'MSCOB' ORDER BY column_id) LOOP
      v_expr := CASE c.column_name
                  WHEN 'CODCOB'      THEN Lit(v_lista(i).codcob)
                  WHEN 'COBRANCA'    THEN Lit(v_lista(i).cobranca)
                  WHEN 'ID'          THEN '(SELECT NVL(MAX(x.id), 0) + 1 FROM mscob x)'
                  WHEN 'DTULT_ALTER' THEN 'SYSDATE'
                  WHEN 'TIPOCOB'     THEN CASE WHEN v_lista(i).tipocob IS NOT NULL
                                               THEN Lit(v_lista(i).tipocob)
                                               ELSE 'm.tipocob' END
                  WHEN 'CODNFE'      THEN Lit(v_lista(i).codnfe)
                  ELSE 'm.' || c.column_name
                END;
      v_cols := v_cols || CASE WHEN v_cols IS NOT NULL THEN ', ' END || c.column_name;
      v_sel  := v_sel  || CASE WHEN v_sel  IS NOT NULL THEN ', ' END || v_expr;
    END LOOP;

    EXECUTE IMMEDIATE
      'INSERT INTO mscob (' || v_cols || ') SELECT ' || v_sel ||
      ' FROM mscob m WHERE m.codcob = ' || Lit(v_modelo);

    DBMS_OUTPUT.PUT_LINE(RPAD(v_cod, 6) || ' cadastrado (copia de ' || v_modelo || ')');
  END LOOP;

  COMMIT;
EXCEPTION
  WHEN OTHERS THEN
    ROLLBACK;
    DBMS_OUTPUT.PUT_LINE('ERRO no cadastro do MSCOB - nada gravado: ' || SQLERRM);
    RAISE;
END;
/

SELECT codcob, cobranca, tipocob FROM mscob
 WHERE codcob IN ('D','CH','CCRED','CDEBT','POSC','POSD','PIX')
 ORDER BY codcob;


-- ---------------------------------------------------------------------------
-- 2. Reprocessar a venda 61
--    A MSAPOLO_GERAR_NF nao trava a venda enquanto monta a MSNF: se o job
--    rodar junto, os dois geram nota. Por isso o job fica desligado durante a
--    chamada; se ele estiver rodando neste instante, a venda fica para ele.
--    O bloco seguinte religa o job sempre, mesmo que este de erro.
-- ---------------------------------------------------------------------------
DECLARE
  v_numtrans_erp NUMBER;
  v_retorno      VARCHAR2(4000);
  v_qtd          NUMBER;
BEGIN
  SELECT COUNT(*) INTO v_qtd FROM user_scheduler_jobs
   WHERE job_name = 'MSAPOLO_JOB_GERAR_NF';
  IF v_qtd > 0 THEN
    DBMS_SCHEDULER.DISABLE('MSAPOLO_JOB_GERAR_NF', force => TRUE);
    SELECT COUNT(*) INTO v_qtd FROM user_scheduler_running_jobs
     WHERE job_name = 'MSAPOLO_JOB_GERAR_NF';
  END IF;

  IF v_qtd > 0 THEN
    DBMS_OUTPUT.PUT_LINE('Job rodando agora: a venda 61 fica para ele. Confira o passo 3 daqui a 1 minuto.');
  ELSE
    MSAPOLO_GERAR_NF(
      p_numtrans_pdv => 61,
      p_numtrans_erp => v_numtrans_erp,
      p_retorno      => v_retorno
    );
    INSERT INTO msapolo_gerar_nf_log (numtrans_pdv, numtrans_erp, retorno)
      VALUES (61, v_numtrans_erp, v_retorno);
    COMMIT;
    DBMS_OUTPUT.PUT_LINE('Venda 61: numtrans ERP ' || NVL(TO_CHAR(v_numtrans_erp), '-') ||
                         ' | ' || v_retorno);
  END IF;
EXCEPTION
  WHEN OTHERS THEN
    v_retorno := 'ERRO ' || SQLCODE || ': ' || SUBSTR(SQLERRM, 1, 500);
    ROLLBACK;
    INSERT INTO msapolo_gerar_nf_log (numtrans_pdv, numtrans_erp, retorno)
      VALUES (61, NULL, v_retorno);
    COMMIT;
    DBMS_OUTPUT.PUT_LINE('Venda 61: ' || v_retorno);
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
-- 3. Conferencia
-- ---------------------------------------------------------------------------
SELECT job_name, enabled, state, TO_CHAR(next_run_date, 'dd/mm hh24:mi:ss') proxima
  FROM user_scheduler_jobs WHERE job_name = 'MSAPOLO_JOB_GERAR_NF';

SELECT TO_CHAR(dthora, 'dd/mm hh24:mi:ss') dthora, numtrans_erp, retorno
  FROM msapolo_gerar_nf_log
 WHERE numtrans_pdv = 61
 ORDER BY dthora DESC;

-- A NF gerada (serie 2, numnota 15, chave da NFC-e)
SELECT n.numtrans, n.codfilial, n.serie, n.numnota, n.posicao, n.codcob,
       n.vltotal, n.chavenfe, n.obs
  FROM msnf n, msapolo_venda v
 WHERE v.numtrans = 61
   AND n.numtrans = v.numtrans_erp;

-- Financeiro: uma parcela de 313,00 em CCRED, em aberto
SELECT p.idlanc, p.numparcela, p.codcob, p.valor, p.vpago, p.dtvenc
  FROM msparcelas p, mslanc l, msapolo_venda v
 WHERE v.numtrans = 61
   AND l.numtrans = v.numtrans_erp
   AND p.idlanc = l.idlanc;

-- O que ainda estiver preso por codcob (deve voltar vazio; o job processa o
-- resto nos proximos 5 minutos)
SELECT v.numtrans, v.numcaixa, v.numcupom, p.codcob, p.valor
  FROM msapolo_venda v, msapolo_venda_pagto p
 WHERE p.numtrans = v.numtrans
   AND v.numtrans_erp IS NULL
   AND NOT EXISTS (SELECT 1 FROM mscob c WHERE c.codcob = p.codcob)
 ORDER BY v.numtrans;
