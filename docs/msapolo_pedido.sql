-- ============================================================================
-- ApoloWeb - faturar no PDV os pedidos em orcamento (MSNF.POSICAO = 'O')
--
-- O caixa (F7 Pedidos) carrega um pedido gravado pela 3185, pela Venda
-- Assistida ou pela 3085 na posicao 'O', vende, recebe e emite a NFC-e. Na
-- retaguarda o PROPRIO pedido vira a nota: MSNF de mesmo NUMTRANS passa de
-- 'O' para 'F', com numped e vendedor do pedido. Nao nasce outra transacao.
--
-- O que este script cria:
--   1. MSAPOLO_PEDIDO ........ reserva do pedido no caixa (um pedido, um caixa)
--   2. MSAPOLO_SOURCE_BKP .... fonte anterior da MSAPOLO_GERAR_NF
--   3. MSAPOLO_GRAVAR_NF ..... grava a MSNF da venda: no pedido, se houver
--   4. Ajuste de UMA linha na MSAPOLO_GERAR_NF instalada (mantem a
--      personalizacao do cliente): o "INSERT INTO msnf VALUES nf;" passa a
--      chamar a MSAPOLO_GRAVAR_NF.
--
-- O PDV confere o passo 4 antes de carregar um pedido: sem ele, o F7 avisa que
-- a retaguarda nao esta preparada e nao carrega nada.
--
-- COMO RODAR: no schema do cliente, DEPOIS de msapolo_venda e msapolo_gerar_nf
--   sqlplus USUARIO@servidor:porta/servico @msapolo_pedido.sql
--   DBeaver: Executar script (Alt+X).
-- Pode rodar de novo: o que ja existe e' mantido. Se a MSAPOLO_GERAR_NF for
-- reinstalada por outro script, rode este de novo (passo 4).
-- ============================================================================

SET SERVEROUTPUT ON

-- ---------------------------------------------------------------- 1. reserva
-- status 'A' = em uso no caixa (venda aberta, ou fechada e ainda nao enviada)
--        'F' = venda enviada; numtrans_pdv = msapolo_venda.numtrans
-- A venda cancelada antes do envio apaga a linha. Caixa que quebrou com pedido
-- em uso: depois de confirmar que a venda NAO foi fechada la, libere com
--   DELETE FROM msapolo_pedido WHERE numtrans = <pedido> AND status = 'A';
BEGIN
  EXECUTE IMMEDIATE '
CREATE TABLE msapolo_pedido (
  numtrans      NUMBER(15)   NOT NULL,
  codfilial     VARCHAR2(2)  NOT NULL,
  numcaixa      NUMBER(5)    NOT NULL,
  matricula     NUMBER(10),
  status        VARCHAR2(1)  DEFAULT ''A'' NOT NULL,
  dthora        DATE         DEFAULT SYSDATE NOT NULL,
  numcupom      NUMBER(10),
  numtrans_pdv  NUMBER(15),
  CONSTRAINT pk_msapolo_pedido PRIMARY KEY (numtrans),
  CONSTRAINT ck_msapolo_pedido CHECK (status IN (''A'', ''F''))
)';
EXCEPTION WHEN OTHERS THEN
  IF SQLCODE <> -955 THEN RAISE; END IF;
END;
/

BEGIN
  EXECUTE IMMEDIATE
    'CREATE INDEX msapolo_pedido_idx01 ON msapolo_pedido (numtrans_pdv)';
EXCEPTION WHEN OTHERS THEN
  IF SQLCODE <> -955 THEN RAISE; END IF;
END;
/

-- ------------------------------------------------- 2. copia do fonte anterior
BEGIN
  EXECUTE IMMEDIATE '
CREATE TABLE msapolo_source_bkp (
  nome    VARCHAR2(30),
  dthora  DATE DEFAULT SYSDATE,
  fonte   CLOB
)';
EXCEPTION WHEN OTHERS THEN
  IF SQLCODE <> -955 THEN RAISE; END IF;
END;
/

-- ---------------------------------------------------- 3. grava a MSNF da venda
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
    IF ped.posicao <> 'O' OR ped.dtcancel IS NOT NULL THEN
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

