-- =====================================================================
-- Diagnostico: carga de produtos do PDV parada em
--   "produtos (full, filial NN): SELECT enviado ao Oracle"
--
-- Rodar no SQL*Plus conectado no MESMO usuario do apoloweb.ini do caixa.
-- Trocar '14' pela filial do caixa (CODFILIAL no log/estado_caixa).
-- 21/10/2026 - Real Loucas (SERVREAL:1521:GOLD), rede local, conexao em
-- 12 ms e mesmo assim o SELECT nao volta: o tempo esta no Oracle.
-- =====================================================================
set lines 220 pages 200 long 100000 timing on

-- 1) msapolo_produtos e view? Desde 14/08/2026 a regra pesada (estoque da
--    msest, defaults) saiu da view e foi para a gerartabelatemporaria_apolo.
--    Base com a view antiga calcula tudo por linha a cada carga do PDV.
select object_name, object_type, status, last_ddl_time
  from user_objects
 where object_name in ('MSAPOLO_PRODUTOS', 'MSAPOLO_PRODUTO_TEMP',
                       'GERARTABELATEMPORARIA_APOLO');

select text from user_views where view_name = 'MSAPOLO_PRODUTOS';

-- 2) Volume da carga por filial (a view deveria ser so um SELECT disto)
select codfilial, count(*) qtd, max(versaoreg) ultima_carga
  from msapolo_produto_temp
 group by codfilial
 order by 1;

-- 3) Indices e estatisticas da tabela da carga (sem indice em codfilial e
--    com estatistica velha o WHERE codfilial vira full scan)
select index_name, column_name, column_position
  from user_ind_columns
 where table_name = 'MSAPOLO_PRODUTO_TEMP'
 order by index_name, column_position;

select table_name, num_rows, last_analyzed
  from user_tables
 where table_name = 'MSAPOLO_PRODUTO_TEMP';

-- 4) Plano da consulta EXATA do PDV
explain plan for
SELECT p.codprod, p.codbarra, p.descricao, p.unidade, p.embalagem,
       p.ncm, p.extipi, p.cest, p.prod_origem, p.ean_valido,
       p.permite_dig_preco, p.permite_dig_desc, p.permite_dig_qtde, p.permite_dig_codigo,
       p.pesoobrigatorio, p.pesovariavel, p.id, p.perdesconto, p.peracrescimo,
       p.pcusto, p.qtdisponivel, p.pvenda, p.pvendaatac, p.poferta, p.dtfimoferta,
       p.qtminiatac, p.maxperdesc, p.codecf, p.versaoreg, p.codtrib,
       p.impleitransparencia, p.aliqicms, p.icms_cst, p.cfop, p.csosn, p.icms_percbasered,
       p.pis_cst, p.pis_ppis, p.pis_qbcprod, p.pis_valiqprod,
       p.pisst_ppis, p.pisst_qbcprod, p.pisst_valiqprod,
       p.cofins_cst, p.cofins_pcofins, p.cofins_qbcprod, p.cofins_valiqprod,
       p.cofinsst_pcofins, p.cofinsst_qbcprod, p.cofinsst_valiqprod, p.codfilial,
       p.qtunit
  FROM msapolo_produtos p
 WHERE p.codfilial = '14'
 ORDER BY DECODE(p.ean_valido, 'S', 1, 0), p.id;

select * from table(dbms_xplan.display);

-- 5) Tempo real da consulta do PDV, buscando todas as linhas sem imprimir.
--    (count(*) por fora NAO serve: o otimizador descarta as colunas
--    calculadas da view e o tempo sai falso.)
set autotrace traceonly statistics
SELECT p.codprod, p.codbarra, p.descricao, p.unidade, p.embalagem,
       p.ncm, p.extipi, p.cest, p.prod_origem, p.ean_valido,
       p.permite_dig_preco, p.permite_dig_desc, p.permite_dig_qtde, p.permite_dig_codigo,
       p.pesoobrigatorio, p.pesovariavel, p.id, p.perdesconto, p.peracrescimo,
       p.pcusto, p.qtdisponivel, p.pvenda, p.pvendaatac, p.poferta, p.dtfimoferta,
       p.qtminiatac, p.maxperdesc, p.codecf, p.versaoreg, p.codtrib,
       p.impleitransparencia, p.aliqicms, p.icms_cst, p.cfop, p.csosn, p.icms_percbasered,
       p.pis_cst, p.pis_ppis, p.pis_qbcprod, p.pis_valiqprod,
       p.pisst_ppis, p.pisst_qbcprod, p.pisst_valiqprod,
       p.cofins_cst, p.cofins_pcofins, p.cofins_qbcprod, p.cofins_valiqprod,
       p.cofinsst_pcofins, p.cofinsst_qbcprod, p.cofinsst_valiqprod, p.codfilial,
       p.qtunit
  FROM msapolo_produtos p
 WHERE p.codfilial = '14'
 ORDER BY DECODE(p.ean_valido, 'S', 1, 0), p.id;
set autotrace off

-- 6) COM O PDV TRAVADO na carga: o que a sessao do ApoloWeb esta esperando
--    (precisa de select em v$session/v$sql; rodar como SYSTEM se der erro)
select s.sid, s.serial#, s.username, s.program, s.status,
       s.event, s.seconds_in_wait, s.sql_id,
       substr(q.sql_text, 1, 120) sql_text
  from v$session s
  left join v$sql q on q.sql_id = s.sql_id and q.child_number = s.sql_child_number
 where upper(s.program) like '%APOLOWEB%'
 order by s.sid;

-- =====================================================================
-- Leitura do resultado:
--   * (1) view com subselect em msest/msprecos/funcoes por linha
--         -> trocar pela view simples sobre msapolo_produto_temp e usar a
--            gerartabelatemporaria_apolo atual (docs/gerartabelatemporaria_apolo.sql)
--   * (3) sem indice em codfilial / last_analyzed antigo:
--         create index msapolo_produto_temp_fil on msapolo_produto_temp (codfilial);
--         exec dbms_stats.gather_table_stats(user, 'MSAPOLO_PRODUTO_TEMP');
--   * (6) sql_id mostra qual SQL esta rodando de fato e o event o que ele
--         espera ("db file scattered read" = full scan em disco; "CPU" sem
--         event de I/O = funcao/subselect por linha na view).
--         SELECT no Oracle nao espera lock de outra sessao.
-- =====================================================================
