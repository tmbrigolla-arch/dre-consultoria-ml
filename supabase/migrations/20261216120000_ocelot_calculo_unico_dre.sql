-- 16/12/2026 (pedido do Tiago): um calculo so do repasse dos fornecedores.
--
-- (1) ocelot_vendas_calc_det: a mesma regra de ocelot_vendas_calc (texto igual ao do banco em 16/12/2026), com as
--     colunas que a tela precisa para explicar cada venda (formula, minimo, piso, compensacao, cupom, % do mes...).
--     ml-ocelot-dados v41 passa a ler daqui em vez de refazer a conta em TypeScript; ocelot_vendas_calc vira um
--     atalho para ela, entao Repasse, DRE por venda, Vendas a entregar e fechamento usam o mesmo numero.
-- (2) devolucao parcial, desde as vendas de nov/2026: o fornecedor recebe a formula sobre o que sobrou da venda
--     (liquido do ML depois da devolucao, ja com a taxa e o frete que o ML devolveu, - repasse_pct% do valor que ficou),
--     sem minimo/piso. O custo da devolucao sai do fornecedor: se passar do que sobrou, o repasse fica negativo, como
--     na venda cancelada com custo. Antes o repasse positivo da venda ia a zero. Vendas ate out/2026 nao mudam aqui.
--     Anuncio com piso 0 no cadastro e anuncio sem piso: nao entra como sobra na compensacao do minimo (dez/2026).
-- (3) dre_ocelot passa a ler o repasse (e tarifa, frete, liquido) da regra atual; antes lia cmv_total da tabela de
--     vendas, que nao e mais gravado desde set/2026, e mostrava repasse zero.

CREATE OR REPLACE FUNCTION public.ocelot_vendas_calc_det(p_conta uuid, p_de date, p_ate date)
 RETURNS TABLE(conta_id uuid, order_id bigint, pack_id bigint, item_id text, sku text, titulo text, data_venda date,
               data_venda_ts timestamp with time zone, status text, categoria text, quantidade integer, receita numeric,
               taxa_ml numeric, frete numeric, devolvido numeric, liquido numeric, cmv numeric, cmv_origem text,
               imposto numeric, ads numeric, custo_fixo numeric, resultado numeric, responsavel_cmv text,
               ml_cobriu boolean,
               cmv_unitario numeric, formula_total numeric, minimo_unitario numeric, piso_unitario numeric,
               compensacao_minimo numeric, ads_pct_usado numeric, repasse_pct_mes numeric, cupom_ml numeric,
               frete_estornado_ml numeric, cmv_chave text, devolucao_com_custo boolean)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
