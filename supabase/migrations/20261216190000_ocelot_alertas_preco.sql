-- 16/12/2026 (pedido do Tiago): ALERTAS DE PRECO da Ocelot, para a tela da Gestao Ocelot mostrar ao abrir.
-- A Ocelot banca o piso (repasse minimo) quando o preco de venda nao paga o fornecedor pela formula. Esta funcao lista
-- os anuncios em que isso ja acontece ou vai acontecer:
--   piso_acima_preco : anuncio ativo com piso maior ou igual ao proprio preco (cadastro do piso provavelmente errado);
--   abaixo_minimo    : anuncio ativo cujo preco atual, pela formula, repassa menos que o piso (mais de R$ 0,50 abaixo);
--   piso_acionado    : anuncio que teve venda paga pelo piso nos ultimos 7 dias (com quanto a Ocelot cobriu).
-- Preco minimo = (piso + frete por unidade) / (1 - taxa ML % - repasse %), arredondado para cima terminando em ,90.
--   piso    : o mesmo do calculo do repasse: ocelot_repasse_minimo_hist em vigor (anuncio, depois SKU), senao a regra
--             de R$ 40 (Miguel + cuba, Alan + balanca). Valor zero ou negativo = sem piso.
--   taxa    : mediana da taxa ML (com cupom) das vendas de 1 unidade sem devolucao dos ultimos 90 dias, do anuncio
--             (senao do SKU), na mesma faixa de preco (abaixo ou acima de R$ 79). Abaixo de 9% (promocao cortou a taxa)
--             usa o padrao: 11,5% classico, 16,5% premium.
--   frete   : mediana do frete dessas vendas; se variar mais de 25% entre o menor e o maior, usa o percentil 75.
--   repasse : ocelot_repasse_pct do mes corrente (senao do mes anterior).
--   preco atual: ultima leitura de item_metrics (a coluna preco_lido_em mostra quando).
-- Tudo calculado aqui, a partir de ocelot_vendas_calc (mesma regra da DRE e do Repasse); a tela so mostra.
-- So leitura: nao grava nada e nao mexe em preco no ML. Execucao so pelo service_role (edge function
-- ml-ocelot-alertas-preco, que confere login e permissao).
create or replace function public.ocelot_alertas_preco(p_conta uuid)
returns table (
  alerta text, item_id text, sku text, titulo text, permalink text, status text, listing_type_id text,
  fornecedor text, preco numeric, preco_lido_em timestamptz, piso numeric, piso_origem text,
  taxa_ml_pct numeric, frete_ref numeric, ref_vendas integer, ref_origem text,
  preco_minimo numeric, repasse_formula numeric, vendas_7d integer, unidades_7d integer, cobriu_7d numeric, obs text
)
language sql
stable
set search_path = public
as $fn$
with par as (
  select coalesce(ocelot_repasse_pct(p_conta, date_trunc('month', current_date)::date),
                  ocelot_repasse_pct(p_conta, (date_trunc('month', current_date) - interval '1 month')::date)) / 100.0 as r
),
ativos as (
  select distinct on (m.item_id) m.item_id, m.titulo, m.preco, m.listing_type_id, m.status, m.captured_at, m.permalink
    from item_metrics m
   where m.conta_id = p_conta
   order by m.item_id, m.captured_at desc
),
calc90 as (
  select c.item_id, c.sku, c.titulo, c.data_venda, c.quantidade, c.receita, c.taxa_ml, c.frete, c.devolvido,
         c.liquido, c.cmv, c.cmv_origem, c.responsavel_cmv, c.categoria
    from ocelot_vendas_calc(p_conta, current_date - 90, current_date) c
),
ref_base as (
  select item_id, sku, receita >= 79 as faixa79, taxa_ml / nullif(receita, 0) as tx, frete
    from calc90
   where categoria = 'venda' and quantidade = 1 and coalesce(devolvido, 0) = 0 and receita > 0
),
ref_item as (
  select item_id, faixa79, count(*) as n,
         (percentile_cont(0.5) within group (order by tx))::numeric as tx,
         (percentile_cont(0.5) within group (order by frete))::numeric as fmed,
         (percentile_cont(0.75) within group (order by frete))::numeric as f75,
         min(frete) as fmin, max(frete) as fmax
    from ref_base group by 1, 2
),
ref_sku as (
  select sku, faixa79, count(*) as n,
         (percentile_cont(0.5) within group (order by tx))::numeric as tx,
         (percentile_cont(0.5) within group (order by frete))::numeric as fmed,
         (percentile_cont(0.75) within group (order by frete))::numeric as f75,
         min(frete) as fmin, max(frete) as fmax
    from ref_base where coalesce(sku, '') <> '' group by 1, 2
),
piso7 as (
  select c.item_id, count(*) as vendas, sum(c.quantidade) as unidades,
         round(sum(greatest(0, c.cmv - (c.liquido - (c.receita - coalesce(c.devolvido, 0)) * par.r))), 2) as cobriu,
         max(c.data_venda) as ultima
    from calc90 c cross join par
   where c.cmv_origem = 'formula_piso' and c.data_venda >= current_date - 7
   group by 1
),
lista as (
  select a.item_id from ativos a where a.status = 'active'
  union select item_id from piso7
),
base as (
  select l.item_id, coalesce(a.titulo, s.titulo) as titulo, nullif(s.sku, '') as sku, a.preco, a.listing_type_id,
         a.status, a.captured_at, a.permalink,
         coalesce(f.fornecedor_id, ocelot_fornecedor_sugerido(coalesce(a.titulo, s.titulo))) as fornecedor_id,
         translate(lower(coalesce(a.titulo, s.titulo, '')), 'áàâãäéèêëíìîïóòôõöúùûüç', 'aaaaaeeeeiiiiooooouuuuc') as tn,
         (select h.valor from ocelot_repasse_minimo_hist h
           where h.conta_id = p_conta and h.tipo = 'mlb' and h.chave = l.item_id and h.vigente_desde <= now()
           order by h.vigente_desde desc, h.id desc limit 1) as min_mlb,
         (select h.valor from ocelot_repasse_minimo_hist h
           where h.conta_id = p_conta and h.tipo = 'sku' and h.chave = nullif(s.sku, '') and h.vigente_desde <= now()
           order by h.vigente_desde desc, h.id desc limit 1) as min_sku
    from lista l
    left join ativos a on a.item_id = l.item_id
    left join ocelot_itens_sku s on s.conta_id = p_conta and s.item_id = l.item_id
    left join ocelot_item_fornecedor f on f.conta_id = p_conta and f.item_id = l.item_id
),
piso as (
  select b.*,
         case when b.min_mlb is not null then nullif(greatest(b.min_mlb, 0), 0)
              when b.min_sku is not null then nullif(greatest(b.min_sku, 0), 0)
              when (b.fornecedor_id = '9e88add9-8405-46db-8bd4-e128ee9ce65a' and b.tn like '%cuba%')
                or (b.fornecedor_id = 'e7e5a84c-9294-4d80-a251-d3f36dc83d46' and b.tn like '%balan%') then 40 end as piso,
         case when b.min_mlb is not null then 'anuncio' when b.min_sku is not null then 'sku'
              when (b.fornecedor_id = '9e88add9-8405-46db-8bd4-e128ee9ce65a' and b.tn like '%cuba%')
                or (b.fornecedor_id = 'e7e5a84c-9294-4d80-a251-d3f36dc83d46' and b.tn like '%balan%') then 'regra' end as piso_origem
    from base b
),
calc as (
  select p.*, par.r,
         coalesce(ri.n, rs.n) as ref_n, case when ri.n is not null then 'anuncio' when rs.n is not null then 'sku' end as ref_origem,
         case when coalesce(ri.tx, rs.tx) is null then null
              when coalesce(ri.tx, rs.tx) < 0.09 then case when p.listing_type_id = 'gold_pro' then 0.165 else 0.115 end
              else coalesce(ri.tx, rs.tx) end as tx,
         case when coalesce(ri.fmed, rs.fmed) is null then null
              when coalesce(ri.fmed, rs.fmed) > 0
               and (coalesce(ri.fmax, rs.fmax) - coalesce(ri.fmin, rs.fmin)) / coalesce(ri.fmed, rs.fmed) > 0.25
              then coalesce(ri.f75, rs.f75) else coalesce(ri.fmed, rs.fmed) end as frete_ref
    from piso p cross join par
    left join ref_item ri on ri.item_id = p.item_id and ri.faixa79 = (p.preco >= 79)
    left join ref_sku rs on ri.n is null and rs.sku = p.sku and rs.faixa79 = (p.preco >= 79)
   where p.piso is not null
),
fim as (
  select c.*,
         case when c.tx is not null and 1 - c.tx - c.r > 0
              then ceil((c.piso + c.frete_ref) / (1 - c.tx - c.r)) - 0.10 end as preco_minimo,
         case when c.tx is not null then round(c.preco * (1 - c.tx - c.r) - c.frete_ref, 2) end as repasse_formula,
         p7.vendas as vendas_7d, p7.unidades as unidades_7d, p7.cobriu as cobriu_7d, p7.ultima as ultima_7d
    from calc c left join piso7 p7 on p7.item_id = c.item_id
)
select case when f.preco is not null and f.status = 'active' and f.piso >= f.preco then 'piso_acima_preco'
            when f.status = 'active' and f.repasse_formula < f.piso - 0.50 then 'abaixo_minimo'
            when f.vendas_7d > 0 then 'piso_acionado' end as alerta,
       f.item_id, f.sku, f.titulo, f.permalink, f.status, f.listing_type_id,
       case f.fornecedor_id when '9e88add9-8405-46db-8bd4-e128ee9ce65a' then 'Miguel'
                            when 'e7e5a84c-9294-4d80-a251-d3f36dc83d46' then 'Alan'
                            when '91c31303-ab54-43c0-9b36-88b7bd8d5c54' then 'Ocelot' end as fornecedor,
       f.preco, f.captured_at as preco_lido_em, f.piso, f.piso_origem,
       round(f.tx * 100, 2) as taxa_ml_pct, round(f.frete_ref, 2) as frete_ref, f.ref_n::int as ref_vendas, f.ref_origem,
       f.preco_minimo, f.repasse_formula,
       coalesce(f.vendas_7d, 0)::int as vendas_7d, coalesce(f.unidades_7d, 0)::int as unidades_7d,
       coalesce(f.cobriu_7d, 0) as cobriu_7d,
       case when f.preco_minimo >= 79 and f.preco < 79 and f.ref_origem is not null
             and not exists (select 1 from ref_base rb where rb.item_id = f.item_id and rb.faixa79)
            then 'minimo passa de R$ 79: acima disso o frete gratis e todo do vendedor, conferir antes'
            when f.tx is null then 'sem venda de referencia para frete e taxa' end as obs
  from fim f
 where (f.preco is not null and f.status = 'active' and f.piso >= f.preco)
    or (f.status = 'active' and f.repasse_formula < f.piso - 0.50)
    or f.vendas_7d > 0
 order by case when f.preco is not null and f.status = 'active' and f.piso >= f.preco then 1
               when f.status = 'active' and f.repasse_formula < f.piso - 0.50 then 2 else 3 end,
          coalesce(f.cobriu_7d, 0) desc, f.repasse_formula - f.piso;
$fn$;

revoke all on function public.ocelot_alertas_preco(uuid) from public, anon, authenticated;
grant execute on function public.ocelot_alertas_preco(uuid) to service_role;
