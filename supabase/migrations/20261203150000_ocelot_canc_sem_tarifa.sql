-- 03/12/2026 (pedido do Tiago): venda cancelada desde nov/2026 nao leva a tarifa de venda que ainda esta na fatura
-- (o ML sempre estorna, as vezes semanas depois). So o frete que ficou cobrado conta. Mesma regra da
-- ml-ocelot-dados v36. Edita so a linha do CTE "cancelado" da definicao atual de ocelot_vendas_calc.
DO $mig$
DECLARE d text; n text;
BEGIN
  d := pg_get_functiondef('public.ocelot_vendas_calc'::regproc);
  n := replace(d, 'case when tem_canc then round(canc_tx * share, 2) else 0 end as tx',
                  'case when tem_canc and b4.mes < date ''2026-11-01'' then round(canc_tx * share, 2) else 0 end as tx');
  IF n = d THEN RAISE EXCEPTION 'trecho de ocelot_vendas_calc nao encontrado'; END IF;
  EXECUTE n;
END $mig$;
