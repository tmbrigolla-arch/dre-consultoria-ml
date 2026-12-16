// Regra de quando um alerta aparece depois de uma decisao (16/12/2026, pedido do Tiago).
// Funcao pura (sem banco nem ML) para poder testar sozinha (regra_test.ts).
//
// dif_pct = (preco minimo - preco atual) / preco atual x 100. Positivo: o preco esta abaixo do minimo.
// Ultima decisao do anuncio:
//   rejeitado : esconde por 30 dias, a nao ser que a diferenca mude mais de 5 pontos percentuais
//               (ex.: rejeitou com 8% abaixo do minimo; volta se passar de 13% ou cair abaixo de 3%);
//   aprovado  : esconde enquanto o preco lido for anterior a aprovacao (a leitura do ML ainda nao pegou o preco novo);
//               depois disso, se o anuncio ainda estiver em alerta, aparece de novo;
//   falhou    : aparece, com o erro da ultima tentativa.

export const DIAS_REJEITADO = 30;
export const LIMITE_PP = 5;

export type Decisao = { item_id: string; decisao: string; criado_em: string; dif_pct: number | null; detalhe?: unknown };
export type Alerta = Record<string, unknown> & { item_id: string; preco?: unknown; preco_minimo?: unknown; preco_lido_em?: unknown };

const n = (v: unknown) => (v == null || v === "" || !isFinite(Number(v)) ? null : Number(v));

export function difPct(a: { preco?: unknown; preco_minimo?: unknown }): number | null {
  const p = n(a.preco), m = n(a.preco_minimo);
  if (p == null || m == null || p <= 0) return null;
  return Math.round(((m - p) / p) * 10000) / 100;
}

// devolve os alertas visiveis (com a ultima decisao anexada) e os escondidos (com o motivo)
export function aplicarDecisoes(alertas: Alerta[], decisoes: Decisao[], agora: Date) {
  const ultima = new Map<string, Decisao>();
  for (const d of decisoes) {
    const u = ultima.get(d.item_id);
    if (!u || new Date(d.criado_em).getTime() > new Date(u.criado_em).getTime()) ultima.set(d.item_id, d);
  }
  const visiveis: Alerta[] = [], ocultos: { item_id: string; motivo: string; desde: string }[] = [];
  for (const a of alertas) {
    const dif = difPct(a);
    const d = ultima.get(a.item_id);
    const base = { ...a, dif_pct: dif, decisao: null as unknown, voltou: null as string | null };
    if (!d) { visiveis.push(base); continue; }
    const quando = new Date(d.criado_em);
    const dias = (agora.getTime() - quando.getTime()) / 86400000;
    base.decisao = { decisao: d.decisao, em: d.criado_em, dif_pct: d.dif_pct, detalhe: d.detalhe ?? null };
    if (d.decisao === "rejeitado") {
      if (dias >= DIAS_REJEITADO) { base.voltou = `rejeitado há ${Math.floor(dias)} dias`; visiveis.push(base); continue; }
      const dRej = n(d.dif_pct);
      if (dif != null && dRej != null && Math.abs(dif - dRej) > LIMITE_PP) {
        base.voltou = `a diferença mudou de ${dRej.toFixed(1)}% para ${dif.toFixed(1)}% desde a rejeição`;
        visiveis.push(base); continue;
      }
      ocultos.push({ item_id: a.item_id, motivo: "rejeitado", desde: d.criado_em }); continue;
    }
    if (d.decisao === "aprovado") {
      const lido = a.preco_lido_em ? new Date(String(a.preco_lido_em)) : null;
      if (!lido || lido.getTime() < quando.getTime()) { ocultos.push({ item_id: a.item_id, motivo: "aprovado", desde: d.criado_em }); continue; }
    }
    visiveis.push(base);
  }
  return { visiveis, ocultos };
}

// 16/12/2026 (pedido do Tiago): a lista de ajuste de preco mostra so anuncio ATIVO que precisa de AUMENTO.
//   - status diferente de active (pausado, inativo, encerrado): fica fora; volta sozinho quando for reativado;
//   - piso_acionado com formula calculada: o preco atual ja paga o piso (senao seria abaixo_minimo), entao a sugestao
//     seria baixar ou manter o preco -- fica fora. Sem formula (sem venda de referencia) continua, e a tela confere
//     com a sugestao lida no ML.
export function precisaAumento(a: Alerta): boolean {
  if (String(a.status ?? "") !== "active") return false;
  if (a.alerta === "piso_acionado" && n(a.repasse_formula) != null) return false;
  return true;
}
