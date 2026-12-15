-- ============================================================================
-- FERNANDES (82.39.244.20:7721/ORDOTY) - XML da NFC-e gravado em duplicidade
-- 15/12/2026
--
-- Problema: em 04/11 e 07/11 dois ApoloWeb abertos na mesma maquina mandaram
-- o mesmo XML duas vezes para a MSDOCELETRONICO (mesma chave, mesmo conteudo,
-- NUMTRANS consecutivos). A PK da MSDOCELETRONICO e' so o NUMTRANS, e o passo
-- 4.7 da MSAPOLO_GERAR_NF religa TODAS as linhas da chave ao NUMTRANS da nota:
-- com duas linhas da ORA-00001 (PK_MSDOCELETRONICO), a nota e' desfeita e o job
-- tenta de novo a cada 5 minutos, para sempre. A origem ja foi corrigida no
-- PDV (uInstanciaUnica + TravarVendaNoOracle); nao ha duplicata nova desde 07/11.
--
-- Presas desde entao, sem nota no ERP (msapolo_venda.numtrans):
--   38253 (fil 2, cx 41, cupom 8907)   40677, 40680, 40703, 40709, 40867,
--   40872, 40873 (fil 1, cx 34, cupons 9052-9112)
-- E a venda 38248 virou a nota 81493 ANTES de o XML chegar; o XML (duplicado)
-- ficou solto, e a nota 81493 esta sem XML ligado.
--
-- O que este script faz (9 chaves, todas com as copias IDENTICAS):
--   1. guarda as copias em BKP_MSDOCELETRONICO_DUP (desfazer = reinserir);
--   2. apaga as copias, ficando a linha de menor NUMTRANS de cada chave;
--   3. religa o XML que sobrou da chave da nota 81493 a ela.
-- Na rodada seguinte do MSAPOLO_JOB_GERAR_NF as 8 vendas viram nota (MSNF,
-- MSMOV, baixa de MSEST e MSLANC em aberto, como toda venda do PDV).
--
-- Rodar como script (sqlplus @arquivo, ou Alt+X no DBeaver). Sem DEFINE/&.
-- DESFAZER (antes de o job gerar as notas):
--   INSERT INTO msdoceletronico SELECT * FROM bkp_msdoceletronico_dup;
--   UPDATE msdoceletronico SET numtrans = 81496 WHERE numtrans = 81493;
-- ============================================================================

-- 1. Copias: mesma chave, tipo P, mesmo conteudo de uma linha de NUMTRANS menor
CREATE TABLE bkp_msdoceletronico_dup AS
SELECT d.*
  FROM msdoceletronico d
 WHERE d.tipo = 'P'
   AND d.chavenfe IS NOT NULL
   AND NOT EXISTS (SELECT 1 FROM msnf n WHERE n.numtrans = d.numtrans)
   AND EXISTS (SELECT 1
                 FROM msdoceletronico k
                WHERE k.chavenfe = d.chavenfe
                  AND k.tipo = 'P'
                  AND k.numtrans < d.numtrans
                  AND DBMS_LOB.COMPARE(k.xml_nfe, d.xml_nfe) = 0);

-- Esperado: 9 linhas (81497, 81499, 88102, 88104, 88172, 88174, 88547, 88549, 88551)
SELECT numtrans, chavenfe, data FROM bkp_msdoceletronico_dup ORDER BY numtrans;

-- 2. Apaga as copias
DELETE FROM msdoceletronico
 WHERE numtrans IN (SELECT numtrans FROM bkp_msdoceletronico_dup);

-- 3. XML que sobrou de chave cuja nota ja existe e esta sem XML (a 81493):
--    vai para o NUMTRANS da nota. So quando a chave tem UMA nota e UM XML.
UPDATE msdoceletronico d
   SET d.numtrans = (SELECT n.numtrans FROM msnf n
                      WHERE n.chavenfe IN (d.chavenfe, 'NFe' || d.chavenfe))
 WHERE d.tipo = 'P'
   AND d.chavenfe IN (SELECT chavenfe FROM bkp_msdoceletronico_dup)
   AND NOT EXISTS (SELECT 1 FROM msnf x WHERE x.numtrans = d.numtrans)
   AND 1 = (SELECT COUNT(*) FROM msnf n
             WHERE n.chavenfe IN (d.chavenfe, 'NFe' || d.chavenfe))
   AND 1 = (SELECT COUNT(*) FROM msdoceletronico k
             WHERE k.chavenfe = d.chavenfe AND k.tipo = 'P')
   AND NOT EXISTS (SELECT 1 FROM msdoceletronico o, msnf n
                    WHERE n.chavenfe IN (d.chavenfe, 'NFe' || d.chavenfe)
                      AND o.numtrans = n.numtrans);

COMMIT;

-- Conferencia: nenhuma chave com mais de um XML tipo P
SELECT chavenfe, COUNT(*) FROM msdoceletronico
 WHERE tipo = 'P' AND chavenfe IS NOT NULL
 GROUP BY chavenfe HAVING COUNT(*) > 1;

-- A nota 81493 com o XML ligado (esperado: 1)
SELECT COUNT(*) FROM msdoceletronico WHERE numtrans = 81493;

-- Depois da proxima rodada do job (5 min): as 8 vendas com nota
-- SELECT numtrans, numtrans_erp FROM msapolo_venda
--  WHERE numtrans IN (38253, 40677, 40680, 40703, 40709, 40867, 40872, 40873);
