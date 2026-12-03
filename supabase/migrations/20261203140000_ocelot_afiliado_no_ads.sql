-- 03/12/2026 (pedido do Tiago): comissao de afiliado (fatura do ML, categoria 'afiliados') deixa de ser descontada
-- do fornecedor e passa a somar no Ads do fechamento (entra no TACoS / ads_pct do mes, rateado por todas as vendas).
-- Motivo: o ML cobra o afiliado ~2 meses depois da venda, quando o repasse daquela venda ja foi pago.
-- Sai das "tarifas extras" do % de custo fixo, para nao contar duas vezes.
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
  )
  select jsonb_build_object(
    'fat_liquido', round(fat.liq,2),
    'ads_fatura', round(coalesce((d.j->'custos'->>'ads_real')::numeric,0) + af.v,2),
    'ads_so_ads', round(coalesce((d.j->'custos'->>'ads_real')::numeric,0),2),
    'tarifas_conta', round(coalesce((d.j->'custos'->>'tarifas_nao_repassadas')::numeric,0) - af.v,2),
    'afiliados_fatura', round(af.v,2),
    'tem_fatura', exists(select 1 from ml_faturamento_detalhe x where x.conta_id=p_conta and x.mes_competencia=p_mes))
  from fat, d, af
$function$;
