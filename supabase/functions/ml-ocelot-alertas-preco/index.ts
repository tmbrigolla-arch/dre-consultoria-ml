// ml-ocelot-alertas-preco v2 (16/12/2026) - alertas de preco da Gestao Ocelot, mostrados ao abrir a tela.
// v1: lista os anuncios em que a Ocelot banca ou vai bancar o piso (repasse minimo) porque o preco de venda nao paga
//     o fornecedor pela formula (calculo no banco: public.ocelot_alertas_preco, so service_role).
// v2 (pedido do Tiago): preco sugerido em cada alerta e botoes Aprovar e Rejeitar.
//   sugerir  : menor preco terminado em ,90 em que a formula (liquido - repasse% x preco) paga o piso ou o repasse
//              minimo do anuncio (o mesmo do alerta: anuncio, senao SKU, senao a regra de R$ 40), com a tarifa real
//              do ML para o tipo e a categoria do anuncio e o frete gratis acima de R$ 79 (mesma conta do Cadastro:
//              _shared/ocelot-margem.ts, sem a folga de promocao). Devolve a conta que levou ao numero.
//   aprovar  : confere de novo o preco no ML e refaz a sugestao; se algo mudou desde o calculo, nao aplica e devolve
//              o numero novo. Se bateu, grava pelo ml-ocelot-preco (acao efetivar, com o login da propria pessoa:
//              trava de faixa, promocao, variacoes, releitura e ocelot_precos_log). Precisa de alterar_ml.
//   rejeitar : o anuncio some dos alertas e so volta se a diferenca mudar mais de 5 pontos percentuais ou depois de
//              30 dias (regra.ts).
//   Toda decisao fica em ocelot_alertas_decisao (quem, quando, preco antes e depois, resposta do ML).
//
// POST { }                                   -> { ok, alertas, ocultos, resumo }
// POST { acao:"sugerir", item_ids:[...] }    -> { ok, itens: { MLB...: { preco, preco_base, alvo, alvo_origem, conta } } }
// POST { acao:"aprovar", item_id, preco, preco_base, promocao?, forcar_faixa? }
// POST { acao:"rejeitar", item_id, preco_sugerido? }
import { adminClient, CORS, exigirUsuario, json } from "../_shared/ocelot.ts";
import { contextoMargem, sugerirPreco } from "../_shared/ocelot-margem.ts";
import { aplicarDecisoes, difPct, precisaAumento } from "./regra.ts";

const OCELOT_CONTA = "30fa53d4-60c0-40f6-9832-63b4cb313797";
const MAX_SUGERIR = 8;
const r2 = (v: number) => Math.round(v * 100) / 100;
const num = (v: unknown) => (v == null || v === "" || !isFinite(Number(v)) ? null : Number(v));
const ORIGEM: Record<string, string> = { anuncio: "repasse mínimo do anúncio", sku: "repasse mínimo do SKU", regra: "piso padrão de R$ 40" };

async function emLotes<T>(lista: T[], n: number, fn: (x: T) => Promise<void>) {
  for (let i = 0; i < lista.length; i += n) await Promise.all(lista.slice(i, i + n).map(fn));
}

// login + permissao + conta Ocelot + nao ser fornecedor (Miguel, Alan nao veem o que a Ocelot cobre)
async function acesso(admin: any, req: Request, chave: string) {
  const u = await exigirUsuario(admin, req, chave);
  if (u instanceof Response) return u;
  const { data: contasUsr } = await admin.rpc("app_contas", { p_uid: u.id });
  if (contasUsr !== null && !(contasUsr || []).includes(OCELOT_CONTA)) return json({ ok: false, erro: "conta Ocelot fora do seu acesso" }, 403);
  const { data: uf } = await admin.from("ocelot_usuario_fornecedor").select("fornecedor_id").eq("user_id", u.id).maybeSingle();
  if (uf) return json({ ok: false, erro: "sem permissao" }, 403);
  return u;
}

async function alertas(admin: any): Promise<Array<Record<string, any>> | null> {
  const { data, error } = await admin.rpc("ocelot_alertas_preco", { p_conta: OCELOT_CONTA });
  return error ? null : (data || []);
}

