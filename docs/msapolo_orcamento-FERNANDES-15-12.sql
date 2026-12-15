-- ============================================================================
-- FERNANDES (82.39.244.20:7721/ORDOTY) - ORCAMENTO DO PDV, 15/12/2026
--
-- Problema: orcamento salvo no caixa (aba F7, codoper 'O') sobe para a
-- MSAPOLO_VENDA mas nunca vira pedido no ERP. A MSAPOLO_PROCESSAR_PENDENTES
-- instalada (16/10) so pega codoper 'V' com chave de NFC-e, e a
-- MSAPOLO_GERAR_NF instalada (10/12) nao conhece orcamento (sempre POSICAO 'F',
-- baixa MSEST e gera financeiro). Ex.: cupom 11183 do caixa 33 (numtrans 72225).
--
-- Base: o fonte INSTALADO em 15/12 (= msapolo_gerar_nf-FERNANDES-10-12.sql,
-- QT em embalagens/QTUNIT). So entra o tratamento de orcamento, o mesmo da
-- CABUL (msapolo_gerar_nf-CABUL.sql, 04/12):
--   MSNF POSICAO 'O', sem chave, numnota 0, serie/especie do msseriedoc da
--   filial (MSNF.ESPECIE e' NOT NULL aqui), obs 'ORCAMENTO ...',
--   itens na MSMOV, SEM baixa de MSEST e SEM financeiro (MSLANC/MSPARCELAS/
--   MSNFCOB). O pedido fica em orcamento no ERP e pode ser retomado no PDV (F7).
-- E a varredura do job passa a aceitar codoper 'O' (encerrado no caixa).
-- Venda 'V' continua exatamente como estava.
--
-- INSTALAR: rodar o arquivo inteiro como script (sqlplus @arquivo, ou Alt+X no
-- DBeaver). So DDL: nao muda dado. Na proxima rodada o MSAPOLO_JOB_GERAR_NF
-- gera os orcamentos parados (em 15/12: 1 do caixa 33 e 3 do caixa 35).
-- DESFAZER: msapolo_orcamento-FERNANDES-antes-15-12.sql
-- ============================================================================
CREATE OR REPLACE PROCEDURE MSAPOLO_GERAR_NF (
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
  v_qtunit      NUMBER;   -- unidades por embalagem (msapolo_venda_item.qtunit)
  v_qtun        NUMBER;   -- unidades de estoque do item = qt x qtunit
  v_orcamento   BOOLEAN := FALSE;   -- codoper 'O': orcamento do PDV (aba F7)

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
  nf.numprotocolo_envio := venda.protocolo_nfe;

  -- Numeracao: a da NFC-e autorizada. Sem chave (contingencia nao transmitida)
  -- cai no msseriedoc e numnota 0, como a 3185 faz para pedido.
  -- Orcamento nao e' documento fiscal: sem chave e numnota 0. Serie/especie
  -- como a 3185 grava o pedido em orcamento (msseriedoc da filial; MSNF.ESPECIE
  -- e' NOT NULL na FERNANDES - especie nula daria ORA-01400).
  IF v_orcamento THEN
    v_chave    := NULL;
    nf.posicao := 'O';
    nf.numnota := 0;
    nf.numprotocolo_envio := NULL;
    BEGIN
      SELECT serie, modelo INTO nf.serie, nf.especie
        FROM msseriedoc
       WHERE codfilial = nf.codfilial AND coddoc = tipodoc.coddoc;
    EXCEPTION WHEN NO_DATA_FOUND OR TOO_MANY_ROWS THEN
      nf.serie   := NULL;
      nf.especie := '55';
    END;
    nf.especie := NVL(nf.especie, '55');
  ELSE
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

  MSAPOLO_GRAVAR_NF(p_numtrans_pdv, nf);   -- pedido do ERP: vira esta nota
  p_numtrans_erp := nf.numtrans;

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

    -- QT = o que o cupom vendeu (embalagens: o qCom do XML). As unidades da
    -- embalagem vao em QTUNIT, como no faturamento do ERP (uPedido): preco,
    -- total e imposto usam QT; estoque e peso usam QT x QTUNIT. Ate 10/12/2026
    -- a QT era gravada ja multiplicada (5 FD a 8,39 = 8,39) e a QTUNIT, vazia.
    mov.qt           := NVL(reg.qt, 0);
    v_qtunit         := NVL(NULLIF(reg.qtunit, 0), 1);
    v_qtun           := mov.qt * v_qtunit;
    mov.qtunit       := v_qtunit;   -- 1 no item sem embalagem, como a 3185 grava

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

    mov.peso_bruto   := ROUND(v_qtun * NVL(produto.pesobruto, 0), 2);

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

    -- a baixa continua em unidades (qt x qtunit), como sempre foi.
    -- Orcamento nao vendeu nada: nao baixa estoque
    IF NOT v_orcamento THEN
      UPDATE MSEST SET QTESTGER = nvl(QTESTGER,0) - nvl(v_qtun,0), QTEST = nvl(QTEST,0) - nvl(v_qtun,0)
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

  -- Orcamento nao gera financeiro (nao ha o que receber ainda)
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

CREATE OR REPLACE PROCEDURE MSAPOLO_PROCESSAR_PENDENTES (
  p_processadas OUT NUMBER,
  p_recusadas   OUT NUMBER,
  p_limite      IN  NUMBER DEFAULT 200
) IS
  v_numtrans_erp NUMBER;
  v_retorno      VARCHAR2(4000);
  /* SQLCODE e SQLERRM nao podem aparecer dentro de um comando SQL: dentro do */
  /* INSERT o Oracle recusa com ORA-00984 ("coluna nao permitida aqui"). Tem */
  /* que passar por variavel antes. */
  v_erro         VARCHAR2(4000);
BEGIN
  p_processadas := 0;
  p_recusadas   := 0;

  FOR r IN (
    /* ROWNUM em cima de uma subconsulta ordenada (e nao FETCH FIRST) para */
    /* funcionar tambem em Oracle anterior ao 12c */
    SELECT numtrans FROM (
      SELECT numtrans
        FROM msapolo_venda
       WHERE numtrans_erp IS NULL
         AND (   (NVL(codoper, 'V') = 'V'
                  AND NVL(TRIM(chavenfe), 'x') <> 'x')   /* guarda: sem chave nao entra */
              /* Orcamento do PDV (aba F7, 15/12/2026): nunca tem chave e vira */
              /* MSNF POSICAO 'O'. So depois de encerrado no caixa.        */
              OR (codoper = 'O' AND TRIM(dthrfimvenda) IS NOT NULL))
         /*and valorvenda>0 */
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
