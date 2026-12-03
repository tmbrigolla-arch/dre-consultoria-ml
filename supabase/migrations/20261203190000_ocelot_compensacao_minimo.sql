-- 03/12/2026 (pedido do Tiago): COMPENSACAO DO MINIMO, desde as vendas de dez/2026, por fornecedor (Miguel/Alan) e mes.
-- O que a Ocelot banca de piso (minimo - formula, nas vendas pagas pelo minimo) e abatido do que o fornecedor recebeu
-- acima do minimo nas outras vendas do mes (formula - minimo), ate o limite desse excedente, rateado pelo excedente de
-- cada venda. So aplica quando a janela (p_de..p_ate) cobre o mes inteiro (ou o mes em aberto ate hoje).
-- Mesma regra em ml-ocelot-dados v40.
DO $mig$
DECLARE d text; n text;
BEGIN
  d := pg_get_functiondef('public.ocelot_vendas_calc(uuid,date,date)'::regprocedure);
  n := d;
  n := replace(n, E'    from venda5\n),\ncancelado as (',
E'    from venda5\n),\n'
|| E'venda7 as (\n'
|| E'  select venda6.*,\n'
|| E'         case when origem_f = ''formula_piso'' then cmv_f - cmv_bruto else 0 end as perda_c,\n'
|| E'         case when origem_f = ''formula'' and piso_un is not null and custo_manual is null and efetivo > 0\n'
|| E'                   and unit_bruto > piso_un\n'
|| E'              then greatest(0, cmv_f - piso_un * (case when quantidade > 0 then quantidade else 1 end)) else 0 end as exc_c,\n'
|| E'         (mes >= date ''2026-12-01'' and resp in (''miguel'', ''alan'') and origem_f in (''formula'', ''formula_piso'')\n'
|| E'          and p_de <= mes\n'
|| E'          and (p_ate >= (mes + interval ''1 month'' - interval ''1 day'')::date or p_ate >= current_date)) as comp_ok\n'
|| E'    from venda6\n'
|| E'),\n'
|| E'venda8 as (\n'
|| E'  select venda7.*,\n'
|| E'         case when comp_ok and sum(exc_c) over wc > 0\n'
|| E'              then round(least(sum(perda_c) over wc, sum(exc_c) over wc) * exc_c / sum(exc_c) over wc, 2)\n'
|| E'              else 0 end as comp_c\n'
|| E'    from venda7\n'
|| E'  window wc as (partition by resp, mes, comp_ok)\n'
|| E'),\n'
|| E'cancelado as (');
  n := replace(n, E'       cmv_f, origem_f, imp_v, ads_v, fixo_v, liq - cmv_f - imp_v - ads_v - fixo_v,\n       resp, cobriu\n  from venda6\n',
                  E'       cmv_f - comp_c, origem_f, imp_v, ads_v, fixo_v, liq - (cmv_f - comp_c) - imp_v - ads_v - fixo_v,\n       resp, cobriu\n  from venda8\n');
  IF position('venda8 as' in n) = 0 OR position('from venda8' in n) = 0 OR position('cmv_f - comp_c, origem_f' in n) = 0 THEN
    RAISE EXCEPTION 'ocelot_vendas_calc: texto esperado nao encontrado';
  END IF;
  EXECUTE n;
END $mig$;
