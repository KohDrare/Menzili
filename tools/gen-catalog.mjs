// Génère supabase/catalogue.sql à partir des prix du site (index.html).
// À relancer après CHAQUE changement de prix :  node tools/gen-catalog.mjs
// puis exécuter supabase/catalogue.sql dans Supabase > SQL Editor.
import fs from "node:fs"; import vm from "node:vm";
const html = fs.readFileSync(new URL("../index.html", import.meta.url), "utf8");
const cut = (a, b) => { const i = html.indexOf(a), j = html.indexOf(b, i); if (i < 0 || j < 0) throw new Error("introuvable : " + a); return html.slice(i, j) };
const code = cut("const o=(l,p=0)", "/* OFFRES en grand") + "\n" + cut("const ATL={", "/* petits visuels");
const ctx = {}; vm.createContext(ctx); vm.runInContext(code + "\nthis.MENU=MENU;this.ATL=ATL;", ctx);
const r2 = n => Math.round(n * 100) / 100;
const items = {};
for (const c of ctx.MENU) for (const it of c.items) {
  const g = {}; for (const gr of it.groups || []) { g[gr.id] = {}; for (const op of gr.options) g[gr.id][op.label] = r2(op.price || 0) }
  items[it.id] = { p: r2(it.price), g };
}
const A = ctx.ATL, map = k => Object.fromEntries(A[k].map(x => [x.id, r2(x.price || 0)]));
const atl = { base: map("base"), viande: { ...map("viande"), ...map("froid") }, crud: map("crud"), sauces: map("sauces"), supps: map("supps") };
const solo = {}; A.boisson.forEach(x => solo["ab-" + x.id] = r2(x.price)); A.extras.forEach(x => solo["ax-" + x.id] = r2(x.price));
const cat = { v: new Date().toISOString().slice(0, 10), items, atl, solo };
const json = JSON.stringify(cat).replace(/'/g, "''");
const sql = `-- =====================================================================
--  Menzïli — catalogue des prix (GÉNÉRÉ par tools/gen-catalog.mjs, ne pas modifier à la main)
--  À ré-exécuter dans Supabase > SQL Editor après chaque changement de prix sur le site.
-- =====================================================================
create or replace function public.menu_catalog() returns jsonb
language sql immutable set search_path = public as $cat$
  select '${json}'::jsonb
$cat$;
revoke all on function public.menu_catalog() from public, anon, authenticated;
`;
fs.writeFileSync(new URL("../supabase/catalogue.sql", import.meta.url), sql);
console.log("catalogue.sql :", Object.keys(items).length, "articles,", Object.keys(solo).length, "boissons/extras de l'Atelier,", (sql.length / 1024).toFixed(1), "Ko");
