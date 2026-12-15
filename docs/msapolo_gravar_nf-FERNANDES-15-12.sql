-- ============================================================================
-- FERNANDES (82.39.244.20:7721/ORDOTY) - MSAPOLO_GRAVAR_NF, 15/12/2026
--
-- A TRG_MSNF da FERNANDES (do cliente, fica) grava o orcamento do PDV
-- (rotina 8002) como POSICAO 'L' e CODOPER 'SM'. O ApoloWeb passou a listar e
-- carregar esse pedido na F7 (uPedidosERP, SQL_EM_ORCAMENTO), so quando
-- CODROTINALANC = 8002. Aqui, na venda, o pedido do orcamento do PDV em 'L'
-- tambem e' reaproveitado (vira a nota); antes so 'O' valia e sairia uma nota
-- nova, deixando o pedido aberto. Pedido 'L' de outra rotina continua recusado
-- (ja esta indo para a carga). Unica mudanca sobre o fonte instalado de 25/11.
--
-- INSTALAR: rodar como script (sqlplus @arquivo, ou Alt+X no DBeaver). So DDL.
-- DESFAZER: msapolo_gravar_nf-FERNANDES-antes-15-12.sql
-- ============================================================================

CREATE OR REPLACE PROCEDURE MSAPOLO_GRAVAR_NF (
  p_numtrans_pdv IN     NUMBER,
  nf             IN OUT msnf%ROWTYPE
) IS
  -- Chamada pela MSAPOLO_GERAR_NF no lugar do INSERT em MSNF, com o cabecalho
  -- ja montado. NAO commita. Devolve em nf o numtrans/numped/vendedor que
  -- valem: os itens e o financeiro gerados depois saem com eles.
  ped       msnf%ROWTYPE;
  v_pedido  NUMBER;
  v_novo    NUMBER := nf.numtrans;
  v_motivo  VARCHAR2(200);
  v_qtd     NUMBER;
  e_filhos  EXCEPTION;
  PRAGMA EXCEPTION_INIT(e_filhos, -2292);
BEGIN
  SELECT MAX(numtrans) INTO v_pedido
    FROM msapolo_pedido
   WHERE numtrans_pdv = p_numtrans_pdv AND status = 'F';

  -- Venda comum (ou orcamento do PDV): como sempre foi
  IF v_pedido IS NULL THEN
    INSERT INTO msnf VALUES nf;
    RETURN;
  END IF;

  -- Pedido preso por outra sessao (3185 gravando): o erro sobe, a
  -- MSAPOLO_GERAR_NF desfaz e o job tenta de novo
  BEGIN
    SELECT * INTO ped FROM msnf WHERE numtrans = v_pedido FOR UPDATE WAIT 30;
    -- Orcamento do PDV (rotina 8002) vale tambem em 'L': a TRG_MSNF o libera
    IF NOT (ped.posicao = 'O' OR (ped.posicao = 'L' AND ped.codrotinalanc = 8002))
       OR ped.dtcancel IS NOT NULL THEN
      v_motivo := 'ESTAVA NA POSICAO ' || ped.posicao;
    ELSIF LTRIM(ped.codfilial, '0') <> LTRIM(nf.codfilial, '0') THEN
      v_motivo := 'E DA FILIAL ' || ped.codfilial;
    END IF;
  EXCEPTION WHEN NO_DATA_FOUND THEN
    v_motivo := 'NAO EXISTE MAIS';
  END;

  IF v_motivo IS NULL THEN
    SAVEPOINT sp_msapolo_pedido;
    BEGIN
      -- Os itens sao os da venda: a MSAPOLO_GERAR_NF grava logo em seguida
      DELETE FROM msmov WHERE numtrans = v_pedido;

      -- So os campos que a venda decide. Plano, regiao, frete, entrega etc.
      -- continuam os do pedido.
      UPDATE msnf SET
             codcli        = nf.codcli,
             codoper       = nf.codoper,
             tipo          = nf.tipo,
             posicao       = nf.posicao,
             status        = nf.status,
             faturamento   = nf.faturamento,
             bonificado    = nf.bonificado,
             tpimp         = nf.tpimp,
             idcodconta    = nf.idcodconta,
             numnota       = nf.numnota,
             serie         = nf.serie,
             especie       = nf.especie,
             chavenfe      = nf.chavenfe,
             numvolumes    = nf.numvolumes,
             numitens      = nf.numitens,
             vltotal       = nf.vltotal,
             numped        = NVL(numped, nf.numped),
             codvendedor   = NVL(codvendedor, nf.codvendedor),
             codsupervisor = NVL(codsupervisor, nf.codsupervisor),
             dtemissao     = nf.dtemissao,
             dtsaida       = nf.dtsaida,
             dthora        = nf.dthora,
             dtultalter    = nf.dtultalter,
             codfunclanc   = nf.codfunclanc,
             codrotinalanc = nf.codrotinalanc,
             codcob        = NVL(nf.codcob, codcob),
             obs           = SUBSTRB(nf.obs || CASE WHEN TRIM(obs) IS NOT NULL
                                                    THEN ' - ' || obs END, 1, 250)
       WHERE numtrans = v_pedido;

      -- Campo que so existe em parte das bases
      SELECT COUNT(*) INTO v_qtd FROM user_tab_columns
       WHERE table_name = 'MSNF' AND column_name = 'NUMPROTOCOLO_ENVIO';
      IF v_qtd > 0 THEN
        EXECUTE IMMEDIATE
          'UPDATE msnf SET numprotocolo_envio = (SELECT SUBSTR(protocolo_nfe, 1, 20) ' ||
          'FROM msapolo_venda WHERE numtrans = :1) WHERE numtrans = :2'
          USING p_numtrans_pdv, v_pedido;
      END IF;

      nf.numtrans      := ped.numtrans;
      nf.numped        := NVL(ped.numped, nf.numped);
      nf.codvendedor   := NVL(ped.codvendedor, nf.codvendedor);
      nf.codsupervisor := NVL(ped.codsupervisor, nf.codsupervisor);
      RETURN;
    EXCEPTION WHEN e_filhos THEN
      -- Item do pedido preso a outro documento: nao da para reaproveitar
      ROLLBACK TO sp_msapolo_pedido;
      nf.numtrans := v_novo;
      v_motivo    := 'TEM ITEM VINCULADO A OUTRO DOCUMENTO';
    END;
  END IF;

  -- A NFC-e ja foi autorizada: a nota tem de existir de qualquer jeito. Sai em
  -- transacao propria e a observacao diz por que o pedido ficou como estava.
  nf.obs := SUBSTRB(nf.obs || ' - PEDIDO ' || v_pedido || ' ' || v_motivo, 1, 250);
  INSERT INTO msnf VALUES nf;
END MSAPOLO_GRAVAR_NF;
/
