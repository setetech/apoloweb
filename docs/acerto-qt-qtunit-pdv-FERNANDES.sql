-- ============================================================================
-- Acerto de QT / QTUNIT nas linhas da MSMOV geradas pelo PDV (MSAPOLO_GERAR_NF)
-- FERNANDES (82.39.244.20:7721/ORDOTY) - 10/12/2026 - para rodar no DBeaver
--
-- O QUE ACERTA
--   Item vendido por embalagem no PDV (msapolo_venda_item.qtunit > 1). A NFC-e
--   sai com qCom = embalagens (1 FD) e a MSMOV tem que ficar como a 3185 grava:
--     QT = embalagens, QTNF = QT, QTUNIT = unidades por embalagem.
--   Hoje ha dois padroes na base, os dois com QTUNIT vazia:
--     A  QT em unidades (5), QTNF = 5        -> o job ate 10/12/2026
--     B  QT em embalagens (1), QTNF = 5      -> linhas acertadas em 23/11/2026
--   A classe A e a "Quantidade diferente" da ROT7006. A classe B ja bate com o
--   XML, mas sem QTUNIT o cancelamento e a devolucao devolvem QT x 1.
--
-- O QUE MUDA EM CADA LINHA
--   QT, QTNF, QTUNIT; BASEICMS e VLICMS (unitarios: total / QT nova);
--   VLDESCITEM (VLDESCONTO / QT nova). PUNIT, VLPROD, VBC_NFE, VICMS_NFE,
--   VLDESCONTO e o ESTOQUE (MSEST) NAO mudam: QT x QTUNIT continua igual ao
--   que foi baixado.
--
-- ORDEM
--   1. Instale antes o job novo (msapolo_gerar_nf-FERNANDES-10-12.sql), senao
--      as vendas seguintes voltam a nascer na classe A.
--   2. Passo 1 (previa), Passo 2 (backup), Passo 3 (acerto), Passo 4 (conferir),
--      COMMIT. O Passo 5 desfaz.
--   Casamento venda x MSMOV: o job numera MSMOV.ITEM na ordem do NUMSEQITEM dos
--   itens nao cancelados; a linha so entra se o produto for o mesmo.
--   Periodo: DTSAIDA a partir de 01/08/2026 (troque a data nos Passos 1 e 2).
-- ============================================================================


-- ---------------------------------------------------------------------------
-- PASSO 1 - PREVIA (so leitura): quantas linhas por filial, mes e classe
-- ---------------------------------------------------------------------------
with it as (
  select v.numtrans_erp, i.codprod, i.qt, i.qtunit,
         row_number() over (partition by i.numtrans order by i.numseqitem) item
  from msapolo_venda v
  join msapolo_venda_item i on i.numtrans = v.numtrans
  where v.numtrans_erp is not null
    and i.dtcancel is null)
select n.codfilial, to_char(n.dtsaida, 'yyyy-mm') mes,
       case when abs(m.qt - it.qt * it.qtunit) < 0.0001 then 'A' else 'B' end classe,
       count(*) linhas, count(distinct n.numtrans) notas
from msnf n
join msmov m on m.numtrans = n.numtrans
join it on it.numtrans_erp = n.numtrans and it.item = m.item and it.codprod = m.codprod
where n.codrotinalanc = 8002
  and n.dtsaida >= date '2026-08-01'
  and it.qtunit > 1
  and it.qt <> 0
  and m.qtunit is null
  and (abs(m.qt - it.qt * it.qtunit) < 0.0001
       or (abs(m.qt - it.qt) < 0.0001 and abs(nvl(m.qtnf, 0) - it.qt * it.qtunit) < 0.0001))
group by n.codfilial, to_char(n.dtsaida, 'yyyy-mm'),
       case when abs(m.qt - it.qt * it.qtunit) < 0.0001 then 'A' else 'B' end
order by 1, 2, 3;


-- ---------------------------------------------------------------------------
-- PASSO 2 - BACKUP: as linhas que vao mudar, com o valor de antes e o novo
--   (DDL: confirma sozinho. Se a tabela ja existir de uma rodada anterior,
--    renomeie-a antes: alter table BKP_MSMOV_QTUNIT_PDV rename to ...)
-- ---------------------------------------------------------------------------
create table BKP_MSMOV_QTUNIT_PDV as
with it as (
  select v.numtrans_erp, i.codprod, i.qt, i.qtunit,
         row_number() over (partition by i.numtrans order by i.numseqitem) item
  from msapolo_venda v
  join msapolo_venda_item i on i.numtrans = v.numtrans
  where v.numtrans_erp is not null
    and i.dtcancel is null)