SHOW ERRORS PROCEDURE MSAPOLO_GRAVAR_NF;

-- ------------------------------ 4. MSAPOLO_GERAR_NF passa a chamar o passo 3
-- Troca so o INSERT em MSNF do fonte instalado. Se a procedure nova ficar
-- invalida, volta a anterior.
DECLARE
  c_nome    CONSTANT VARCHAR2(30)  := 'MSAPOLO_GERAR_NF';
  c_insert  CONSTANT VARCHAR2(100) := 'insert\s+into\s+msnf\s+values\s+nf\s*;';
  v_fonte   CLOB;
  v_novo    CLOB;
  v_ocor    PLS_INTEGER;
  v_status  VARCHAR2(10);
BEGIN
  SELECT MAX(status) INTO v_status FROM user_objects
   WHERE object_name = 'MSAPOLO_GRAVAR_NF' AND object_type = 'PROCEDURE';
  IF NVL(v_status, 'X') <> 'VALID' THEN
    RAISE_APPLICATION_ERROR(-20001, 'MSAPOLO_GRAVAR_NF invalida: nada foi alterado na ' || c_nome);
  END IF;

  DBMS_LOB.CREATETEMPORARY(v_fonte, TRUE);
  FOR l IN (SELECT text FROM user_source
             WHERE name = c_nome AND type = 'PROCEDURE' ORDER BY line) LOOP
    DBMS_LOB.WRITEAPPEND(v_fonte, LENGTH(l.text), l.text);
  END LOOP;

  IF DBMS_LOB.GETLENGTH(v_fonte) = 0 THEN
    RAISE_APPLICATION_ERROR(-20002, c_nome || ' nao existe: rode antes o msapolo_gerar_nf.sql');
  END IF;
  IF INSTR(UPPER(v_fonte), 'MSAPOLO_GRAVAR_NF') > 0 THEN
    DBMS_OUTPUT.PUT_LINE(c_nome || ' ja chama a MSAPOLO_GRAVAR_NF: nada a fazer.');
    RETURN;
  END IF;

  v_ocor := REGEXP_COUNT(v_fonte, c_insert, 1, 'i');
  IF v_ocor <> 1 THEN
    RAISE_APPLICATION_ERROR(-20003, 'Esperado 1 "INSERT INTO msnf VALUES nf;" na ' ||
      c_nome || ' e ha ' || v_ocor || '. Ajuste a mao: MSAPOLO_GRAVAR_NF(p_numtrans_pdv, nf); ' ||
      'p_numtrans_erp := nf.numtrans;');
  END IF;

  INSERT INTO msapolo_source_bkp (nome, fonte) VALUES (c_nome, v_fonte);
  COMMIT;

  v_novo := REGEXP_REPLACE(v_fonte, c_insert,
    'MSAPOLO_GRAVAR_NF(p_numtrans_pdv, nf);   -- pedido do ERP: vira esta nota' || CHR(10) ||
    '  p_numtrans_erp := nf.numtrans;', 1, 1, 'i');
  EXECUTE IMMEDIATE 'CREATE OR REPLACE ' || v_novo;

  SELECT status INTO v_status FROM user_objects
   WHERE object_name = c_nome AND object_type = 'PROCEDURE';
  IF v_status <> 'VALID' THEN
    EXECUTE IMMEDIATE 'CREATE OR REPLACE ' || v_fonte;
    RAISE_APPLICATION_ERROR(-20004, 'A ' || c_nome || ' alterada ficou invalida: ' ||
      'voltou a anterior. Fonte em msapolo_source_bkp.');
  END IF;
  DBMS_OUTPUT.PUT_LINE(c_nome || ' ajustada. Fonte anterior em MSAPOLO_SOURCE_BKP.');
END;
/

-- Conferencia: as tres linhas tem de vir VALID
SELECT object_name, status FROM user_objects
 WHERE object_name IN ('MSAPOLO_PEDIDO', 'MSAPOLO_GRAVAR_NF', 'MSAPOLO_GERAR_NF')
   AND object_type IN ('TABLE', 'PROCEDURE')
 ORDER BY 1;