with
fxo as (
  -- frete por pedido dos pacotes desde nov/2026 (base do fator do estorno de frete)
  select coalesce(i.pack_id, i.order_id) as k, i.order_id, sum(coalesce(i.frete_vendedor, 0)) as f
    from ocelot_vendas_itens i
   where i.conta_id = p_conta and i.data_venda >= date '2026-11-01'
   group by 1, 2
),
fxd as (
  select o.k, sum(d.valor) as net, bool_or(d.valor < 0) as tem_est
    from (select distinct k, order_id from fxo) o
    join ml_faturamento_detalhe d on d.conta_id = p_conta and d.order_id = o.order_id
    join ml_mapa_categoria m on m.codigo = d.detail_sub_type and m.categoria = 'frete'
   group by o.k
),
fx as (
  select fxd.k, case when max(fxo.f) > 0 then least(1, greatest(0, fxd.net) / max(fxo.f)) else 1 end as fator
    from fxd join fxo on fxo.k = fxd.k
   where fxd.tem_est
   group by fxd.k, fxd.net
),
tep as (
  -- taxa de venda que o ML devolveu (BVV*) nas devolucoes parciais desde nov/2026
  select d.order_id, -sum(d.valor) as te
    from ml_faturamento_detalhe d
    join ml_mapa_categoria m on m.codigo = d.detail_sub_type and m.categoria = 'taxa_ml'
   where d.conta_id = p_conta and d.valor < 0
     and d.order_id in (select i.order_id from ocelot_vendas_itens i
                         where i.conta_id = p_conta and i.status = 'partially_refunded'
                           and i.data_venda >= date '2026-11-01')
   group by d.order_id
),
v0 as (
  select x.*,
         case when x.status = 'partially_refunded' and x.data_venda >= date '2026-11-01'
              then coalesce(tep.te, 0) else 0 end as te,
         x.frete_vendedor * coalesce(fx.fator, 1) as fv_aj,
         x.valor_liquido + coalesce(x.frete_vendedor, 0) * (1 - coalesce(fx.fator, 1)) as vl_aj,
         coalesce(x.status = 'cancelled' and x.pagamento_status_detail = 'bpp_covered', false) as cobriu,
         coalesce(x.pack_id, x.order_id) as k,
         case when x.data_venda >= date '2026-11-01' and x.status <> 'cancelled'
              then coalesce(x.cupom_vendedor, 0) else 0 end as cup
    from ocelot_vendas_itens x
    left join fx on fx.k = coalesce(x.pack_id, x.order_id)
    left join tep on tep.order_id = x.order_id
   where x.conta_id = p_conta
     and x.data_venda >= p_de and x.data_venda <= p_ate
),
grp as (
  select y.order_id, y.valor_venda, y.frete_vendedor * coalesce(fy.fator, 1) as frete_vendedor,
         coalesce(y.pack_id, y.order_id) as k,
         case when y.status = 'cancelled' and y.pagamento_status_detail = 'bpp_covered'
              then 'paid' else y.status end as st
    from ocelot_vendas_itens y
    left join fx fy on fy.k = coalesce(y.pack_id, y.order_id)
   where y.conta_id = p_conta
     and coalesce(y.pack_id, y.order_id) in (select k from v0)
),
pk as (
  select k,
         count(distinct order_id) as n_orders,
         bool_or(st <> 'cancelled') as ativo,
         sum(valor_venda) filter (where st <> 'cancelled') as venda_ativos,
         count(*) filter (where st <> 'cancelled') as n_ativos,
         sum(valor_venda) filter (where st <> 'cancelled' and valor_venda >= 79) as venda_ativos79,
         count(*) filter (where st <> 'cancelled' and valor_venda >= 79) as n_ativos79,
         sum(valor_venda) as venda_todos,
         count(*) as n_todos
    from grp group by k
),
pkf as (
  select k, max(f) as frete_total
    from (select k, order_id, sum(coalesce(frete_vendedor, 0)) as f from grp group by k, order_id) z
   group by k
),
ped as (
  select order_id, sum(valor_venda) as venda
    from ocelot_vendas_itens
   where conta_id = p_conta and order_id in (select order_id from v0)
   group by order_id
),
canc as (
  select d.order_id,
         coalesce(sum(d.valor) filter (where m.categoria = 'taxa_ml'), 0) as tx,
         coalesce(sum(d.valor) filter (where m.categoria = 'frete'), 0) as fr,
         coalesce(sum(d.valor) filter (where m.categoria = 'frete_devolucao'), 0) as fd
    from ml_faturamento_detalhe d
    join ml_mapa_categoria m on m.codigo = d.detail_sub_type
   where d.conta_id = p_conta
     and m.categoria in ('taxa_ml', 'frete', 'frete_devolucao')
     and d.order_id in (select order_id from v0 where status = 'cancelled' and not cobriu)
   group by d.order_id
),
meses as (select distinct date_trunc('month', data_venda)::date as mes from v0),
par as (
  select m.mes, p.imposto_pct, p.gestao_pct, p.ads_pct, p.fixo_pct,
         ocelot_repasse_pct(p_conta, m.mes) as repasse_pct
    from meses m cross join lateral ocelot_pct_mes(p_conta, m.mes) p
),
b as (
  select v.*,
         case when v.cobriu then 'paid' else v.status end as st,
         case when v.cobriu then 0 else coalesce(v.valor_devolvido, 0) end as dev,
         date_trunc('month', v.data_venda)::date as mes,
         pk.n_orders, pk.ativo as pack_ativo,
         case when pk.ativo then pk.venda_ativos else pk.venda_todos end as base_venda,
         case when pk.ativo then pk.n_ativos else pk.n_todos end as base_n,
         pk.venda_ativos79, pk.n_ativos79, pk.n_ativos,
         pkf.frete_total
    from v0 v
    join pk on pk.k = v.k
    join pkf on pkf.k = v.k
),
b2 as (
  select b.*,
         (b.n_orders > 1 and not (b.pack_ativo and b.st = 'cancelled')) as rerateia,
         -- desde out/2026: com item ativo de R$ 79 ou mais no pacote, so eles levam o frete
         (b.mes >= date '2026-10-01' and b.pack_ativo and b.n_ativos79 > 0 and b.n_ativos79 < b.n_ativos) as frete79
    from b
),
b2r as (
  -- item abaixo de R$ 79 no pacote: frete que ele pagou na ultima venda avulsa (pedido sozinho, com frete)
  -- antes desta venda; sem venda avulsa anterior, R$ 11,05 (frete tipico do ML abaixo de R$ 79)
  select b2.*,
         case when b2.rerateia and b2.frete79 and b2.st <> 'cancelled' and b2.valor_venda < 79
              then coalesce(ref.frete_vendedor, 11.05) end as frete_ref
    from b2
    left join lateral (
      select s.frete_vendedor
        from ocelot_vendas_itens s
       where b2.rerateia and b2.frete79 and b2.st <> 'cancelled' and b2.valor_venda < 79
         and s.conta_id = p_conta and s.item_id = b2.item_id and s.status <> 'cancelled'
         and coalesce(s.frete_vendedor, 0) > 0 and s.data_venda_ts < b2.data_venda_ts
         and not exists (select 1 from ocelot_vendas_itens o
                          where o.conta_id = p_conta and o.pack_id = s.pack_id and o.order_id <> s.order_id)
       order by s.data_venda_ts desc
       limit 1) ref on true
),
b2s as (
  select b2r.*, sum(b2r.frete_ref) over (partition by b2r.k) as soma_ref
    from b2r
),
b3 as (
  select b2s.*,
         case when b2s.rerateia and b2s.frete79 then
                case when b2s.frete_ref is not null then
                       case when b2s.soma_ref >= b2s.frete_total and b2s.soma_ref > 0
                            then b2s.frete_total * b2s.frete_ref / b2s.soma_ref
                            else b2s.frete_ref end
                     when b2s.valor_venda >= 79 and b2s.venda_ativos79 > 0
                       then greatest(0, b2s.frete_total - coalesce(b2s.soma_ref, 0)) * b2s.valor_venda / b2s.venda_ativos79
                     else 0 end
              when b2s.rerateia then
                b2s.frete_total * case when b2s.base_venda > 0 then b2s.valor_venda / b2s.base_venda
                                      else 1.0 / b2s.base_n end
              else coalesce(b2s.fv_aj, 0) end as frete_aj
    from b2s
),
b4 as (
  select b3.*,
         case when b3.rerateia or b3.cobriu
                then b3.valor_venda - coalesce(b3.taxa_ml, 0) - b3.frete_aj - b3.dev - b3.cup
              else b3.vl_aj - b3.cup end
           + b3.te * (case when coalesce(ped.venda, 0) > 0 then b3.valor_venda / ped.venda else 1 end) as liq,
         b3.te * (case when coalesce(ped.venda, 0) > 0 then b3.valor_venda / ped.venda else 1 end) as te_aj,
         nullif(s.sku, '') as sku_item,
         coalesce(cs.custo_unitario, cm.custo_unitario) as custo_manual,
         case when cs.custo_unitario is not null then 'sku:' || s.sku
              when cm.custo_unitario is not null then 'mlb:' || b3.item_id end as chave_custo,
         coalesce(nullif(b3.responsavel_cmv, ''),
           case f.fornecedor_id when '9e88add9-8405-46db-8bd4-e128ee9ce65a'::uuid then 'miguel'
                                when 'e7e5a84c-9294-4d80-a251-d3f36dc83d46'::uuid then 'alan'
                                when '91c31303-ab54-43c0-9b36-88b7bd8d5c54'::uuid then 'ocelot' end,
           case
             when t.tn like '%pochete%' or t.tn like '%copo termico%' then 'ocelot'
             when t.tn like '%cuba%' or t.tn like '%porta copo%' or t.tn like '%porta-copo%' or t.tn like '%portacopo%'
               or t.tn like '%porta joia%' or t.tn like '%porta-joia%' or t.tn like '%portajoia%'
               or t.tn like '%saboneteira%' or t.tn like '%ralo%' or t.tn like '%valvula%'
               or (t.tn like '%peso%' and t.tn like '%porta%') then 'miguel'
             when t.tn like '%balan%' or t.tn like '%prateleira%' or t.tn like '%banco%' or t.tn like '%bau%' then 'alan'
           end) as resp,
         f.fornecedor_id,
         rmin.valor as rep_min,
         lower(coalesce(b3.titulo, '')) as tl,
         p.imposto_pct, p.gestao_pct, p.ads_pct, p.fixo_pct, p.repasse_pct,
         c.order_id is not null as tem_canc, c.tx as canc_tx, c.fr as canc_fr, c.fd as canc_fd,
         ped.venda as venda_pedido
    from b3
    cross join lateral (select translate(lower(coalesce(b3.titulo, '')),
                          'áàâãäéèêëíìîïóòôõöúùûüç', 'aaaaaeeeeiiiiooooouuuuc') as tn) t
    left join ocelot_itens_sku s on s.conta_id = p_conta and s.item_id = b3.item_id
    left join ocelot_custos_sku cs on cs.conta_id = p_conta and cs.sku = nullif(s.sku, '')
                                  and cs.mes_competencia = b3.mes
    left join ocelot_custos_sku cm on cm.conta_id = p_conta and cm.sku is null and cm.item_id = b3.item_id
                                  and cm.mes_competencia = b3.mes
    left join ocelot_item_fornecedor f on f.conta_id = p_conta and f.item_id = b3.item_id
    left join lateral (select coalesce(b3.data_venda_ts,
                                       ((b3.data_venda + 1)::timestamp at time zone 'America/Sao_Paulo')) as ts) tv on true
    left join lateral (select coalesce(
        (select h.valor from ocelot_repasse_minimo_hist h
          where h.conta_id = p_conta and h.tipo = 'mlb' and h.chave = b3.item_id and h.vigente_desde <= tv.ts
          order by h.vigente_desde desc, h.id desc limit 1),
        (select h.valor from ocelot_repasse_minimo_hist h
          where h.conta_id = p_conta and h.tipo = 'sku' and h.chave = nullif(s.sku, '') and h.vigente_desde <= tv.ts
          order by h.vigente_desde desc, h.id desc limit 1)) as valor) rmin on true
    join par p on p.mes = b3.mes
    left join canc c on c.order_id = b3.order_id
    left join ped on ped.order_id = b3.order_id
),
venda as (
  select b4.*,
         greatest(0, b4.valor_venda - b4.dev) as efetivo
    from b4 where b4.st <> 'cancelled'
),
venda2 as (
  select venda.*,
         venda.efetivo * venda.imposto_pct / 100.0 as imp_v,
         venda.efetivo * venda.ads_pct / 100.0 as ads_v,
         venda.efetivo * venda.fixo_pct / 100.0 as fixo_v
    from venda
),
venda3 as (
  select venda2.*,
         case
           when custo_manual is not null then null
           when efetivo <= 0 then null
           when repasse_pct is not null then liq - efetivo * repasse_pct / 100.0
           else liq - (imp_v + ads_v + fixo_v + efetivo * gestao_pct / 100.0)
         end as cmv_bruto
    from venda2
),
venda4 as (
  select venda3.*,
         case when quantidade > 0 then cmv_bruto / quantidade else cmv_bruto end as unit_bruto,
         case when repasse_pct is not null then (resp = 'miguel' and tl like '%cuba%')
                                                 or (mes >= date '2026-10-01' and resp = 'alan' and tl like '%balan%')
              else ((fornecedor_id = '9e88add9-8405-46db-8bd4-e128ee9ce65a' and tl like '%cuba%')
                 or (fornecedor_id = 'e7e5a84c-9294-4d80-a251-d3f36dc83d46' and tl like '%balan%')) end as elegivel
    from venda3
),
venda4b as (
  select venda4.*,
         case when mes >= date '2026-11-01' and repasse_pct is not null and rep_min is not null then rep_min
              when elegivel then 40 end as piso_un,
         (mes >= date '2026-10-01' and repasse_pct is not null
          and (elegivel or (mes >= date '2026-11-01' and rep_min is not null)) and custo_manual is null
          and efetivo > 0 and st <> 'partially_refunded') as pk_eleg
    from venda4
),
venda4c as (
  -- desde out/2026: itens com piso do mesmo pacote e fornecedor que somam R$ 40/un ou mais pela formula
  select venda4b.*,
         (pk_eleg
          and count(*) over w > 1
          and sum(cmv_bruto) over w >= sum(piso_un * (case when quantidade > 0 then quantidade else 1 end)) over w) as pacote_cobre
    from venda4b
  window w as (partition by k, resp, pk_eleg)
),
venda5 as (
  select venda4c.*,
         case
           when custo_manual is not null then custo_manual * quantidade
           when efetivo <= 0 then 0
           else (case when piso_un is not null and not pacote_cobre and unit_bruto < piso_un then piso_un
                      when elegivel and repasse_pct is null and unit_bruto > 90 then 90
                      else unit_bruto end) * (case when quantidade > 0 then quantidade else 1 end)
         end as cmv0,
         case
           when custo_manual is not null then 'manual'
           when efetivo <= 0 then 'formula_devolvido'
           when piso_un is not null and not pacote_cobre and unit_bruto < piso_un then 'formula_piso'
           when elegivel and repasse_pct is null and unit_bruto > 90 then 'formula_teto'
           else 'formula'
         end as origem0
    from venda4c
),
venda6 as (
  -- devolucao parcial (Miguel/Alan): ate out/2026 o repasse positivo da venda ia a zero; desde nov/2026 o fornecedor
  -- recebe a formula sobre o que sobrou: liquido depois da devolucao (com a taxa e o frete que o ML devolveu) menos
  -- repasse_pct% do valor que ficou, sem minimo. Se o custo da devolucao passar do que sobrou, o fornecedor arca com
  -- a diferenca (valor negativo), como na venda cancelada com custo.
  select venda5.*,
         case when st = 'partially_refunded' and resp in ('miguel', 'alan') and mes >= date '2026-11-01'
                   and custo_manual is null and repasse_pct is not null
                then liq - efetivo * repasse_pct / 100.0
              when st = 'partially_refunded' and resp in ('miguel', 'alan') and cmv0 > 0 then 0
              else cmv0 end as cmv_f,
         case when st = 'partially_refunded' and resp in ('miguel', 'alan') and mes >= date '2026-11-01'
                   and custo_manual is null and repasse_pct is not null
                then 'devolucao_parcial'
              when st = 'partially_refunded' and resp in ('miguel', 'alan') and cmv0 > 0 then 'estorno_fornecedor'
              else origem0 end as origem_f
    from venda5
),
venda7 as (
  -- piso 0 no cadastro = anuncio sem piso: nao entra como sobra na compensacao do minimo
  select venda6.*,
         case when origem_f = 'formula_piso' then cmv_f - cmv_bruto else 0 end as perda_c,
         case when origem_f = 'formula' and piso_un > 0 and custo_manual is null and efetivo > 0
                   and unit_bruto > piso_un
              then greatest(0, cmv_f - piso_un * (case when quantidade > 0 then quantidade else 1 end)) else 0 end as exc_c,
         (mes >= date '2026-12-01' and resp in ('miguel', 'alan') and origem_f in ('formula', 'formula_piso')
          and p_de <= mes
          and (p_ate >= (mes + interval '1 month' - interval '1 day')::date or p_ate >= current_date)) as comp_ok
    from venda6
),
venda8 as (
  select venda7.*,
         case when comp_ok and sum(exc_c) over wc > 0
              then round(least(sum(perda_c) over wc, sum(exc_c) over wc) * exc_c / sum(exc_c) over wc, 2)
              else 0 end as comp_c
    from venda7
  window wc as (partition by resp, mes, comp_ok)
),
cancelado as (
  select b4.*,
         case when tem_canc and b4.mes < date '2026-11-01' then round(canc_tx * share, 2) else 0 end as tx,
         (case when tem_canc and not pack_ativo then round(canc_fr * share, 2) else 0 end)
         + (case when tem_canc and b4.mes >= date '2026-11-01' then round(canc_fd * share, 2) else 0 end) as fr
    from b4
    cross join lateral (select case when coalesce(b4.venda_pedido, 0) > 0
                                    then b4.valor_venda / b4.venda_pedido else 1 end as share) sh
   where b4.st = 'cancelled'
)
select conta_id, order_id, pack_id, item_id, sku_item, titulo, data_venda, data_venda_ts, st, 'venda',
       quantidade, valor_venda, coalesce(taxa_ml, 0) + cup - te_aj, frete_aj, dev, liq,
       cmv_f - comp_c, origem_f, imp_v, ads_v, fixo_v, liq - (cmv_f - comp_c) - imp_v - ads_v - fixo_v,
       resp, cobriu,
       (cmv_f - comp_c) / (case when quantidade > 0 then quantidade else 1 end),
       case when repasse_pct is not null then cmv_bruto end,
       case when repasse_pct is not null and custo_manual is null and efetivo > 0
             and origem_f not in ('estorno_fornecedor', 'devolucao_parcial') then piso_un end,
       case when origem_f = 'formula_piso' then piso_un end,
       comp_c, ads_pct, repasse_pct, cup,
       coalesce(frete_vendedor, 0) - coalesce(fv_aj, 0),
       chave_custo, false
  from venda8
