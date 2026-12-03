-- 03/12/2026 (pedido do Tiago): comissao de afiliado (fatura do ML, categoria 'afiliados') passa a sair do
-- repasse do fornecedor da venda que a gerou (ml-ocelot-dados v32). Por isso deixa de entrar nas "tarifas extras"
-- que compoem o % de custo fixo do fechamento -- senao o fornecedor pagaria duas vezes.
-- A DRE (dre_ocelot) continua mostrando o afiliado como custo da conta: a Ocelot paga ao ML e recupera no repasse.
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
    'ads_fatura', round(coalesce((d.j->'custos'->>'ads_real')::numeric,0),2),
    'tarifas_conta', round(coalesce((d.j->'custos'->>'tarifas_nao_repassadas')::numeric,0) - af.v,2),
    'afiliados_fatura', round(af.v,2),
    'tem_fatura', exists(select 1 from ml_faturamento_detalhe x where x.conta_id=p_conta and x.mes_competencia=p_mes))
  from fat, d, af
$function$;
