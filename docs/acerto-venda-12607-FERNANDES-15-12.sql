-- ============================================================================
-- FERNANDES (82.39.244.20:7721/ORDOTY) - venda 12607 sem itens, 15/12/2026
--
-- Problema: a venda 12607 (filial 2, caixa 41, cupom 2711, 25/09/2026, PDV 1.0.0)
-- subiu so o cabecalho para a MSAPOLO_VENDA (qtdeitens 3, R$ 17,43, troco
-- R$ 2,57), sem MSAPOLO_VENDA_ITEM nem MSAPOLO_VENDA_PAGTO. A MSAPOLO_GERAR_NF
-- recusa ("Venda sem itens validos") a cada rodada do job desde entao.
--
-- A NFC-e foi autorizada (chave 29260910341001000234650210000024901832597683,
-- XML na MSDOCELETRONICO numtrans 26118). Os itens e o pagamento abaixo sao os
-- desse XML, no formato que o PDV grava (vendas vizinhas do caixa 41):
--   1  3024  PACOCA MENDOQUITA 375G POTE C/25   1 x 10,29  ICMS 00 20,5%  vBC 10,29 vICMS 2,11
--   2  2480  AMENDOIM JAPONES 200G AMENDUPA     1 x  4,89  ICMS 00 20,5%  vBC  4,89 vICMS 1,00
--   3    10  DOCES DIVERSOS                     9 x  0,25  ICMS 00 20,5%  vBC  2,25 vICMS 0,46
--   pagamento: dinheiro (tPag 01, codcob D) R$ 20,00, troco R$ 2,57 (ja no cabecalho)
--
-- Na rodada seguinte do MSAPOLO_JOB_GERAR_NF a venda vira nota (MSNF, MSMOV,
-- baixa de MSEST, MSLANC em aberto) e o XML 26118 e' ligado a ela.
--
-- Rodar como script (sqlplus @arquivo, ou Alt+X no DBeaver). Sem DEFINE/&.
-- DESFAZER (antes de o job gerar a nota):
--   DELETE FROM msapolo_venda_item  WHERE numtrans = 12607;
--   DELETE FROM msapolo_venda_pagto WHERE numtrans = 12607;
-- ============================================================================

DECLARE
  v_qtd NUMBER;
BEGIN
  -- So sobre a venda como ela esta hoje: sem itens, sem pagamento, sem nota
  SELECT COUNT(*) INTO v_qtd FROM msapolo_venda
   WHERE numtrans = 12607 AND numtrans_erp IS NULL AND valorvenda = 17.43;
  IF v_qtd <> 1 THEN
    RAISE_APPLICATION_ERROR(-20001, 'Venda 12607 nao esta como esperado (ja tem nota ou valor mudou)');
  END IF;
  SELECT COUNT(*) INTO v_qtd FROM msapolo_venda_item WHERE numtrans = 12607;
  IF v_qtd > 0 THEN
    RAISE_APPLICATION_ERROR(-20002, 'Venda 12607 ja tem itens');
  END IF;
  SELECT COUNT(*) INTO v_qtd FROM msapolo_venda_pagto WHERE numtrans = 12607;
  IF v_qtd > 0 THEN
    RAISE_APPLICATION_ERROR(-20003, 'Venda 12607 ja tem pagamento');
  END IF;

  INSERT INTO msapolo_venda_item (numtrans, numseqitem, codprod, codbarra, descricao,
    unidade, qt, punit, vlprod, vldesconto, ncm, cfop, cest, icms_cst, csosn, aliqicms,
    pis_cst, cofins_cst, aliqpis, aliqcofins, codvendedor, dtcancel, obscancel,
    emoferta, ptabela, prod_origem, qtunit, vbc_nfe, vicms_nfe)
  VALUES (12607, 1, 3024, '7898956846758', 'PACOCA MENDOQUITA 375G POTE C/25',
    'UN', 1, 10.29, 10.29, 0, '20081100', '5102', '1703301', '00', '102', 20.5,
    NULL, NULL, 0, 0, 9, NULL, NULL, 'N', 10.29, '0', 1, 10.29, 2.11);

  INSERT INTO msapolo_venda_item (numtrans, numseqitem, codprod, codbarra, descricao,
    unidade, qt, punit, vlprod, vldesconto, ncm, cfop, cest, icms_cst, csosn, aliqicms,
    pis_cst, cofins_cst, aliqpis, aliqcofins, codvendedor, dtcancel, obscancel,
    emoferta, ptabela, prod_origem, qtunit, vbc_nfe, vicms_nfe)
  VALUES (12607, 2, 2480, '7897115102940', 'AMENDOIM JAPONES 200G AMENDUPA',
    'UN', 1, 4.89, 4.89, 0, '20081100', '5102', '1703301', '00', '102', 20.5,
    NULL, NULL, 0, 0, 9, NULL, NULL, 'N', 4.89, '0', 1, 4.89, 1.00);

  INSERT INTO msapolo_venda_item (numtrans, numseqitem, codprod, codbarra, descricao,
    unidade, qt, punit, vlprod, vldesconto, ncm, cfop, cest, icms_cst, csosn, aliqicms,
    pis_cst, cofins_cst, aliqpis, aliqcofins, codvendedor, dtcancel, obscancel,
    emoferta, ptabela, prod_origem, qtunit, vbc_nfe, vicms_nfe)
  VALUES (12607, 3, 10, '10', 'DOCES DIVERSOS',
    'UN', 9, 0.25, 2.25, 0, '17049020', '5102', '2806200', '00', '102', 20.5,
    NULL, NULL, 0, 0, 9, NULL, NULL, 'N', 0.25, '0', 1, 2.25, 0.46);

  -- Dinheiro: o PDV grava o valor entregue; o troco fica no cabecalho
  INSERT INTO msapolo_venda_pagto (numtrans, codcob, valor, numbanco,
    codtipotransacao, codmodotransacao, codbandeira, codrede,
    numparcela, qtdeparcela, codplpag)
  VALUES (12607, 'D', 20, 0, 0, 0, 0, 0, 0, 0, 0);

  COMMIT;
END;
/

-- Conferencia: 3 itens somando 17,43 e 1 pagamento de 20,00
SELECT COUNT(*) itens, SUM(vlprod) total FROM msapolo_venda_item WHERE numtrans = 12607;
SELECT codcob, valor FROM msapolo_venda_pagto WHERE numtrans = 12607;