union all
select conta_id, order_id, pack_id, item_id, sku_item, titulo, data_venda, data_venda_ts, st,
       case when abs(round(tx + fr, 2)) >= 0.01 then 'devolucao' else 'cancelada' end,
       quantidade, valor_venda,
       case when abs(round(tx + fr, 2)) >= 0.01 then tx else 0 end,
       case when abs(round(tx + fr, 2)) >= 0.01 then fr else 0 end,
       case when abs(round(tx + fr, 2)) >= 0.01 then valor_venda else 0 end,
       case when abs(round(tx + fr, 2)) >= 0.01 then -round(tx + fr, 2) else 0 end,
       case when abs(round(tx + fr, 2)) >= 0.01 then -round(tx + fr, 2) else 0 end,
       case when abs(round(tx + fr, 2)) >= 0.01 then 'devolucao' else 'cancelado' end,
       0, 0, 0, 0,
       resp, false,
       case when abs(round(tx + fr, 2)) >= 0.01
            then -round(tx + fr, 2) / (case when quantidade > 0 then quantidade else 1 end) else 0 end,
       null, null, null, 0, null, null, 0, 0, null,
       abs(round(tx + fr, 2)) >= 0.01
  from cancelado
$function$;

REVOKE ALL ON FUNCTION public.ocelot_vendas_calc_det(uuid, date, date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.ocelot_vendas_calc_det(uuid, date, date) TO service_role;

-- ocelot_vendas_calc continua com as mesmas colunas (ml-ocelot-a-entregar, ocelot_base_fechamento), lidas da _det
CREATE OR REPLACE FUNCTION public.ocelot_vendas_calc(p_conta uuid, p_de date, p_ate date)
 RETURNS TABLE(conta_id uuid, order_id bigint, pack_id bigint, item_id text, sku text, titulo text, data_venda date,
               data_venda_ts timestamp with time zone, status text, categoria text, quantidade integer, receita numeric,
               taxa_ml numeric, frete numeric, devolvido numeric, liquido numeric, cmv numeric, cmv_origem text,
               imposto numeric, ads numeric, custo_fixo numeric, resultado numeric, responsavel_cmv text,
               ml_cobriu boolean)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  select d.conta_id, d.order_id, d.pack_id, d.item_id, d.sku, d.titulo, d.data_venda, d.data_venda_ts, d.status,
         d.categoria, d.quantidade, d.receita, d.taxa_ml, d.frete, d.devolvido, d.liquido, d.cmv, d.cmv_origem,
         d.imposto, d.ads, d.custo_fixo, d.resultado, d.responsavel_cmv, d.ml_cobriu
    from ocelot_vendas_calc_det(p_conta, p_de, p_ate) d
$function$;

-- DRE da Ocelot: venda, tarifa, frete, liquido e repasse da regra atual (mes inteiro, com compensacao do minimo)
CREATE OR REPLACE FUNCTION public.dre_ocelot(p_conta uuid, p_mes date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public'
AS $function$
declare
  p record; v record; f record;
  v_ret_imp numeric; v_ret_ges numeric; v_ret_ads numeric; v_ret_fix numeric; v_ret_teorica numeric;
  v_receita numeric; v_efetivo numeric;
  v_ads_real numeric; v_tarifas numeric; v_resultado numeric;
  v_det jsonb; v_nao_map jsonb;
begin
  select * into p from ocelot_pct_mes(p_conta,p_mes);

  select coalesce(sum(receita) filter (where categoria='venda'),0) venda_bruta,
         coalesce(sum(devolvido) filter (where categoria='venda'),0) devolvido,
         coalesce(sum(taxa_ml),0) taxa_ml,
         coalesce(sum(frete),0) frete,
         coalesce(sum(liquido),0) liquido,
         coalesce(sum(cmv),0) repasse,
         count(distinct order_id) filter (where categoria='venda') pedidos,
         coalesce(sum(receita) filter (where categoria<>'venda'),0) canc_valor,
         count(*) filter (where categoria<>'venda') canc_n,
         count(*) filter (where categoria='venda' and cmv_origem in ('formula','formula_devolvido','devolucao_parcial')) n_residual,
         count(*) filter (where cmv_origem='manual') n_custo,
         count(*) filter (where cmv_origem in ('formula_piso','formula_teto')) n_clamp
    into v
  from ocelot_vendas_calc(p_conta, p_mes, (p_mes + interval '1 month' - interval '1 day')::date);

  v_efetivo   := v.venda_bruta - v.devolvido;
  v_ret_imp   := round(v_efetivo * p.imposto_pct /100.0, 2);
  v_ret_ges   := round(v_efetivo * p.gestao_pct  /100.0, 2);
  v_ret_ads   := round(v_efetivo * p.ads_pct     /100.0, 2);
  v_ret_fix   := round(v_efetivo * p.fixo_pct    /100.0, 2);
  v_ret_teorica := v_ret_imp + v_ret_ges + v_ret_ads + v_ret_fix;
  v_receita   := round(v.liquido - v.repasse, 2);   -- retencao real, ja com minimo/piso e compensacao

  select coalesce(sum(d.valor) filter (where m.categoria='ads'),0) ads,
         coalesce(sum(d.valor) filter (where m.tratamento='custo_ocelot'),0) custo_ocelot,
         coalesce(sum(d.valor) filter (where m.categoria='taxa_ml'),0) fat_taxa,
         coalesce(sum(d.valor) filter (where m.categoria='frete'),0) fat_frete,
         coalesce(sum(d.valor) filter (where m.tratamento='neutro'),0) neutro,
         coalesce(sum(d.valor) filter (where m.codigo is null),0) nao_mapeado,
         coalesce(sum(d.valor),0) fatura_total
    into f
  from ml_faturamento_detalhe d
  left join ml_mapa_categoria m on m.codigo=d.detail_sub_type
  where d.conta_id=p_conta and d.mes_competencia=p_mes;

  v_ads_real := round(f.ads,2);
  v_tarifas  := round(f.custo_ocelot + f.nao_mapeado, 2);
  v_resultado := round(v_receita - v_ret_imp - v_ads_real - p.custo_fixo - v_tarifas, 2);

  select coalesce(jsonb_agg(x order by x->>'categoria'),'[]'::jsonb) into v_det from (
    select jsonb_build_object('categoria',coalesce(m.categoria,'NAO MAPEADO'),
                              'valor',round(sum(d.valor),2),'lancamentos',count(*)) x
    from ml_faturamento_detalhe d
    left join ml_mapa_categoria m on m.codigo=d.detail_sub_type
    where d.conta_id=p_conta and d.mes_competencia=p_mes
      and (m.tratamento='custo_ocelot' or m.codigo is null)
    group by coalesce(m.categoria,'NAO MAPEADO')
  ) t;

  select coalesce(jsonb_agg(jsonb_build_object('codigo',codigo,'total',total,'exemplo',exemplo)),'[]'::jsonb)
    into v_nao_map
  from v_ml_tarifas_nao_mapeadas where conta_id=p_conta and mes_competencia=p_mes;

  return jsonb_build_object(
    'mes', p_mes,
    'mes_em_curso', p_mes = date_trunc('month', current_date)::date,
    'parametros', jsonb_build_object('imposto_pct',p.imposto_pct,'gestao_pct',p.gestao_pct,
        'ads_pct',p.ads_pct,'fixo_pct',round(p.fixo_pct,4),'custo_fixo',p.custo_fixo,
        'fechado',p.fechado,'ads_origem',p.ads_origem,'tem_parametro',p.tem_parametro,
        'repasse_pct',ocelot_repasse_pct(p_conta,p_mes)),
    'operacao', jsonb_build_object(
        'faturamento_bruto',round(v.venda_bruta,2),
        'canceladas',round(v.canc_valor,2),'n_canceladas',v.canc_n,
        'devolucoes',round(v.devolvido,2),
        'faturamento_efetivo',round(v_efetivo,2),
        'taxa_ml',round(v.taxa_ml,2),
        'frete_vendedor',round(v.frete,2),
        'valor_liquido',round(v.liquido,2),
        'repasse_fornecedor',round(v.repasse,2),
        'pedidos',v.pedidos,
        'ticket_medio', case when v.pedidos>0 then round(v.venda_bruta/v.pedidos,2) else 0 end),
    'receita_ocelot', jsonb_build_object(
        'total',v_receita,
        'retencao_teorica',v_ret_teorica,
        'efeito_piso_teto',round(v_receita-v_ret_teorica,2),
        'taxa_gestao',v_ret_ges,'ret_imposto',v_ret_imp,
        'ret_ads',v_ret_ads,'ret_custo_fixo',v_ret_fix),
    'custos', jsonb_build_object(
        'imposto',v_ret_imp,'ads_real',v_ads_real,'custo_fixo',p.custo_fixo,
        'tarifas_nao_repassadas',v_tarifas,'detalhe',v_det),
    'resultado', jsonb_build_object(
        'valor',v_resultado,
        'pct_sobre_receita', case when v_receita>0 then round(v_resultado/v_receita*100,2) else null end,
        'pct_sobre_faturamento', case when v_efetivo>0 then round(v_resultado/v_efetivo*100,2) else null end,
        'gap_ads', round(v_ret_ads - v_ads_real,2),
        'gap_fixo', round(v_ret_fix - p.custo_fixo,2)),
    'conciliacao', jsonb_build_object(
        'taxa_ml_sistema',round(v.taxa_ml,2),'taxa_ml_fatura',round(f.fat_taxa,2),
        'frete_sistema',round(v.frete,2),'frete_fatura_bruto',round(f.fat_frete,2),
        'parcelamento_neutro',round(f.neutro,2),
        'fatura_total',round(f.fatura_total,2),
        'nota','fatura e BRUTA: parte do frete e paga pelo comprador. Nao comparar direto.'),
    'qualidade', jsonb_build_object(
        'cmv_residual',v.n_residual,'cmv_cadastrado',v.n_custo,'cmv_piso_teto',v.n_clamp,
        'tarifas_nao_mapeadas',v_nao_map)
  );
end $function$;
