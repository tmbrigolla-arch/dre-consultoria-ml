// deno test supabase/functions/ml-ocelot-alertas-preco/sugestao_test.ts
// Simulacao do preco sugerido (sugerirPreco de _shared/ocelot-margem.ts, sem folga de promocao) com tarifa e frete
// falsos, sem ML: confere a iteracao, o final ,90 e o degrau do frete gratis em R$ 79.
import { sugerirPreco } from "../_shared/ocelot-margem.ts";

const r2 = (v: number) => Math.round(v * 100) / 100;
function ctxFalso(taxaPct: number, freteAbaixo: number, freteGratis: number, repassePct: number) {
  return {
    pct: { mes: "2026-12-01", repasse: repassePct, imposto: 0, gestao: 0, ads: 0, fixo: 0 },
    contaEm: async (P: number) => {
      const comissao = r2(P * taxaPct / 100), frete = P < 79 ? freteAbaixo : freteGratis;
      const liquido = r2(P - comissao - frete);
      return { preco: P, comissao, frete, liquido, repasse_formula: r2(liquido - P * repassePct / 100) } as any;
    },
  } as any;
}
const eq = (a: unknown, b: unknown, m: string) => { if (a !== b) throw new Error(`${m}: ${a} != ${b}`); };

Deno.test("pochete: piso 8,59, taxa 18,98%, frete 6,95, repasse 20,6053%", async () => {
  const s: any = await sugerirPreco(ctxFalso(18.98, 6.95, 22, 20.6053), 8.59, 0);
  eq(s.preco, 25.9, "preco"); // 25,90 x (1 - 0,1898 - 0,206053) - 6,95 = 8,70 >= 8,59; 24,90 da 8,10
  if (s.repasse_cheio < 8.59) throw new Error("nao paga o piso");
});

Deno.test("degrau do frete gratis: o preco logo acima de 79 nao paga, sobe ate pagar", async () => {
  // piso 40: abaixo de 79 (frete 11,05) precisaria de ~ 78,90 (paga 40,55); acima, frete gratis 25 come a margem
  const s: any = await sugerirPreco(ctxFalso(11.5, 11.05, 25, 20.6053), 40, 0);
  const c = ctxFalso(11.5, 11.05, 25, 20.6053);
  if ((await c.contaEm(s.preco)).repasse_formula < 40) throw new Error("sugerido nao paga");
  if ((await c.contaEm(s.preco - 1)).repasse_formula >= 40) throw new Error("um real abaixo ainda pagaria: nao e o menor");
  eq(String(s.preco.toFixed(2)).endsWith(".90"), true, "termina em ,90");
});
