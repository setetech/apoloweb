-- ============================================================================
-- REALLOUCAS - atualizacao do ApoloWeb -> ERP (23/10/2026)
--
-- Sintoma: orcamentos e cupons do PDV (filial 14, caixa 11) nao aparecem no
-- ERP. O PDV sobe tudo para msapolo_venda sem erro (sync-20261023.log); o que
-- para e' a geracao da MSNF:
--   * a MSAPOLO_GERAR_NF instalada (22/10 11:29) e' anterior ao orcamento:
--     trata codoper='O' como venda faturada, baixa estoque e procura serie;
--   * msapolo_caixa do caixa 11 esta sem serie_nfce;
--   * sangria/suprimento recusados: ORA-01400 em MSAPOLO_NUMERARIO.ID.
--
-- O que este script faz (pode rodar mais de uma vez):
--   0. diagnostico (so leitura) - rode e guarde a saida
--   1. serie_nfce = 1 no caixa 11 da filial 14 (so se estiver vazia)
--   2. sequence + trigger para o ID da msapolo_numerario
--   3. MSAPOLO_GERAR_NF = a versao do REALLOUCAS (estoque, qtunit, msparametro,
--      mstransacao.numtrans, serie por msapolo_caixa) + orcamento:
--      codoper 'O' vira MSNF POSICAO='O', serie do msapolo_caixa, especie
--      65, sem chave e numnota 0, SEM baixa
--      de MSEST e SEM financeiro
--   4. log + MSAPOLO_PROCESSAR_PENDENTES (pega 'V' com chave e 'O') + job
--   5. roda a varredura uma vez e mostra o resultado
--
-- DESFAZER a procedure: docs/msapolo_gerar_nf-REALLOUCAS.sql (versao de 22/10).
--
-- COMO RODAR (sqlplus entende o "/" de fim de bloco PL/SQL):
--   sqlplus REALLOUCAS@SERVREAL:1521/GOLD @atualizacao-REALLOUCAS-23-10.sql
-- No DBeaver: Executar script (Alt+X), nunca Ctrl+Enter.
-- ============================================================================

SET SERVEROUTPUT ON
SET LINESIZE 250
SET PAGESIZE 200

-- ---------------------------------------------------------------------------
-- 0. Diagnostico (antes)
-- ---------------------------------------------------------------------------
-- Caixas cadastrados. ATENCAO: dois caixas do mesmo CNPJ com a mesma serie
-- = numeracao de NFC-e duplicada na SEFAZ. O caixa 11 ja emitiu as notas 1 a 8
-- na serie 1 (chaves 52261069526445000106650010000000xx...).
SELECT codfilial, numcaixa, serie_nfce, numseriehd FROM msapolo_caixa ORDER BY codfilial, numcaixa;

-- Vendas do PDV ainda sem MSNF
SELECT numtrans, codfilial, numcaixa, numcupom, codoper, valorvenda,
       CASE WHEN NVL(TRIM(chavenfe), 'x') = 'x' THEN 'sem chave' ELSE 'com chave' END chave
  FROM msapolo_venda
 WHERE numtrans_erp IS NULL
 ORDER BY numtrans;


-- ---------------------------------------------------------------------------
-- 1. Serie do caixa 11 (filial 14)
--    1 = a serie que o caixa ja usa (SERIE_NFCE local e as chaves emitidas).
--    So grava se estiver vazia: trocar serie de caixa que ja emitiu nao e'
--    coisa de script.
-- ---------------------------------------------------------------------------
UPDATE msapolo_caixa
   SET serie_nfce = 1
 WHERE codfilial = '14'
   AND numcaixa  = 11
   AND serie_nfce IS NULL;

COMMIT;


-- ---------------------------------------------------------------------------
-- 2. ID da msapolo_numerario
--    O PDV nao manda o ID (INSERT sem a coluna). Sequence + trigger em vez de
--    DEFAULT seq.NEXTVAL, que so existe do 12c em diante. A sequence comeca
--    depois do maior ID existente.
-- ---------------------------------------------------------------------------
DECLARE
  v_qtd NUMBER;
  v_ini NUMBER;
BEGIN
  SELECT COUNT(*) INTO v_qtd FROM user_sequences
   WHERE sequence_name = 'MSAPOLO_NUMERARIO_SEQ';
  IF v_qtd = 0 THEN
    EXECUTE IMMEDIATE 'SELECT NVL(MAX(id), 0) + 1 FROM msapolo_numerario' INTO v_ini;
    EXECUTE IMMEDIATE 'CREATE SEQUENCE msapolo_numerario_seq START WITH ' || v_ini ||
                      ' INCREMENT BY 1 NOCACHE';
    DBMS_OUTPUT.PUT_LINE('msapolo_numerario_seq criada, inicio ' || v_ini);
  ELSE
    DBMS_OUTPUT.PUT_LINE('msapolo_numerario_seq ja existia');
  END IF;
