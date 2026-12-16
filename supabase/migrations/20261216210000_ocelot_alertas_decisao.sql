-- 16/12/2026 (pedido do Tiago): botoes Aprovar e Rejeitar nos Alertas de preco da Gestao Ocelot.
-- Historico de cada decisao sobre o preco sugerido de um alerta (ml-ocelot-alertas-preco, acoes aprovar e rejeitar):
--   aprovado  : a pessoa aprovou e o preco foi gravado no ML (ou agendado para depois da promocao);
--   rejeitado : a pessoa rejeitou; o anuncio so volta a alertar se a diferenca mudar mais de 5 pontos percentuais
--               ou depois de 30 dias (regra na edge function);
--   falhou    : a pessoa aprovou, mas o ML recusou (o erro do ML fica em detalhe).
-- dif_pct = (preco minimo - preco atual) / preco atual x 100, no momento da decisao.
-- RLS ligada e sem policy: o navegador nao le nem grava direto, so a edge function com service_role.
create table if not exists public.ocelot_alertas_decisao (
  id bigserial primary key,
  conta_id uuid not null,
  item_id text not null,
  decisao text not null check (decisao in ('aprovado', 'rejeitado', 'falhou')),
  alerta text,
  usuario_id uuid,
  preco_antes numeric(12,2),
  preco_sugerido numeric(12,2),
  preco_depois numeric(12,2),
  preco_minimo numeric(12,2),
  piso numeric(12,2),
  repasse_formula numeric(12,2),
  dif_pct numeric(8,2),
  detalhe jsonb,
  criado_em timestamptz not null default now()
);
create index if not exists ocelot_alertas_decisao_item on public.ocelot_alertas_decisao (conta_id, item_id, criado_em desc);
alter table public.ocelot_alertas_decisao enable row level security;
revoke all on table public.ocelot_alertas_decisao from anon, authenticated;
revoke all on sequence public.ocelot_alertas_decisao_id_seq from anon, authenticated;