select m.id, m.numtrans, n.codfilial, n.dtsaida, m.item, m.codprod,
       case when abs(m.qt - it.qt * it.qtunit) < 0.0001 then 'A' else 'B' end classe,
       m.qt, m.qtnf, m.qtunit, m.baseicms, m.vlicms, m.vldescitem,
       it.qt     qt_novo,
       it.qtunit qtunit_novo,
       case when m.vbc_nfe is not null then m.vbc_nfe / it.qt
            else m.baseicms * m.qt / it.qt end baseicms_novo,
       case when m.vicms_nfe is not null then m.vicms_nfe / it.qt
            else m.vlicms * m.qt / it.qt end vlicms_novo,
       round(nvl(m.vldesconto, 0) / it.qt, 4) vldescitem_novo,
       sysdate dt_bkp,
       cast(null as date) dt_acerto
from msnf n
join msmov m on m.numtrans = n.numtrans
join it on it.numtrans_erp = n.numtrans and it.item = m.item and it.codprod = m.codprod
where n.codrotinalanc = 8002
  and n.dtsaida >= date '2026-08-01'
  and it.qtunit > 1
  and it.qt <> 0
  and m.qtunit is null
  and (abs(m.qt - it.qt * it.qtunit) < 0.0001
       or (abs(m.qt - it.qt) < 0.0001 and abs(nvl(m.qtnf, 0) - it.qt * it.qtunit) < 0.0001));


-- ---------------------------------------------------------------------------
-- PASSO 3 - ACERTO (nao confirma: confira no Passo 4 e de o COMMIT)
--   c_classes: 'AB' as duas; 'A' so a quantidade em unidades; 'B' so a QTUNIT
--   das linhas de 23/11. A linha so muda se ainda estiver como no backup.
-- ---------------------------------------------------------------------------
declare
  c_classes constant varchar2(2) := 'AB';
  v_ok      number := 0;
  v_fora    number := 0;
begin
  for r in (select * from BKP_MSMOV_QTUNIT_PDV
            where dt_acerto is null
              and instr(c_classes, classe) > 0
            order by id) loop
    update msmov m
       set m.qt         = r.qt_novo,
           m.qtnf       = r.qt_novo,
           m.qtunit     = r.qtunit_novo,
           m.baseicms   = r.baseicms_novo,
           m.vlicms     = r.vlicms_novo,
           m.vldescitem = r.vldescitem_novo
     where m.id = r.id
       and m.qt = r.qt
       and m.qtunit is null
       and nvl(m.qtnf, -1) = nvl(r.qtnf, -1);
    if sql%rowcount = 1 then
      update BKP_MSMOV_QTUNIT_PDV set dt_acerto = sysdate where id = r.id;
      v_ok := v_ok + 1;
    else
      v_fora := v_fora + 1;
    end if;
  end loop;
  dbms_output.put_line('Linhas acertadas: ' || v_ok);
  dbms_output.put_line('Linhas que mudaram depois do backup (nao tocadas): ' || v_fora);
end;
/


-- ---------------------------------------------------------------------------
-- PASSO 4 - CONFERENCIA (antes do COMMIT)
--   4a. unidades de estoque antes x depois: as duas somas tem que ser iguais
--   4b. valor: QT x PUNIT tem que fechar com o VLPROD (linhas_sem_fechar = 0
--       ou so as que ja tinham PUNIT/VLPROD diferentes antes)
-- ---------------------------------------------------------------------------
select b.classe, count(*) linhas,
       sum(case when b.classe = 'A' then b.qt else nvl(b.qtnf, b.qt) end) unidades_antes,
       sum(m.qt * nvl(m.qtunit, 1)) unidades_depois
from BKP_MSMOV_QTUNIT_PDV b
join msmov m on m.id = b.id
where b.dt_acerto is not null
group by b.classe
order by 1;

select b.classe, count(*) linhas,
       sum(case when abs(m.qt * m.punit - m.vlprod) > 0.05 then 1 else 0 end) linhas_sem_fechar
from BKP_MSMOV_QTUNIT_PDV b
join msmov m on m.id = b.id
where b.dt_acerto is not null
group by b.classe
order by 1;

-- commit;


-- ---------------------------------------------------------------------------
-- PASSO 5 - DESFAZER (so se precisar): volta as linhas acertadas ao backup
-- ---------------------------------------------------------------------------
-- declare
--   v_ok number := 0;
-- begin
--   for r in (select * from BKP_MSMOV_QTUNIT_PDV where dt_acerto is not null) loop
--     update msmov m
--        set m.qt = r.qt, m.qtnf = r.qtnf, m.qtunit = r.qtunit,
--            m.baseicms = r.baseicms, m.vlicms = r.vlicms, m.vldescitem = r.vldescitem
--      where m.id = r.id
--        and m.qt = r.qt_novo
--        and m.qtunit = r.qtunit_novo;
--     if sql%rowcount = 1 then
--       update BKP_MSMOV_QTUNIT_PDV set dt_acerto = null where id = r.id;
--       v_ok := v_ok + 1;
--     end if;
--   end loop;
--   dbms_output.put_line('Linhas desfeitas: ' || v_ok);
-- end;
-- /
-- commit;
