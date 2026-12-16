// ml-ocelot-alertas-preco v1 (16/12/2026) - alertas de preco da Gestao Ocelot, mostrados ao abrir a tela.
// Lista os anuncios em que a Ocelot banca ou vai bancar o piso (repasse minimo) porque o preco de venda nao paga o
// fornecedor pela formula: piso acima do proprio preco, anuncio ativo abaixo do preco minimo e piso acionado nos
// ultimos 7 dias (com quanto a Ocelot cobriu). Todo o calculo fica no banco (public.ocelot_alertas_preco, so
// service_role); esta funcao so confere login e permissao e repassa o resultado. So leitura: nao mexe em preco no ML.
//
// POST { } -> { ok, alertas: [...], resumo: { total, piso_acima_preco, abaixo_minimo, piso_acionado, cobriu_7d } }
import { adminClient, CORS, exigirUsuario, json } from "../_shared/ocelot.ts";

const OCELOT_CONTA = "30fa53d4-60c0-40f6-9832-63b4cb313797";

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ ok: false, erro: "use POST" }, 405);
  const admin = adminClient();
  // mostra custo e cobertura da Ocelot: mesma permissao do Cadastro (onde fica o piso e o preco sugerido)
  const u = await exigirUsuario(admin, req, "ocelot_cadastro");
  if (u instanceof Response) return u;
  const { data: contasUsr } = await admin.rpc("app_contas", { p_uid: u.id });
  if (contasUsr !== null && !(contasUsr || []).includes(OCELOT_CONTA)) return json({ ok: false, erro: "conta Ocelot fora do seu acesso" }, 403);
  // fornecedor (Miguel, Alan) nao ve o que a Ocelot cobre
  const { data: uf } = await admin.from("ocelot_usuario_fornecedor").select("fornecedor_id").eq("user_id", u.id).maybeSingle();
  if (uf) return json({ ok: false, erro: "sem permissao" }, 403);

  const { data, error } = await admin.rpc("ocelot_alertas_preco", { p_conta: OCELOT_CONTA });
  if (error) return json({ ok: false, erro: "nao foi possivel calcular os alertas agora" }, 500);
  const alertas = (data || []) as Array<Record<string, unknown>>;
  const conta = (t: string) => alertas.filter((a) => a.alerta === t).length;
  const cobriu = alertas.reduce((s, a) => s + Number(a.cobriu_7d || 0), 0);
  return json({
    ok: true,
    alertas,
    resumo: {
      total: alertas.length,
      piso_acima_preco: conta("piso_acima_preco"),
      abaixo_minimo: conta("abaixo_minimo"),
      piso_acionado: conta("piso_acionado"),
      cobriu_7d: Math.round(cobriu * 100) / 100,
    },
  });
});