END;
/

CREATE OR REPLACE TRIGGER msapolo_numerario_bi
  BEFORE INSERT ON msapolo_numerario
  FOR EACH ROW
  WHEN (NEW.id IS NULL)
BEGIN
  SELECT msapolo_numerario_seq.NEXTVAL INTO :NEW.id FROM dual;
END;
/

SHOW ERRORS TRIGGER msapolo_numerario_bi


-- ---------------------------------------------------------------------------
-- 3. A procedure
-- ---------------------------------------------------------------------------
CREATE OR REPLACE
PROCEDURE MSAPOLO_GERAR_NF (
  p_numtrans_pdv IN  NUMBER,                  -- msapolo_venda.numtrans
  p_codrotina    IN  NUMBER   DEFAULT 8002,   -- rotina do PDV
  p_matricula    IN  NUMBER   DEFAULT NULL,   -- default: operador da venda
  p_numtrans_erp OUT NUMBER,                  -- msnf.numtrans gerado
  p_retorno      OUT VARCHAR2                 -- 'sucesso' ou o motivo da recusa
) IS
  venda    msapolo_venda%ROWTYPE;
  nf       msnf%ROWTYPE;
  mov      msmov%ROWTYPE;
  lanc     mslanc%ROWTYPE;
  parcela  msparcelas%ROWTYPE;
  tipodoc  mstipodoc%ROWTYPE;
  produto  msproduto%ROWTYPE;

  -- PL/SQL nao aceita "registro := NULL"; zerar e' atribuir um record vazio
  mov_vazio     msmov%ROWTYPE;
  parcela_vazia msparcelas%ROWTYPE;

  v_codoper     VARCHAR2(5);
  v_codcli      NUMBER;
  v_matricula   NUMBER;
  v_item        NUMBER := 0;
  v_qtd         NUMBER;
  v_totparc     NUMBER;
  v_numparcela  NUMBER := 0;
  v_soma_pagto  NUMBER;
  v_chave       VARCHAR2(60);
  v_orcamento   BOOLEAN := FALSE;   -- codoper 'O': orcamento do PDV (aba F7)

  -- ICMS dos itens: o do XML autorizado da NFC-e (ver LerDetXml e a 4.5)
  TYPE t_det IS RECORD (
    cprod  VARCHAR2(60),
    vbc    NUMBER,
    picms  NUMBER,
    vicms  NUMBER
  );
  TYPE t_tab_det IS TABLE OF t_det INDEX BY PLS_INTEGER;
  v_det         t_tab_det;   -- det do XML, indexado pelo nItem
  v_cst         VARCHAR2(3);
  v_vbc         NUMBER;
  v_vicms       NUMBER;
  v_picms       NUMBER;

  e_recusa EXCEPTION;

  -- A chave da NFC-e carrega serie (pos 23-25) e numero (pos 26-34). Usar a
  -- numeracao ja autorizada evita divergir do que foi para a SEFAZ.
  FUNCTION SerieDaChave(p_chave VARCHAR2) RETURN VARCHAR2 IS
  BEGIN
    IF LENGTH(NVL(p_chave, '')) <> 44 THEN RETURN NULL; END IF;
    RETURN TO_CHAR(TO_NUMBER(SUBSTR(p_chave, 23, 3)));
  EXCEPTION WHEN OTHERS THEN RETURN NULL;
  END;

  FUNCTION NumNotaDaChave(p_chave VARCHAR2) RETURN NUMBER IS
  BEGIN
    IF LENGTH(NVL(p_chave, '')) <> 44 THEN RETURN 0; END IF;
    RETURN TO_NUMBER(SUBSTR(p_chave, 26, 9));
  EXCEPTION WHEN OTHERS THEN RETURN 0;
  END;

  -- O PDV manda data/hora como texto 'YYYY-MM-DD HH24:MI:SS', e vazio e' comum
  -- (pagamento a vista nao tem vencimento). TO_DATE direto derrubaria a venda
  -- inteira por causa de um campo em branco.
  FUNCTION DataDeTexto(p_txt VARCHAR2, p_default DATE) RETURN DATE IS
  BEGIN
    IF TRIM(NVL(p_txt, '')) IS NULL THEN RETURN p_default; END IF;
    IF LENGTH(TRIM(p_txt)) >= 19 THEN
      RETURN TO_DATE(SUBSTR(TRIM(p_txt), 1, 19), 'YYYY-MM-DD HH24:MI:SS');
    END IF;
    RETURN TO_DATE(SUBSTR(TRIM(p_txt), 1, 10), 'YYYY-MM-DD');
  EXCEPTION WHEN OTHERS THEN RETURN p_default;
  END;


  -- Numero do XML: sempre com ponto decimal, independente do NLS da sessao
  FUNCTION NumeroXml(p_txt VARCHAR2) RETURN NUMBER IS
  BEGIN
    RETURN NVL(TO_NUMBER(TRIM(p_txt), '9999999999999D9999',
                         'NLS_NUMERIC_CHARACTERS=''.,'''), 0);
  EXCEPTION WHEN OTHERS THEN RETURN 0;
  END;

  -- det/imposto/ICMS do XML autorizado (MSDOCELETRONICO, ligado pela chave;
  -- o numtrans de la e' outro). nItem conta so os itens nao cancelados, na
  -- ordem de numseqitem - a mesma numeracao do msmov.item da 4.5.
  -- Sem XML (ainda nao subiu) ou XML ilegivel: v_det vazio, e o item usa o
  -- vBC/vICMS que o PDV gravou do mesmo XML em msapolo_venda_item.
  -- O CLOB e' lido na propria XMLTABLE pelo ROWID: no 11g, CLOB que passa
  -- por subconsulta pode chegar nulo e XMLTYPE(NULL) da ORA-06502.
  PROCEDURE LerDetXml(p_chave VARCHAR2) IS
    v_rid ROWID;
  BEGIN
    v_det.DELETE;
    IF LENGTH(NVL(p_chave, '')) <> 44 THEN RETURN; END IF;

    BEGIN
      SELECT rid INTO v_rid FROM (
        SELECT d.ROWID rid
          FROM msdoceletronico d
         WHERE d.chavenfe = p_chave
           AND d.tipo = 'P'
           AND d.xml_nfe IS NOT NULL
         ORDER BY d.numtrans)
       WHERE ROWNUM = 1;
    EXCEPTION WHEN NO_DATA_FOUND THEN RETURN;
    END;

    FOR x IN (SELECT x.nitem, TRIM(x.cprod) cprod, x.vbc, x.picms, x.vicms
                FROM msdoceletronico d,
                     XMLTABLE(XMLNAMESPACES(DEFAULT 'http://www.portalfiscal.inf.br/nfe'),
                              '//det'
                              -- SUBSTR a partir do primeiro '<' descarta BOM
                              -- e lixo antes do XML, que o XMLTYPE recusa
                              PASSING XMLTYPE(SUBSTR(d.xml_nfe, INSTR(d.xml_nfe, '<')))
                              COLUMNS nitem NUMBER       PATH '@nItem',
                                      cprod VARCHAR2(60) PATH 'prod/cProd',
                                      vbc   VARCHAR2(30) PATH 'imposto/ICMS/*/vBC',
                                      picms VARCHAR2(30) PATH 'imposto/ICMS/*/pICMS',
                                      vicms VARCHAR2(30) PATH 'imposto/ICMS/*/vICMS') x
               WHERE d.ROWID = v_rid) LOOP
      v_det(x.nitem).cprod := x.cprod;
      v_det(x.nitem).vbc   := NumeroXml(x.vbc);
      v_det(x.nitem).picms := NumeroXml(x.picms);
      v_det(x.nitem).vicms := NumeroXml(x.vicms);
    END LOOP;
  EXCEPTION WHEN OTHERS THEN
    v_det.DELETE;
  END;

BEGIN
  p_numtrans_erp := NULL;
  p_retorno      := 'sucesso';

  -- ---- 4.1 venda de origem -------------------------------------------------
  BEGIN
    SELECT * INTO venda FROM msapolo_venda WHERE numtrans = p_numtrans_pdv;
  EXCEPTION
    WHEN NO_DATA_FOUND THEN
      p_retorno := 'Venda ' || p_numtrans_pdv || ' nao encontrada em msapolo_venda';
      RAISE e_recusa;
  END;

  IF venda.numtrans_erp IS NOT NULL THEN
    -- Idempotente de proposito: o PDV pode reenviar a mesma venda
    p_numtrans_erp := venda.numtrans_erp;
    p_retorno := 'Venda ja processada (numtrans ERP ' || venda.numtrans_erp || ')';
    RETURN;
  END IF;

  IF NVL(venda.codoper, 'V') = 'C' THEN
    p_retorno := 'Venda cancelada no PDV - nada a gerar';
    RAISE e_recusa;
  END IF;

  -- Orcamento: nao foi para a SEFAZ, nao tem chave nem pagamento
  v_orcamento := NVL(venda.codoper, 'V') = 'O';

  IF NVL(venda.valorvenda, 0) = 0 THEN
    p_retorno := 'Venda com valor zerado';
    RAISE e_recusa;
  END IF;

  v_matricula := NVL(p_matricula, venda.codoperador);

  -- ---- 4.2 tipo de documento ----------------------------------------------
  v_codoper := 'S';   -- decidido com o cliente: Venda de Mercadoria
  BEGIN
    SELECT * INTO tipodoc FROM mstipodoc WHERE codoper = v_codoper;
  EXCEPTION
    WHEN NO_DATA_FOUND THEN
      p_retorno := 'mstipodoc sem o codoper ' || v_codoper;
      RAISE e_recusa;
  END;

  -- ---- 4.3 cliente ---------------------------------------------------------
  v_codcli := NVL(venda.codcli, 0);
  IF v_codcli = 0 THEN
    SELECT TO_NUMBER(MAX(conteudo)) INTO v_codcli
      FROM msparametro
     WHERE nome = 'APOLO_CODCLI_CONSUMIDOR'
       AND codfilial IN (venda.codfilial, '99');
  END IF;

  SELECT COUNT(*) INTO v_qtd FROM mscliente WHERE codcli = v_codcli;
  IF NVL(v_codcli, 0) = 0 OR v_qtd = 0 THEN
    p_retorno := 'Cliente do consumidor nao identificado nao configurado. ' ||
                 'Gravar o codcli em msparametro APOLO_CODCLI_CONSUMIDOR.';
    RAISE e_recusa;
  END IF;

  -- ---- 4.4 cabecalho (MSNF) ------------------------------------------------
  v_chave := REPLACE(TRIM(venda.chavenfe), 'NFe', '');

  nf.numtrans      := seq_prox_numtrans_mov.NEXTVAL;
  p_numtrans_erp   := nf.numtrans;
  INSERT INTO mstransacao (numtrans, tipo, dthora)
    VALUES (nf.numtrans, 1, SYSDATE);

  nf.codfilial          := venda.codfilial;
  nf.codcli             := v_codcli;
  nf.codoper            := tipodoc.codoper;
  nf.tipo               := 'S';
  nf.posicao            := 'F';                      -- venda de PDV ja nasce faturada
  nf.status             := tipodoc.status;
  nf.faturamento        := NVL(tipodoc.faturamento, 'S');
  nf.bonificado         := NVL(tipodoc.bonificado, 'N');
  nf.tpimp              := tipodoc.tpimp;
  -- Conta financeira: a do tipo de documento de venda, como o ERP faz.
  -- MSLANC.IDCODCONTA e NOT NULL aqui; sem ela dava ORA-01400 e nao saia MSNF.
  SELECT idcodconta INTO nf.idcodconta FROM mstipodoc WHERE codoper = 'S';
  nf.numprotocolo_envio := venda.protocolo_nfe;

  -- Orcamento nao e' documento fiscal: sem chave, numnota 0. MSNF.SERIE e
  -- MSNF.ESPECIE sao NOT NULL no REALLOUCAS: vai a serie do caixa
  -- (msapolo_caixa) e a especie da NFC-e; quem separa e' a POSICAO 'O'.
  IF v_orcamento THEN
    v_chave    := NULL;
    nf.posicao := 'O';
    nf.numnota := 0;
    nf.especie := '65';
    SELECT TO_CHAR(MAX(serie_nfce)) INTO nf.serie
      FROM msapolo_caixa
     WHERE codfilial = nf.codfilial AND numcaixa = venda.numcaixa;
    IF nf.serie IS NULL THEN
      p_retorno := 'Orcamento: caixa ' || venda.numcaixa || ' da filial ' ||
                   nf.codfilial || ' sem serie_nfce em msapolo_caixa';
      RAISE e_recusa;
    END IF;
  ELSE
  -- Numeracao: a da NFC-e autorizada. Sem chave (contingencia nao transmitida)
  -- cai no msseriedoc e numnota 0, como a 3185 faz para pedido.
  nf.numnota := NumNotaDaChave(v_chave);
  nf.serie   := SerieDaChave(v_chave);
  IF nf.serie IS NULL THEN
    BEGIN
      nf.especie := '65';
      SELECT serie_nfce INTO nf.serie
        FROM msapolo_caixa
       WHERE codfilial = nf.codfilial AND numcaixa = venda.numcaixa;
    EXCEPTION WHEN NO_DATA_FOUND THEN
      p_retorno := 'msseriedoc sem serie para codfilial ' || nf.codfilial ||' numcaixa ' || venda.numcaixa;
      RAISE e_recusa;
    END;
  ELSE
    nf.especie := '65';                         -- NFC-e
  END IF;
  END IF;   -- v_orcamento

  nf.chavenfe      := v_chave;
  nf.numvolumes    := 1;
  nf.numitens      := NVL(venda.qtdeitens, 0);
  nf.vltotal       := NVL(venda.valorvenda, 0)
                      - NVL(venda.valordesc, 0)
                      + NVL(venda.valorencargo, 0);
  nf.vlfrete       := 0;
  nf.vloutrasdesp  := 0;
  nf.codvendedor   := venda.codoperador;
  BEGIN
    SELECT codgestor INTO nf.codsupervisor FROM msfunc WHERE matricula = nf.codvendedor;
  EXCEPTION WHEN OTHERS THEN nf.codsupervisor := venda.codsupervisor;
  END;

  nf.dtemissao     := TRUNC(DataDeTexto(venda.dthriniciovenda, SYSDATE));
  nf.dtsaida       := nf.dtemissao;
  nf.dthora        := DataDeTexto(venda.dthrfimvenda, SYSDATE);
  nf.dtultalter    := CURRENT_TIMESTAMP;
  nf.codfunclanc   := v_matricula;
  nf.codrotinalanc := p_codrotina;
  nf.obs           := CASE WHEN v_orcamento THEN 'ORCAMENTO ' END ||
                      'PDV caixa ' || venda.numcaixa ||
                      ' cupom ' || venda.numcupom;

  -- Cobranca da NF: a do pagamento de maior valor do cupom
  BEGIN
    SELECT codcob INTO nf.codcob FROM (
      SELECT codcob FROM msapolo_venda_pagto
       WHERE numtrans = p_numtrans_pdv
       GROUP BY codcob ORDER BY SUM(valor) DESC)
     WHERE ROWNUM = 1;
  EXCEPTION WHEN NO_DATA_FOUND THEN nf.codcob := NULL;
  END;

  SELECT NVL(MAX(numped), 0) + 1 INTO nf.numped FROM msnf;

  INSERT INTO msnf VALUES nf;

  -- det do XML autorizado, para o ICMS dos itens (4.5)
  LerDetXml(v_chave);

  -- ---- 4.5 itens (MSMOV) ---------------------------------------------------
  FOR reg IN (SELECT * FROM msapolo_venda_item
               WHERE numtrans = p_numtrans_pdv
                 AND dtcancel IS NULL
               ORDER BY numseqitem) LOOP

    BEGIN
      SELECT * INTO produto FROM msproduto WHERE codprod = reg.codprod;
    EXCEPTION WHEN NO_DATA_FOUND THEN
      p_retorno := 'Produto ' || reg.codprod || ' (cupom ' || venda.numcupom ||
                   ') nao existe em msproduto';
      RAISE e_recusa;
    END;

    v_item := v_item + 1;
    mov := mov_vazio;

    mov.id            := seq_prox_id_mov.NEXTVAL;
    mov.numtrans      := nf.numtrans;
    mov.item          := v_item;
    mov.codprod       := reg.codprod;
    mov.codbarra      := reg.codbarra;
    mov.unidade       := NVL(reg.unidade, produto.unidade);
    mov.codfiscal     := reg.cfop;
    mov.sittribut_icms:=reg.icms_cst;
    mov.percicm       :=reg.aliqicms;
    mov.aliqicms      :=reg.aliqicms;

    mov.qt           := NVL(reg.qt, 0);
    mov.qt           := mov.qt*nvl(reg.qtunit,1);

    -- ICMS proprio do item = o do XML autorizado, copiado e nunca recalculado.
    -- Recalcular como qt x unitario arredondado divergia do XML (15 x 0,15 =
    -- 2,25 contra 11,25 x 20,5% = 2,31) e, com qtunit, multiplicava o valor da
    -- caixa pelas unidades (ICMS de 1.620.320,00 numa base de 197,60).
    -- Ordem: det do XML (nItem = v_item, conferido pelo cProd); sem XML, o que o
    -- PDV gravou do mesmo XML em msapolo_venda_item; CST sem debito proprio
    -- (30/40/41/50/60), que no XML nao tem vBC/vICMS, fica zerado. Sem nenhuma
    -- fonte fica NULL: a conferencia da ROT7003 acusa e o
    -- docs/update-vbc-vicms-nfe.sql completa quando o XML subir.
    v_cst   := SUBSTR(LPAD(TRIM(reg.icms_cst), 3, '0'), -2);
    v_vbc   := NULL;
    v_vicms := NULL;
    v_picms := reg.aliqicms;
    IF v_det.EXISTS(v_item) AND v_det(v_item).cprod = TO_CHAR(reg.codprod) THEN
      v_vbc   := v_det(v_item).vbc;
      v_vicms := v_det(v_item).vicms;
      IF v_vbc > 0 THEN
        v_picms := v_det(v_item).picms;
      END IF;
    ELSIF v_cst IN ('30', '40', '41', '50', '60') THEN
      v_vbc   := 0;
      v_vicms := 0;
    ELSIF reg.vbc_nfe IS NOT NULL THEN
      v_vbc   := reg.vbc_nfe;
      v_vicms := NVL(reg.vicms_nfe, 0);
    END IF;
    IF v_cst IN ('30', '40', '41', '50', '60') AND NVL(v_vbc, 0) = 0 THEN
      v_picms := 0;
    END IF;

    mov.percicm   := v_picms;
    mov.vbc_nfe   := ROUND(v_vbc, 2);
    mov.vicms_nfe := ROUND(v_vicms, 2);
    -- BASEICMS/VLICMS sao unitarios no ERP (quem le multiplica pelo qt e so usa
    -- quando VBC_NFE e' nulo); ficam derivados do total, nunca o contrario
    mov.baseicms  := mov.vbc_nfe   / NULLIF(mov.qt, 0);
    mov.vlicms    := mov.vicms_nfe / NULLIF(mov.qt, 0);

    mov.qtnf         := mov.qt;
    mov.fator_qt     := NVL(NULLIF(produto.fator_qt, 0), 1);
    mov.punit        := NVL(reg.punit, 0);
    mov.ptabela      := NVL(reg.ptabela, reg.punit);
    mov.pbaserca     := mov.ptabela;

    -- Convencao do cupom: vlprod e' BRUTO e o desconto anda separado
    mov.vlprod       := NVL(reg.vlprod, mov.punit * mov.qt);
    mov.vldesconto   := NVL(reg.vldesconto, 0);
    mov.vldescitem   := CASE WHEN mov.qt <> 0
                             THEN ROUND(mov.vldesconto / mov.qt, 4) ELSE 0 END;
    mov.vdesc        := mov.vldesconto;
    mov.vlflex       := ROUND(NVL(mov.punit, 0) - NVL(mov.pbaserca, 0), 2);
    mov.vloutros     := 0;
    mov.vlfrete      := 0;
    mov.tx_boleto    := 0;
    mov.vlcmv        := 0;

    mov.codoper      := tipodoc.codoper;
    mov.oper         := tipodoc.oper;
    mov.tipoprod     := 'M';
    mov.indtot       := 1;
    mov.bonificado   := 'N';
    mov.calc_impostos := 'N';
    mov.codrotina    := p_codrotina;
    mov.codfunclanc  := v_matricula;
    mov.codvendedor  := NVL(reg.codvendedor, venda.codoperador);
    mov.codfornec    := produto.codfornec;
    mov.dtmov        := nf.dthora;
    mov.dtcontrole   := nf.dthora;
    mov.dtcancel     := NULL;

    mov.peso_bruto   := ROUND(mov.qt * NVL(produto.pesobruto, 0), 2);

    -- Mesmo criterio da 3185: o PDV nao movimenta MSEST aqui
    mov.custo_atualizado := 'S';
    mov.estoq_atualizado := 'S';
    mov.processado       := 'S';

    BEGIN
      SELECT qtest, qtestger INTO mov.qtest_ant, mov.qtestger_ant
        FROM msest WHERE codprod = mov.codprod AND codfilial = nf.codfilial;
    EXCEPTION WHEN NO_DATA_FOUND THEN
      mov.qtest_ant := 0; mov.qtestger_ant := 0;
    END;

    -- Orcamento nao saiu da loja: nao baixa estoque
    IF NOT v_orcamento THEN
      UPDATE MSEST SET QTESTGER = nvl(QTESTGER,0) - nvl(mov.qt,0), QTEST = nvl(QTEST,0) - nvl(mov.qt,0)
      WHERE CODPROD = mov.codprod and codfilial = nf.codfilial;
    END IF;

    INSERT INTO msmov VALUES mov;
  END LOOP;

  IF v_item = 0 THEN
    p_retorno := 'Venda sem itens validos';
    RAISE e_recusa;
  END IF;

  -- ---- 4.6 financeiro (MSLANC / MSPARCELAS / MSNFCOB) ----------------------
  -- Gerado SEMPRE, e EM ABERTO: a baixa fica para a conferencia de caixa.
  SELECT COUNT(*), NVL(SUM(valor), 0) INTO v_totparc, v_soma_pagto
    FROM msapolo_venda_pagto WHERE numtrans = p_numtrans_pdv;

  -- Orcamento nao gera financeiro (nao ha o que receber ainda).
  IF v_totparc > 0 AND NOT v_orcamento THEN
    lanc.idlanc         := SEQ_PROX_ID_LANC.NEXTVAL;
    lanc.numtrans       := nf.numtrans;
    lanc.numnota        := nf.numnota;
    lanc.codfilial      := nf.codfilial;
    lanc.codcli         := nf.codcli;
    lanc.tiporp         := 'R';
    lanc.tipolanc       := 'C';
    lanc.situacao       := 'A';
    lanc.origemlanc     := 'MERC';
    lanc.historico      := 'Venda PDV cupom ' || venda.numcupom;
    lanc.valor          := nf.vltotal;
    lanc.dtemissao      := nf.dtemissao;
    lanc.dtlanc         := CURRENT_TIMESTAMP;
    lanc.dtcompetencia  := TRUNC(CURRENT_TIMESTAMP);
    lanc.codrotinalanc  := p_codrotina;
    lanc.codfunclanc    := v_matricula;
    lanc.totparcelaorig := v_totparc;
    lanc.idcodconta     := nf.idcodconta;

    INSERT INTO mslanc VALUES lanc;

    FOR pag IN (SELECT * FROM msapolo_venda_pagto
                 WHERE numtrans = p_numtrans_pdv
                 ORDER BY numparcela, codcob) LOOP

      v_numparcela := v_numparcela + 1;
      parcela := parcela_vazia;

      parcela.id          := seq_prox_id_parcelas.NEXTVAL;
      parcela.idlanc      := lanc.idlanc;
      parcela.numparcela  := v_numparcela;
      parcela.valor       := NVL(pag.valor, 0);
      parcela.vloriginal  := parcela.valor;
      parcela.duplicata   := v_numparcela || '/' || v_totparc;
      parcela.moeda       := 'R';
      parcela.vpago       := 0;         -- em aberto
      parcela.dtpagto     := NULL;
      parcela.dtbaixa     := NULL;
      parcela.codvendedor := nf.codvendedor;
      -- Sem vencimento = a vista: vence na data da emissao
      parcela.dtvenc      := TRUNC(DataDeTexto(pag.dtvenc, nf.dtemissao));

      -- codcob do PDV usado direto (01/02/03/99/PIX cadastrados em MSCOB).
      -- Se algum nao existir, cai no codcob da NF para nao perder o titulo.
      SELECT COUNT(*) INTO v_qtd FROM mscob WHERE codcob = pag.codcob;
      parcela.codcob := CASE WHEN v_qtd > 0 THEN pag.codcob ELSE nf.codcob END;

      INSERT INTO msparcelas VALUES parcela;

      INSERT INTO msnfcob (numtrans, codcob, dtvenc, valor, parcela)
        VALUES (lanc.numtrans, parcela.codcob, parcela.dtvenc,
                parcela.valor, parcela.numparcela);
    END LOOP;
  END IF;

  -- ---- 4.7 vincular o XML da NFC-e ao numtrans da NF -----------------------
  -- O PDV grava msdoceletronico com um numtrans proprio, que nao aponta para
  -- nota nenhuma. Aqui o XML passa a pertencer a NF gerada.
  IF v_chave IS NOT NULL AND LENGTH(v_chave) = 44 THEN
    UPDATE msdoceletronico
       SET numtrans = nf.numtrans
     WHERE chavenfe = v_chave
       AND numtrans <> nf.numtrans;
  END IF;

  -- ---- 4.8 marcar a venda como processada ---------------------------------
  UPDATE msapolo_venda SET numtrans_erp = nf.numtrans
   WHERE numtrans = p_numtrans_pdv;

EXCEPTION
  WHEN e_recusa THEN
    ROLLBACK;
    p_numtrans_erp := NULL;
  WHEN OTHERS THEN
    ROLLBACK;
    p_numtrans_erp := NULL;
    p_retorno := 'ERRO ' || SQLCODE || ': ' || SUBSTR(SQLERRM, 1, 500);

END MSAPOLO_GERAR_NF;
/
SHOW ERRORS PROCEDURE MSAPOLO_GERAR_NF


-- ---------------------------------------------------------------------------
-- 4. Log, varredura das pendentes e job
-- ---------------------------------------------------------------------------
DECLARE
  v_qtd NUMBER;
BEGIN
  SELECT COUNT(*) INTO v_qtd FROM user_tables WHERE table_name = 'MSAPOLO_GERAR_NF_LOG';
  IF v_qtd = 0 THEN
    EXECUTE IMMEDIATE
      'CREATE TABLE msapolo_gerar_nf_log (' ||
      '  dthora       DATE DEFAULT SYSDATE NOT NULL,' ||
      '  numtrans_pdv NUMBER(15),' ||
      '  numtrans_erp NUMBER(15),' ||
      '  retorno      VARCHAR2(4000))';
    EXECUTE IMMEDIATE 'CREATE INDEX msapolo_gerar_nf_log_idx01 ON msapolo_gerar_nf_log (dthora)';
    EXECUTE IMMEDIATE 'CREATE INDEX msapolo_gerar_nf_log_idx02 ON msapolo_gerar_nf_log (numtrans_pdv)';
    DBMS_OUTPUT.PUT_LINE('msapolo_gerar_nf_log criada');
  END IF;
END;
/

-- Um COMMIT por venda: uma venda com problema nao derruba as outras do lote.
CREATE OR REPLACE PROCEDURE MSAPOLO_PROCESSAR_PENDENTES (
  p_processadas OUT NUMBER,
  p_recusadas   OUT NUMBER,
  p_limite      IN  NUMBER DEFAULT 200
) IS
  v_numtrans_erp NUMBER;
  v_retorno      VARCHAR2(4000);
  -- SQLCODE/SQLERRM nao entram direto no INSERT (ORA-00984)
  v_erro         VARCHAR2(4000);
BEGIN
  p_processadas := 0;
  p_recusadas   := 0;

  FOR r IN (
    SELECT numtrans FROM (
      SELECT numtrans
        FROM msapolo_venda
       WHERE numtrans_erp IS NULL
         AND (   (NVL(codoper, 'V') = 'V'
                  AND NVL(TRIM(chavenfe), 'x') <> 'x')   -- venda sem chave espera
              OR codoper = 'O')                          -- orcamento nunca tem chave
       ORDER BY numtrans
    ) WHERE ROWNUM <= p_limite
  ) LOOP
    BEGIN
      MSAPOLO_GERAR_NF(
        p_numtrans_pdv => r.numtrans,
        p_numtrans_erp => v_numtrans_erp,
        p_retorno      => v_retorno
      );

      IF v_numtrans_erp IS NOT NULL THEN
        p_processadas := p_processadas + 1;
      ELSE
        p_recusadas := p_recusadas + 1;
      END IF;

      INSERT INTO msapolo_gerar_nf_log (numtrans_pdv, numtrans_erp, retorno)
        VALUES (r.numtrans, v_numtrans_erp, v_retorno);
      COMMIT;

    EXCEPTION
      WHEN OTHERS THEN
        v_erro := 'ERRO ' || SQLCODE || ': ' || SUBSTR(SQLERRM, 1, 500);
        ROLLBACK;
        p_recusadas := p_recusadas + 1;
        INSERT INTO msapolo_gerar_nf_log (numtrans_pdv, numtrans_erp, retorno)
          VALUES (r.numtrans, NULL, v_erro);
        COMMIT;
    END;
  END LOOP;
END MSAPOLO_PROCESSAR_PENDENTES;
/

SHOW ERRORS PROCEDURE MSAPOLO_PROCESSAR_PENDENTES

-- Job a cada 5 minutos. Se ja existir, so garante que esta ligado.
DECLARE
  v_qtd NUMBER;
BEGIN
  SELECT COUNT(*) INTO v_qtd FROM user_scheduler_jobs WHERE job_name = 'MSAPOLO_JOB_GERAR_NF';
  IF v_qtd = 0 THEN
    DBMS_SCHEDULER.CREATE_JOB(
      job_name        => 'MSAPOLO_JOB_GERAR_NF',
      job_type        => 'PLSQL_BLOCK',
      job_action      => 'DECLARE v_p NUMBER; v_r NUMBER; '
                      || 'BEGIN MSAPOLO_PROCESSAR_PENDENTES(v_p, v_r); END;',
      start_date      => SYSTIMESTAMP,
      repeat_interval => 'FREQ=MINUTELY;INTERVAL=5',
      enabled         => TRUE,
      comments        => 'Gera MSNF/MSMOV/MSLANC das vendas do PDV ApoloWeb'
    );
    DBMS_OUTPUT.PUT_LINE('MSAPOLO_JOB_GERAR_NF criado');
  ELSE
    DBMS_SCHEDULER.ENABLE('MSAPOLO_JOB_GERAR_NF');
    DBMS_OUTPUT.PUT_LINE('MSAPOLO_JOB_GERAR_NF ja existia - habilitado');
  END IF;
END;
/


-- ---------------------------------------------------------------------------
-- 5. Processar agora e conferir
-- ---------------------------------------------------------------------------
DECLARE
  v_p NUMBER;
  v_r NUMBER;
BEGIN
  MSAPOLO_PROCESSAR_PENDENTES(v_p, v_r);
  DBMS_OUTPUT.PUT_LINE('Processadas: ' || v_p || '  Recusadas: ' || v_r);
END;
/

SELECT object_name, object_type, status FROM user_objects
 WHERE object_name IN ('MSAPOLO_GERAR_NF', 'MSAPOLO_PROCESSAR_PENDENTES',
                       'MSAPOLO_NUMERARIO_BI', 'MSAPOLO_NUMERARIO_SEQ');

COL retorno FOR A120
SELECT * FROM (
  SELECT TO_CHAR(dthora, 'dd/mm hh24:mi:ss') dthora, numtrans_pdv, numtrans_erp, retorno
    FROM msapolo_gerar_nf_log ORDER BY dthora DESC
) WHERE ROWNUM <= 40;

-- Orcamentos gerados (MSNF posicao 'O')
SELECT numtrans, codfilial, posicao, numnota, vltotal, obs
  FROM msnf
 WHERE posicao = 'O' AND obs LIKE 'ORCAMENTO PDV caixa%'
 ORDER BY numtrans;

-- Sangria/suprimento: o PDV reenvia sozinho no proximo ciclo de upload.
--   SELECT * FROM msapolo_numerario ORDER BY id;
