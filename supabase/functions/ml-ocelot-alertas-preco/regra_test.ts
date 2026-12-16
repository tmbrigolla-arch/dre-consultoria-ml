// deno test supabase/functions/ml-ocelot-alertas-preco/regra_test.ts
import { aplicarDecisoes, difPct, precisaAumento } from "./regra.ts";

const eq = (a: unknown, b: unknown, msg: string) => { if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`${msg}: ${JSON.stringify(a)} != ${JSON.stringify(b)}`); };
const agora = new Date("2026-12-16T20:00:00Z");
const dias = (n: number) => new Date(agora.getTime() - n * 86400000).toISOString();
const al = (id: string, preco: number, minimo: number, lido = dias(0.1)) => ({ item_id: id, preco, preco_minimo: minimo, preco_lido_em: lido });

Deno.test("dif_pct", () => {
  eq(difPct({ preco: 50, preco_minimo: 55 }), 10, "10% abaixo");
  eq(difPct({ preco: 0, preco_minimo: 55 }), null, "preco zero");
  eq(difPct({ preco: 50, preco_minimo: null }), null, "sem minimo");
});

Deno.test("sem decisao aparece", () => {
  const r = aplicarDecisoes([al("MLB1", 50, 55)], [], agora);
  eq(r.visiveis.length, 1, "visivel"); eq(r.ocultos.length, 0, "ocultos");
});

Deno.test("rejeitado some e volta com mudanca acima de 5 pp ou depois de 30 dias", () => {
  const rej = (id: string, d: number, dif: number) => ({ item_id: id, decisao: "rejeitado", criado_em: dias(d), dif_pct: dif });
  const r = aplicarDecisoes(
    [al("MLB1", 50, 55), al("MLB2", 50, 58), al("MLB3", 50, 55), al("MLB4", 50, 52), al("MLB5", 50, 57.5)],
    [rej("MLB1", 3, 10), rej("MLB2", 3, 10), rej("MLB3", 30, 10), rej("MLB4", 29.9, 10), rej("MLB5", 1, 10)],
    agora,
  );
  eq(r.visiveis.map((a) => a.item_id), ["MLB2", "MLB3", "MLB4"], "visiveis");
  eq(r.ocultos.map((o) => o.item_id), ["MLB1", "MLB5"], "ocultos (mudanca de 0 e de 5 pp exatos)");
  eq(r.visiveis[0].voltou, "a diferença mudou de 10.0% para 16.0% desde a rejeição", "motivo MLB2");
  eq(r.visiveis[1].voltou, "rejeitado há 30 dias", "motivo MLB3");
});

Deno.test("aprovado some ate a leitura do preco ser posterior a aprovacao", () => {
  const apr = { item_id: "MLB1", decisao: "aprovado", criado_em: dias(0.05), dif_pct: 10 };
  eq(aplicarDecisoes([al("MLB1", 50, 55, dias(0.1))], [apr], agora).ocultos.length, 1, "leitura antiga: oculto");
  eq(aplicarDecisoes([al("MLB1", 50, 55, dias(0.01))], [apr], agora).visiveis.length, 1, "leitura nova e ainda em alerta: volta");
});

Deno.test("vale a ultima decisao; falhou aparece", () => {
  const d = [
    { item_id: "MLB1", decisao: "rejeitado", criado_em: dias(2), dif_pct: 10 },
    { item_id: "MLB1", decisao: "falhou", criado_em: dias(1), dif_pct: 10, detalhe: { erro: "x" } },
  ];
  const r = aplicarDecisoes([al("MLB1", 50, 55)], d, agora);
  eq(r.visiveis.length, 1, "falhou e a ultima: aparece");
  eq((r.visiveis[0].decisao as any).decisao, "falhou", "decisao anexada");
});

Deno.test("so anuncio ativo que precisa de aumento", () => {
  const x = (status: string, alerta: string, repasse_formula: number | null) => ({ item_id: "MLB1", status, alerta, repasse_formula });
  eq(precisaAumento(x("active", "abaixo_minimo", 30)), true, "ativo abaixo do minimo");
  eq(precisaAumento(x("active", "piso_acima_preco", 30)), true, "ativo com piso acima do preco");
  eq(precisaAumento(x("inactive", "abaixo_minimo", 30)), false, "inativo");
  eq(precisaAumento(x("paused", "piso_acionado", null)), false, "pausado");
  eq(precisaAumento(x("active", "piso_acionado", 45)), false, "preco atual ja paga");
  eq(precisaAumento(x("active", "piso_acionado", null)), true, "sem formula: tela confere");
});
