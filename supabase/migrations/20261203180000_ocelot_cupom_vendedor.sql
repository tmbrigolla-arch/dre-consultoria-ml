-- 03/12/2026 (pedido do Tiago): CUPOM do vendedor (coupon_fee do Mercado Pago = parte da Ocelot no cupom de campanha
-- do ML, ~5% do preco; nao vem no pedido, na tarifa nem na fatura) entra como custo da venda desde nov/2026: soma na
-- tarifa e sai do liquido, reduzindo o repasse do fornecedor (como promocao; o piso do produto continua valendo).
-- Gravado por ml-ocelot-vendas v13; mesma regra em ml-ocelot-dados v39.
ALTER TABLE public.ocelot_vendas_itens ADD COLUMN IF NOT EXISTS cupom_vendedor numeric;
COMMENT ON COLUMN public.ocelot_vendas_itens.cupom_vendedor IS
  'coupon_fee do Mercado Pago (parte do vendedor no cupom), rateado pelo valor do item; null = ainda nao lido';

DO $mig$
DECLARE d text; n text;
BEGIN
  d := pg_get_functiondef('public.ocelot_vendas_calc(uuid,date,date)'::regprocedure);
  n := d;
  n := replace(n, E'         coalesce(x.pack_id, x.order_id) as k\n    from ocelot_vendas_itens x',
                  E'         coalesce(x.pack_id, x.order_id) as k,\n'
               || E'         case when x.data_venda >= date ''2026-11-01'' and x.status <> ''cancelled''\n'
               || E'              then coalesce(x.cupom_vendedor, 0) else 0 end as cup\n'
               || E'    from ocelot_vendas_itens x');
  n := replace(n, E'then b3.valor_venda - coalesce(b3.taxa_ml, 0) - b3.frete_aj - b3.dev\n              else b3.vl_aj end as liq',
                  E'then b3.valor_venda - coalesce(b3.taxa_ml, 0) - b3.frete_aj - b3.dev - b3.cup\n              else b3.vl_aj - b3.cup end as liq');
  n := replace(n, E'quantidade, valor_venda, coalesce(taxa_ml, 0), frete_aj, dev, liq,',
                  E'quantidade, valor_venda, coalesce(taxa_ml, 0) + cup, frete_aj, dev, liq,');
  IF position('as cup' in n) = 0 OR position('b3.vl_aj - b3.cup' in n) = 0 OR position('b3.dev - b3.cup' in n) = 0
     OR position('coalesce(taxa_ml, 0) + cup' in n) = 0 THEN
    RAISE EXCEPTION 'ocelot_vendas_calc: texto esperado nao encontrado';
  END IF;
  EXECUTE n;
END $mig$;