// preco sugerido de um anuncio em alerta, com a conta que levou ao numero
async function sugestao(admin: any, a: Record<string, any>) {
  const alvo = num(a.piso);
  if (alvo == null || alvo <= 0) return { erro: "anúncio sem piso nem repasse mínimo: não precisa de sugestão" };
  const ctx0 = await contextoMargem(admin, OCELOT_CONTA, a.item_id);
  // 16/12/2026 (pedido do Tiago): anuncio pausado/inativo no ML nao entra no ajuste de preco (o status do banco vem
  // da leitura semanal e fica velho; vale o lido agora). Volta para a lista quando for reativado.
  if (ctx0.status && ctx0.status !== "active") return { inativo: true, status: ctx0.status, erro: `anúncio ${ctx0.status} no ML` };
  // abaixo de R$ 79 o Cadastro usa um frete de referencia fixo (R$ 11,05); aqui vale o frete real das vendas deste
  // anuncio (frete_ref do alerta, mediana das vendas de 1 unidade abaixo de R$ 79), quando o alerta tem. De R$ 79 para
  // cima fica o frete gratis lido no ML para o anuncio.
  const freteBaixo = num(a.preco) != null && Number(a.preco) < 79 ? num(a.frete_ref) : null;
  const ctx = freteBaixo == null ? ctx0 : {
    ...ctx0,
    contaEm: async (P: number, parteMl = 0) => {
      const m = await ctx0.contaEm(P, parteMl);
      if (P >= 79 || m.comissao == null || ctx0.pct.repasse == null) return m;
      const liquido = r2(P - m.comissao - freteBaixo);
      return { ...m, frete: freteBaixo, liquido, repasse_formula: r2(liquido - P * ctx0.pct.repasse / 100) };
    },
  };
  const s: any = await sugerirPreco(ctx, alvo, 0);
  if (s.erro) return { erro: s.erro };
  const linha = async (P: number) => {
    const m = await ctx.contaEm(r2(P));
    const ret = ctx.pct.repasse == null ? null : r2(P * ctx.pct.repasse / 100);
    return {
      preco: r2(P), tarifa_ml: m.comissao, tarifa_pct: m.comissao != null && P ? r2(m.comissao / P * 100) : null,
      frete: m.frete, liquido: m.liquido, retencao_ocelot: ret, repasse_formula: m.repasse_formula ?? null,
      sobra: m.repasse_formula != null ? r2(m.repasse_formula - alvo) : null,
    };
  };
  const pAtual = num(ctx.preco_atual);
  return {
    preco: s.preco, preco_base: pAtual, alvo, alvo_origem: a.piso_origem, alvo_texto: ORIGEM[a.piso_origem] || "piso",
    // o preco atual ja paga (ex.: piso acionado na semana, preco ja corrigido): nao sugere baixar preco
    ja_paga: pAtual != null && s.preco <= pAtual,
    frete_abaixo_79: freteBaixo ?? 11.05, frete_abaixo_79_origem: freteBaixo != null ? "vendas" : "padrao",
    piso_cadastro_hoje: ctx.piso, repasse_pct: ctx.pct.repasse, tipo: ctx.tipo,
    conta: { sugerido: await linha(s.preco), atual: pAtual != null ? await linha(pAtual) : null },
  };
}

