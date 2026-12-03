-- 03/12/2026 (pedido do Tiago), vendas a partir de nov/2026:
--  (1) frete ESTORNADO pelo ML em venda ativa (fatura com BXDE "Cancelamento da tarifa de envio"): o frete da venda
--      passa a ser o liquido da fatura (CXDE + BXDE). Ex.: pedido 2000019448767628 (pacote 2000015962488317), frete
--      R$ 63,85 cobrado e estornado em 26/11 -> o fornecedor deixa de pagar esse frete.
--  (2) frete de DEVOLUCAO (CXDED, e o estorno BXDED quando o ML devolve) passa a ir para o fornecedor na venda
--      cancelada/devolvida, junto do frete que ficou cobrado. Se o ML estornar depois, a venda muda e o ajuste do
--      fechamento seguinte devolve ao fornecedor. Ex.: 2000019369860606 (R$ 89,34 + R$ 124,70).
--      Para nao contar duas vezes, esse frete de devolucao sai das "tarifas da conta" do fechamento (custo fixo).
-- Mesma regra em ml-ocelot-dados (v38).
DO $mig$
DECLARE d text; n text;
BEGIN
  d := pg_get_functiondef('public.ocelot_vendas_calc(uuid,date,date)'::regprocedure);
  n := d;
  n := replace(n, E'with\nv0 as (\n  select x.*,',
E'with\nfxo as (\n  -- (1) frete por pedido dos pacotes desde nov/2026 (base do fator do estorno de frete)\n  select coalesce(i.pack_id, i.order_id) as k, i.order_id, sum(coalesce(i.frete_vendedor, 0)) as f\n    from ocelot_vendas_itens i\n   where i.conta_id = p_conta and i.data_venda >= date ''2026-11-01''\n   group by 1, 2\n),\nfxd as (\n  select o.k, sum(d.valor) as net, bool_or(d.valor < 0) as tem_est\n    from (select distinct k, order_id from fxo) o\n    join ml_faturamento_detalhe d on d.conta_id = p_conta and d.order_id = o.order_id\n    join ml_mapa_categoria m on m.codigo = d.detail_sub_type and m.categoria = ''frete''\n   group by o.k\n),\nfx as (\n  select fxd.k, case when max(fxo.f) > 0 then least(1, greatest(0, fxd.net) / max(fxo.f)) else 1 end as fator\n    from fxd join fxo on fxo.k = fxd.k\n   where fxd.tem_est\n   group by fxd.k, fxd.net\n),\nv0 as (\n  select x.*,\n         x.frete_vendedor * coalesce(fx.fator, 1) as fv_aj,\n         x.valor_liquido + coalesce(x.frete_vendedor, 0) * (1 - coalesce(fx.fator, 1)) as vl_aj,');
  n := replace(n, E'    from ocelot_vendas_itens x\n   where x.conta_id = p_conta',
                  E'    from ocelot_vendas_itens x\n    left join fx on fx.k = coalesce(x.pack_id, x.order_id)\n   where x.conta_id = p_conta');
  n := replace(n, E'  select y.order_id, y.valor_venda, y.frete_vendedor,',
                  E'  select y.order_id, y.valor_venda, y.frete_vendedor * coalesce(fy.fator, 1) as frete_vendedor,');
  n := replace(n, E'    from ocelot_vendas_itens y\n   where y.conta_id = p_conta',
                  E'    from ocelot_vendas_itens y\n    left join fx fy on fy.k = coalesce(y.pack_id, y.order_id)\n   where y.conta_id = p_conta');
  n := replace(n, 'else coalesce(b2s.frete_vendedor, 0) end as frete_aj', 'else coalesce(b2s.fv_aj, 0) end as frete_aj');
  n := replace(n, 'else b3.valor_liquido end as liq', 'else b3.vl_aj end as liq');
  n := replace(n, E'coalesce(sum(d.valor) filter (where m.categoria = ''frete''), 0) as fr\n',
                  E'coalesce(sum(d.valor) filter (where m.categoria = ''frete''), 0) as fr,\n         coalesce(sum(d.valor) filter (where m.categoria = ''frete_devolucao''), 0) as fd\n');
  n := replace(n, 'and m.categoria in (''taxa_ml'', ''frete'')', 'and m.categoria in (''taxa_ml'', ''frete'', ''frete_devolucao'')');
  n := replace(n, 'c.fr as canc_fr,', 'c.fr as canc_fr, c.fd as canc_fd,');
  n := replace(n, 'case when tem_canc and not pack_ativo then round(canc_fr * share, 2) else 0 end as fr',
                  '(case when tem_canc and not pack_ativo then round(canc_fr * share, 2) else 0 end)'
                  || ' + (case when tem_canc and b4.mes >= date ''2026-11-01'' then round(canc_fd * share, 2) else 0 end) as fr');
  IF (length(n) - length(d)) < 800 OR position('fv_aj, 0) end as frete_aj' in n) = 0 OR position('b3.vl_aj end as liq' in n) = 0
     OR position('canc_fd * share' in n) = 0 OR position('left join fx fy' in n) = 0 OR position('as fd' in n) = 0
     OR position('left join fx on fx.k' in n) = 0 OR position('''taxa_ml'', ''frete'', ''frete_devolucao''' in n) = 0 THEN
    RAISE EXCEPTION 'ocelot_vendas_calc: texto esperado nao encontrado';
  END IF;
  EXECUTE n;
END $mig$;

CREATE OR REPLACE FUNCTION public.ocelot_base_fechamento(p_conta uuid, p_mes date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with fat as (
    select coalesce(sum(receita-devolvido) filter (where categoria='venda'),0) liq
      from ocelot_vendas_calc(p_conta, p_mes, (p_mes + interval '1 month' - interval '1 day')::date)
  ), d as (select dre_ocelot(p_conta, p_mes) j),
  af as (
    select coalesce(sum((x->>'valor')::numeric),0) v
      from d, jsonb_array_elements(d.j->'custos'->'detalhe') x
     where x->>'categoria'='afiliados'
  ),
  -- 03/12/2026: frete de devolucao de venda cancelada desde nov/2026 vai para o fornecedor (ocelot_vendas_calc);
  -- sai das tarifas da conta para nao ser cobrado duas vezes
  fdv as (
    select coalesce(sum(x.valor),0) v
      from ml_faturamento_detalhe x
      join ml_mapa_categoria m on m.codigo = x.detail_sub_type and m.categoria = 'frete_devolucao'
     where x.conta_id = p_conta and x.mes_competencia = p_mes
       and exists (select 1 from ocelot_vendas_itens i
                    where i.conta_id = p_conta and i.order_id = x.order_id and i.status = 'cancelled'
                      and coalesce(i.pagamento_status_detail, '') <> 'bpp_covered'
                      and i.data_venda >= date '2026-11-01')
  )
  select jsonb_build_object(
    'fat_liquido', round(fat.liq,2),
    'ads_fatura', round(coalesce((d.j->'custos'->>'ads_real')::numeric,0) + af.v,2),
    'ads_so_ads', round(coalesce((d.j->'custos'->>'ads_real')::numeric,0),2),
    'tarifas_conta', round(coalesce((d.j->'custos'->>'tarifas_nao_repassadas')::numeric,0) - af.v - fdv.v,2),
    'afiliados_fatura', round(af.v,2),
    'frete_devolucao_fornecedor', round(fdv.v,2),
    'tem_fatura', exists(select 1 from ml_faturamento_detalhe x where x.conta_id=p_conta and x.mes_competencia=p_mes))
  from fat, d, af, fdv
$function$;
