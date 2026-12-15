-- ============================================================================
-- REALLOUCAS - por que o ORCAMENTO 63 do CAIXA 11 (27/10/2026 09:45) nao
-- aparece no ERP.  SO LEITURA: nenhum INSERT/UPDATE/DELETE.
--
-- COMO RODAR:
--   sqlplus REALLOUCAS@SERVREAL:1521/GOLD @diagnostico-orcamento-caixa11.sql
--   (fora da loja: @gruporeal.ddns.com.br:1521/GOLD)
--   No DBeaver: Executar script (Alt+X).
--
-- O caminho do orcamento tem DOIS trechos; cada bloco abaixo diz em qual
-- deles ele parou:
--   PDV -> msapolo_venda (codoper 'O')   ... blocos 1 e 2
--   msapolo_venda -> MSNF (POSICAO 'O')  ... blocos 3 a 7
-- ============================================================================

SET LINESIZE 250
SET PAGESIZE 200
SET SERVEROUTPUT ON
COLUMN descnomecliente FORMAT A28
COLUMN retorno         FORMAT A80
COLUMN descricao       FORMAT A32
COLUMN texto           FORMAT A90

PROMPT
PROMPT === 1. O orcamento chegou na msapolo_venda? (caixa 11, desde 26/10) ====
SELECT numtrans, codfilial, numcaixa, numcupom, codoper,
       TO_CHAR(datamovto, 'DD/MM/YYYY')              datamovto,
       TO_CHAR(dthrfimvenda, 'DD/MM/YYYY HH24:MI')   fim,
       qtdeitens, valorvenda, valordesc,
       numtrans_erp,
       descnomecliente
  FROM msapolo_venda
 WHERE numcaixa = 11
   AND datamovto >= TO_DATE('26/10/2026', 'DD/MM/YYYY')
 ORDER BY numtrans;
-- Linha com codoper='O', numcupom=63, valorvenda 1650 ausente
--    => parou no PDV (ver sync-20261027.log da maquina do caixa 11:
--       linhas "ORCAMENTO cupom=" e "UPLOAD venda cupom=").
-- Linha presente com numtrans_erp NULL => parou na geracao da MSNF (blocos 3+).

PROMPT
PROMPT === 2. Itens desse orcamento ===========================================
SELECT i.numtrans, i.numseqitem, i.codprod, i.descricao, i.qt, i.punit, i.vlprod,
       CASE WHEN p.codprod IS NULL THEN '*** NAO EXISTE EM MSPRODUTO ***' END texto
  FROM msapolo_venda_item i
  JOIN msapolo_venda      v ON v.numtrans = i.numtrans
  LEFT JOIN msproduto     p ON p.codprod  = i.codprod
 WHERE v.numcaixa = 11
   AND v.codoper  = 'O'
   AND v.datamovto >= TO_DATE('26/10/2026', 'DD/MM/YYYY')
 ORDER BY i.numtrans, i.numseqitem;
-- Produto sem cadastro na msproduto derruba o orcamento INTEIRO
-- (MSAPOLO_GERAR_NF: 'Produto X (cupom Y) nao existe em msproduto').

PROMPT
PROMPT === 3. O que a MSAPOLO_GERAR_NF respondeu (log) ========================
SELECT TO_CHAR(l.dthora, 'DD/MM/YYYY HH24:MI:SS') dthora,
       l.numtrans_pdv, l.numtrans_erp, l.retorno
  FROM msapolo_gerar_nf_log l
 WHERE l.dthora >= TO_DATE('26/10/2026', 'DD/MM/YYYY')
 ORDER BY l.dthora DESC;
-- Esta e' a resposta direta do "por que": o campo RETORNO traz o motivo da
-- recusa. Tabela inexistente (ORA-00942) = o script de 23/10 nao foi aplicado.

PROMPT
PROMPT === 4. A procedure no banco ja conhece orcamento? =====================
SELECT COUNT(*) linhas_com_v_orcamento
  FROM user_source
 WHERE name = 'MSAPOLO_GERAR_NF'
   AND UPPER(text) LIKE '%V_ORCAMENTO%';
-- 0 = a procedure instalada e' a anterior ao orcamento: trata codoper 'O'
--     como venda faturada (baixa estoque, procura serie) e recusa.
--     Correcao: rodar docs/atualizacao-REALLOUCAS-23-10.sql.

SELECT object_name, object_type, status,
       TO_CHAR(last_ddl_time, 'DD/MM/YYYY HH24:MI') last_ddl
  FROM user_objects
 WHERE object_name IN ('MSAPOLO_GERAR_NF', 'MSAPOLO_PROCESSAR_PENDENTES',
                       'MSAPOLO_NUMERARIO_BI', 'MSAPOLO_GERAR_NF_LOG')
 ORDER BY object_name;
-- STATUS = INVALID tambem impede a geracao.

PROMPT
PROMPT === 5. O job de 5 em 5 minutos esta rodando? ==========================
SELECT job_name, enabled, state, failure_count,
       TO_CHAR(last_start_date, 'DD/MM/YYYY HH24:MI:SS') ultima_execucao,
       TO_CHAR(next_run_date,  'DD/MM/YYYY HH24:MI:SS')  proxima
  FROM user_scheduler_jobs
 WHERE job_name = 'MSAPOLO_JOB_GERAR_NF';
-- Sem linha = job nao criado; ENABLED=FALSE ou ultima_execucao velha = parado.

PROMPT
PROMPT === 6. Serie do caixa 11 (o orcamento exige serie_nfce) ===============
SELECT codfilial, numcaixa, serie_nfce, numseriehd
  FROM msapolo_caixa
 ORDER BY codfilial, numcaixa;
-- serie_nfce NULL no caixa 11 => recusa
--   'Orcamento: caixa 11 da filial 14 sem serie_nfce em msapolo_caixa'.

PROMPT
PROMPT === 7. MSNF de orcamento ja geradas ====================================
SELECT n.numtrans, n.codfilial, n.posicao, n.serie, n.numnota, n.codcli,
       TO_CHAR(n.dtemissao, 'DD/MM/YYYY') dtemissao, n.vltotal, n.obs
  FROM msnf n
 WHERE n.posicao = 'O'
   AND n.dtemissao >= TO_DATE('26/10/2026', 'DD/MM/YYYY')
 ORDER BY n.numtrans;

PROMPT
PROMPT === 8. Fila: vendas/orcamentos do PDV ainda sem MSNF ==================
SELECT numtrans, codfilial, numcaixa, numcupom, codoper, valorvenda,
       TO_CHAR(datamovto, 'DD/MM/YYYY') datamovto,
       CASE WHEN NVL(TRIM(chavenfe), 'x') = 'x' THEN 'sem chave'
            ELSE 'com chave' END chave
  FROM msapolo_venda
 WHERE numtrans_erp IS NULL
 ORDER BY numtrans;

PROMPT
PROMPT === fim do diagnostico ================================================