async function registrar(admin: any, uid: string, a: Record<string, any>, decisao: string, extra: Record<string, unknown>) {
  const { error } = await admin.from("ocelot_alertas_decisao").insert({
    conta_id: OCELOT_CONTA, item_id: a.item_id, decisao, alerta: a.alerta ?? null, usuario_id: uid,
    preco_minimo: num(a.preco_minimo), piso: num(a.piso), repasse_formula: num(a.repasse_formula), dif_pct: difPct(a),
    ...extra,
  });
  return error ? error.message : null;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ ok: false, erro: "use POST" }, 405);
  const admin = adminClient();
  let body: any = {};
  try { body = await req.json(); } catch (_) { /* vazio */ }
  const acao = String(body.acao || "listar");

  if (acao === "listar") {
    // mostra custo e cobertura da Ocelot: mesma permissao do Cadastro (onde fica o piso e o preco sugerido)
    const u = await acesso(admin, req, "ocelot_cadastro");
    if (u instanceof Response) return u;
    const lista = await alertas(admin);
    if (!lista) return json({ ok: false, erro: "nao foi possivel calcular os alertas agora" }, 500);
    const desde = new Date(Date.now() - 60 * 86400000).toISOString();
    const { data: dec } = await admin.from("ocelot_alertas_decisao").select("item_id, decisao, criado_em, dif_pct, detalhe")
      .eq("conta_id", OCELOT_CONTA).gte("criado_em", desde).order("criado_em", { ascending: false }).limit(2000);
    const { visiveis, ocultos } = aplicarDecisoes((lista as any[]).filter(precisaAumento), (dec || []) as any, new Date());
    const conta = (t: string) => visiveis.filter((a) => a.alerta === t).length;
    const cobriu = visiveis.reduce((s, a) => s + Number(a.cobriu_7d || 0), 0);
    return json({
      ok: true, alertas: visiveis, ocultos,
      resumo: {
        total: visiveis.length, piso_acima_preco: conta("piso_acima_preco"), abaixo_minimo: conta("abaixo_minimo"),
        piso_acionado: conta("piso_acionado"), cobriu_7d: r2(cobriu),
        rejeitados: ocultos.filter((o) => o.motivo === "rejeitado").length,
        aprovados: ocultos.filter((o) => o.motivo === "aprovado").length,
      },
    });
  }

  if (acao === "sugerir") {
    const u = await acesso(admin, req, "ocelot_cadastro");
    if (u instanceof Response) return u;
    const ids = Array.from(new Set<string>((Array.isArray(body.item_ids) ? body.item_ids : []).map((x: any) => String(x).trim().toUpperCase())))
      .filter((x) => /^MLB\d+$/.test(x)).slice(0, MAX_SUGERIR);
    const lista = await alertas(admin);
    if (!lista) return json({ ok: false, erro: "nao foi possivel calcular os alertas agora" }, 500);
    const porId = new Map(lista.map((a) => [String(a.item_id), a]));
    const itens: Record<string, any> = {};
    await emLotes(ids, 4, async (id: string) => {
      const a = porId.get(id);
      if (!a) { itens[id] = { erro: "o anúncio não está mais em alerta" }; return; }
      try { itens[id] = await sugestao(admin, a); } catch (e) { itens[id] = { erro: String((e as Error).message || e) }; }
    });
    return json({ ok: true, itens });
  }

  if (acao === "aprovar") {
    // muda preco no ML: precisa de alterar_ml (a mesma do Efetivar preço e da troca de SKU) alem de ver os alertas
    const u = await acesso(admin, req, "alterar_ml");
    if (u instanceof Response) return u;
    const { data: veAlertas } = await admin.rpc("app_pode", { p_uid: u.id, p_chave: "ocelot_cadastro" });
    if (veAlertas !== true) return json({ ok: false, erro: "sem permissao" }, 403);
    const itemId = String(body.item_id || "").trim().toUpperCase();
    const preco = r2(Number(body.preco)), base = num(body.preco_base);
    if (!/^MLB\d+$/.test(itemId)) return json({ ok: false, erro: "item_id invalido" }, 400);
    if (!(preco >= 5 && preco <= 100000) || base == null) return json({ ok: false, erro: "preco invalido" }, 400);
    const lista = await alertas(admin);
    if (!lista) return json({ ok: false, erro: "nao foi possivel calcular os alertas agora" }, 500);
    const a = lista.find((x) => x.item_id === itemId);
    if (!a) return json({ ok: false, mudou: true, erro: "o anúncio não está mais em alerta; atualize a tela" }, 409);
    // confere de novo, antes de mudar: preco no ML e sugestao (tarifa, frete, piso podem ter mudado)
    const s: any = await sugestao(admin, a);
    if (s.inativo) return json({ ok: false, mudou: true, sugestao: s, erro: "anúncio pausado ou inativo no ML: reative para ajustar o preço; nada foi alterado" }, 409);
    if (s.erro) return json({ ok: false, erro: s.erro }, 502);
    if (s.ja_paga) return json({ ok: false, mudou: true, sugestao: s, erro: "o preço atual já paga o piso pela fórmula; nada foi alterado" }, 409);
    if (s.preco_base == null || Math.abs(s.preco_base - base) >= 0.01)
      return json({ ok: false, mudou: true, sugestao: s, erro: `o preço no ML mudou desde o cálculo (era R$ ${base.toFixed(2)}, agora R$ ${s.preco_base == null ? "?" : s.preco_base.toFixed(2)}); nada foi alterado` }, 409);
    if (Math.abs(s.preco - preco) >= 0.01)
      return json({ ok: false, mudou: true, sugestao: s, erro: `a sugestão mudou desde o cálculo (agora R$ ${s.preco.toFixed(2)}); nada foi alterado` }, 409);

    // grava pelo ml-ocelot-preco (efetivar), com o login da propria pessoa
    const promocao = body.promocao === "remover" || body.promocao === "manter" ? body.promocao : undefined;
    let st = 0, r: any = {};
    try {
      const resp = await fetch(`${Deno.env.get("SUPABASE_URL")}/functions/v1/ml-ocelot-preco`, {
        method: "POST",
        headers: { "Content-Type": "application/json", Authorization: req.headers.get("Authorization") || "" },
        body: JSON.stringify({ acao: "efetivar", item_id: itemId, preco, promocao, forcar_faixa: body.forcar_faixa === true }),
      });
      st = resp.status;
      try { r = await resp.json(); } catch (_) { r = {}; }
    } catch (e) { st = 502; r = { ok: false, erro: `não consegui chamar a gravação de preço (${String((e as Error).message || e)})` }; }

    // em promocao sem escolha, ou fora da faixa segura sem confirmar: a tela pergunta; ainda nao e decisao
    if (st === 409 && r.em_promocao) return json({ ok: false, em_promocao: true, promocoes: r.promocoes || [], erro: r.erro }, 409);
    if (st === 400 && /faixa segura/.test(String(r.erro || ""))) return json({ ok: false, fora_faixa: true, erro: r.erro }, 400);

    const calculo = { alvo: s.alvo, alvo_origem: s.alvo_origem, conta: s.conta.sugerido, repasse_pct: s.repasse_pct };
    if (r.ok && r.agendado) {
      const err = await registrar(admin, u.id, a, "aprovado", {
        preco_antes: num(r.antes?.tabela), preco_sugerido: preco, preco_depois: null,
        detalhe: { agendado: r.agendado, calculo },
      });
      return json({ ok: true, agendado: r.agendado, aviso: err ? `preço agendado, mas o histórico não gravou (${err})` : null });
    }
    if (r.ok) {
      const err = await registrar(admin, u.id, a, "aprovado", {
        preco_antes: num(r.antes?.tabela), preco_sugerido: preco, preco_depois: num(r.depois?.tabela),
        detalhe: { aviso: r.aviso || null, promocoes_removidas: r.promocoes_removidas || [], calculo },
      });
      return json({ ok: true, antes: r.antes?.tabela ?? null, depois: r.depois?.tabela ?? null, aviso: r.aviso || (err ? `o histórico não gravou (${err})` : null) });
    }
    const erro = String(r.erro || r.error || `erro ${st}`);
    await registrar(admin, u.id, a, "falhou", { preco_antes: base, preco_sugerido: preco, detalhe: { http: st, erro, calculo } });
    return json({ ok: false, erro }, st >= 400 ? st : 502);
  }

  if (acao === "rejeitar") {
    const u = await acesso(admin, req, "ocelot_cadastro");
    if (u instanceof Response) return u;
    const itemId = String(body.item_id || "").trim().toUpperCase();
    if (!/^MLB\d+$/.test(itemId)) return json({ ok: false, erro: "item_id invalido" }, 400);
    const lista = await alertas(admin);
    if (!lista) return json({ ok: false, erro: "nao foi possivel calcular os alertas agora" }, 500);
    const a = lista.find((x) => x.item_id === itemId);
    if (!a) return json({ ok: false, erro: "o anúncio não está mais em alerta; atualize a tela" }, 409);
    const sug = num(body.preco_sugerido);
    const err = await registrar(admin, u.id, a, "rejeitado", {
      preco_antes: num(a.preco), preco_sugerido: sug != null ? r2(sug) : null,
      detalhe: { preco_lido_em: a.preco_lido_em ?? null },
    });
    if (err) return json({ ok: false, erro: `não gravou a rejeição (${err})` }, 500);
    return json({ ok: true, dif_pct: difPct(a) });
  }

  return json({ ok: false, erro: "acao invalida" }, 400);
});
