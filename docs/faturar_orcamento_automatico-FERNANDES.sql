-- ============================================================================
-- FERNANDES (82.39.244.20:7721/ORDOTY) - FATURAR_ORCAMENTO_AUTOMATICO, 15/12/2026
-- SO PARA ESTA BASE.
--
-- Fatura os orcamentos do PDV (ApoloWeb, aba F7 do pagamento). A
-- MSAPOLO_GERAR_NF grava o orcamento como pedido (CODROTINALANC 8002) e a
-- TRG_MSNF o libera (POSICAO 'L', CODOPER 'SM'). Esta procedure, rodada pelo
-- job JOB_FATURAR_ORCAMENTO_AUTO a cada 30 minutos, para cada orcamento:
--   - grava MSLANC (em aberto) + MSPARCELAS (1 parcela, CODCOB 'D') + MSNFCOB,
--     como a 3185 grava o SM faturado (conta do tipo de documento, 1014);
--   - baixa o estoque GERENCIAL (MSEST.QTESTGER) em unidades: qt x qtunit;
--   - NUMNOTA = NUMTRANS, serie '1'; nao le a MSSERIEDOC;
--     especie '1' (definido pelo usuario);
--   - muda a posicao para 'F' e a cobranca para 'D'.
--
-- Fica de fora:
--   - pedido reservado no PDV (MSAPOLO_PEDIDO): aberto num caixa ('A') ou ja
--     vendido e esperando o job ('F'); a venda faz dele a nota;
--   - pedido preso por outra sessao (3185, PDV): tenta na rodada seguinte;
--   - pedido que ja tem MSLANC (nao fatura duas vezes).
-- Cada orcamento e' uma transacao: um com erro nao impede os outros. Erro vai
-- para MSAPOLO_GERAR_NF_LOG com 'FATURAR_ORCAMENTO:' na frente.
--
-- p_simular = 'S': faz tudo e desfaz (ROLLBACK) - so para conferir.
--
-- INSTALAR: rodar como script (sqlplus @arquivo, ou Alt+X no DBeaver).
-- DESFAZER:
--   BEGIN DBMS_SCHEDULER.DROP_JOB('JOB_FATURAR_ORCAMENTO_AUTO'); END;
--   DROP PROCEDURE FATURAR_ORCAMENTO_AUTOMATICO;
-- ============================================================================

CREATE OR REPLACE PROCEDURE FATURAR_ORCAMENTO_AUTOMATICO (
  p_faturados OUT NUMBER,
  p_recusados OUT NUMBER,
  p_simular   IN  VARCHAR2 DEFAULT 'N',
  p_codrotina IN  NUMBER   DEFAULT 8002
) IS
  nf          msnf%ROWTYPE;
  tipodoc     mstipodoc%ROWTYPE;
  v_idlanc    NUMBER;
  v_qtd       NUMBER;
  v_numnota   NUMBER;
  v_dtvenc    DATE;
  v_numvenda  NUMBER;
  v_erro      VARCHAR2(4000);

  e_ocupado   EXCEPTION;
  PRAGMA EXCEPTION_INIT(e_ocupado, -54);   -- ORA-00054: NOWAIT, linha presa
  e_pula      EXCEPTION;
