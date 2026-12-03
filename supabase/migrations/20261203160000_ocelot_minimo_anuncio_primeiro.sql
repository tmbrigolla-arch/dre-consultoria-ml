-- 03/12/2026 (pedido do Tiago): repasse minimo cadastrado no ANUNCIO passa a valer antes do minimo do SKU.
-- Motivo: anuncios diferentes com o mesmo SKU no ML (ex.: banco de 60cm com o SKU 00121 do banco de 1,80m, cuba azul
-- MLB5661674408 no SKU 00004) herdavam o minimo errado. Valor 0 no anuncio = sem minimo (repasse pela formula,
-- so nunca negativo). Mesma regra em ml-ocelot-dados v37 e ml-ocelot-preco.
ALTER TABLE public.ocelot_repasse_minimo DROP CONSTRAINT ocelot_repasse_minimo_valor_check;
ALTER TABLE public.ocelot_repasse_minimo ADD CONSTRAINT ocelot_repasse_minimo_valor_check CHECK (valor >= 0);
DO $mig$
DECLARE d text; n text;
BEGIN
  d := pg_get_functiondef('public.ocelot_vendas_calc'::regproc);
  n := replace(d, 'h.tipo = ''sku'' and h.chave = nullif(s.sku, '''')', '#SKU#');
  n := replace(n, 'h.tipo = ''mlb'' and h.chave = b3.item_id', 'h.tipo = ''sku'' and h.chave = nullif(s.sku, '''')');
  n := replace(n, '#SKU#', 'h.tipo = ''mlb'' and h.chave = b3.item_id');
  IF n = d THEN RAISE EXCEPTION 'trecho de ocelot_vendas_calc nao encontrado'; END IF;
  EXECUTE n;
END $mig$;