BEGIN
  p_faturados := 0;
  p_recusados := 0;

  FOR c IN (
    SELECT n.numtrans
      FROM msnf n
     WHERE n.codrotinalanc = 8002
       AND n.tipo = 'S'
       AND n.posicao IN ('L', 'O')
       AND n.dtcancel IS NULL
       -- e' orcamento do PDV (venda codoper 'O' que gerou este pedido)
       AND EXISTS (SELECT 1 FROM msapolo_venda v
                    WHERE v.numtrans_erp = n.numtrans AND v.codoper = 'O')
       AND NOT EXISTS (SELECT 1 FROM msapolo_pedido r WHERE r.numtrans = n.numtrans)
       AND NOT EXISTS (SELECT 1 FROM mslanc l WHERE l.numtrans = n.numtrans)
     ORDER BY n.numtrans
  ) LOOP
    v_numvenda := NULL;
    BEGIN
      SELECT MAX(numtrans) INTO v_numvenda FROM msapolo_venda
       WHERE numtrans_erp = c.numtrans AND codoper = 'O';

      -- Trava o pedido como o PDV faz ao reservar (F7): quem estiver com ele
      -- (caixa carregando, 3185 alterando) ganha; tenta na proxima rodada
      SELECT * INTO nf FROM msnf WHERE numtrans = c.numtrans FOR UPDATE NOWAIT;

      -- Depois da trava, confere de novo: pode ter sido reservado, faturado
      -- ou cancelado entre a lista e aqui
      SELECT COUNT(*) INTO v_qtd FROM msapolo_pedido WHERE numtrans = c.numtrans;
      IF v_qtd > 0 OR nf.posicao NOT IN ('L', 'O') OR nf.dtcancel IS NOT NULL THEN
        RAISE e_pula;
      END IF;
      SELECT COUNT(*) INTO v_qtd FROM mslanc WHERE numtrans = c.numtrans;
      IF v_qtd > 0 THEN
        RAISE e_pula;
      END IF;

      SELECT * INTO tipodoc FROM mstipodoc WHERE codoper = nf.codoper;

      v_dtvenc := TRUNC(SYSDATE);

      -- ---- estoque gerencial: unidades (qt x qtunit) -----------------------
      FOR m IN (SELECT codprod, qt, NVL(NULLIF(qtunit, 0), 1) qtunit
                  FROM msmov
                 WHERE numtrans = nf.numtrans
                   AND dtcancel IS NULL
                   AND NVL(qt, 0) > 0) LOOP
        UPDATE msest
           SET qtestger = NVL(qtestger, 0) - m.qt * m.qtunit
         WHERE codprod = m.codprod
           AND codfilial = nf.codfilial;
      END LOOP;

      -- ---- numeracao: NUMNOTA = NUMTRANS (definido pelo usuario, 15/12/2026).
      -- Nao le a MSSERIEDOC; serie fixa '1'.
      v_numnota := nf.numtrans;

      -- ---- pedido faturado --------------------------------------------------
      UPDATE msnf SET
             posicao       = 'F',
             status_ped    = 'FAT',
             codcob        = 'D',
             codrotina_fat = p_codrotina,
             dtsaida       = NVL(dtsaida, TRUNC(SYSDATE)),
             dsaient       = NVL(dsaient, SYSDATE),
             idcodconta    = NVL(idcodconta, tipodoc.idcodconta),
             vloriginal    = NVL(vloriginal, vltotal),
             numnota       = v_numnota,   -- = numtrans
             serie         = '1',         -- definido pelo usuario (15/12/2026)
             especie       = '1',    -- definido pelo usuario (15/12/2026)
             tpimp         = NVL(tpimp, tipodoc.tpimp),
             dtultalter    = CURRENT_TIMESTAMP
       WHERE numtrans = nf.numtrans;

      -- ---- financeiro: MSLANC em aberto, 1 parcela em 'D' ------------------
      v_idlanc := seq_prox_id_lanc.NEXTVAL;
      INSERT INTO mslanc (idlanc, numtrans, numnota, codfilial, codcli, tiporp,
                          tipolanc, situacao, origemlanc, historico, valor,
                          dtemissao, dtlanc, dtcompetencia, codrotinalanc,
                          codfunclanc, totparcelaorig, idcodconta)
      VALUES (v_idlanc, nf.numtrans, v_numnota, nf.codfilial,
              nf.codcli, 'R', 'C', 'A', 'MERC',
              'Orcamento PDV pedido ' || nf.numped || ' faturado automaticamente',
              nf.vltotal, nf.dtemissao, CURRENT_TIMESTAMP, TRUNC(CURRENT_TIMESTAMP),
              p_codrotina, nf.codfunclanc, 1, NVL(nf.idcodconta, tipodoc.idcodconta));

      INSERT INTO msparcelas (id, idlanc, numparcela, duplicata, valor, vloriginal,
                              moeda, vpago, dtvenc, codcob, codvendedor)
      VALUES (seq_prox_id_parcelas.NEXTVAL, v_idlanc, 1, '1/1', nf.vltotal,
              nf.vltotal, 'R', 0, v_dtvenc, 'D', nf.codvendedor);

      INSERT INTO msnfcob (numtrans, codcob, dtvenc, valor, parcela)
      VALUES (nf.numtrans, 'D', v_dtvenc, nf.vltotal, 1);

      IF UPPER(p_simular) = 'S' THEN
        ROLLBACK;
      ELSE
        COMMIT;
      END IF;
      p_faturados := p_faturados + 1;

    EXCEPTION
      WHEN e_pula OR e_ocupado THEN
        ROLLBACK;   -- solta a trava; fica para a proxima rodada
      WHEN OTHERS THEN
        v_erro := 'FATURAR_ORCAMENTO: pedido ' || c.numtrans || ' - ERRO ' ||
                  SQLCODE || ': ' || SUBSTR(SQLERRM, 1, 500);
        ROLLBACK;
        p_recusados := p_recusados + 1;
        IF UPPER(p_simular) <> 'S' THEN
          INSERT INTO msapolo_gerar_nf_log (numtrans_pdv, numtrans_erp, retorno)
            VALUES (v_numvenda, c.numtrans, v_erro);
          COMMIT;
        END IF;
    END;
  END LOOP;
END FATURAR_ORCAMENTO_AUTOMATICO;
/

-- Job: a cada 30 minutos
BEGIN
  DBMS_SCHEDULER.CREATE_JOB(
    job_name        => 'JOB_FATURAR_ORCAMENTO_AUTO',
    job_type        => 'PLSQL_BLOCK',
    job_action      => 'DECLARE v_f NUMBER; v_r NUMBER; BEGIN FATURAR_ORCAMENTO_AUTOMATICO(v_f, v_r); END;',
    start_date      => SYSTIMESTAMP,
    repeat_interval => 'FREQ=MINUTELY;INTERVAL=30',
    enabled         => FALSE,
    comments        => 'Fatura os orcamentos do PDV (FATURAR_ORCAMENTO_AUTOMATICO)');
END;
/

-- O job nasce DESLIGADO. Para ligar:
--   BEGIN DBMS_SCHEDULER.ENABLE('JOB_FATURAR_ORCAMENTO_AUTO'); END;
