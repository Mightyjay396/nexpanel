import { useEffect, useMemo, useState } from "react";
import { Languages } from "lucide-react";
import { api } from "./api";
import { Input, cx, useToast } from "./ui";
import { NAMES } from "./pages/VodAudio";

/* Audio languages > step 2: categories that already hold one language ("Action FR", "EN | Action"). The language is
   found in each name, the admin corrects it; categories of the same name are linked ("Action [FR]", "Action [EN]") and
   their titles stay as they are, in that language */
const norm = (s) => (s || "").toLowerCase().normalize("NFD").replace(/[^a-z0-9]+/g, "");
const bname = (s) => (s || "").replace(/ \[[^\]]*\]$/, "");
// a category to link: not linked yet and given a language, or linked and given another language or name
const changed = (r, s) => !!s?.lang && (!r.linked || s.lang !== r.lang || norm(s.base) !== r.norm);

function plan(rows, sel, data) {
  const langs = data?.langs || [];
  const tag = (l) => langs.find((x) => x.code === l)?.tag || l.toUpperCase();
  const ord = (l) => { const i = langs.findIndex((x) => x.code === l); return i < 0 ? 50 : i; };
  const groups = {};
  rows.forEach((r, i) => {
    const s = sel[r.id];
    if (!changed(r, s)) return;
    const k = `${r.kind}|${norm(s.base)}`;
    (groups[k] = groups[k] || []).push({ ...r, ...s, i });
  });
  const out = {};
  Object.entries(groups).forEach(([k, g]) => {
    const [kind, nb] = k.split("|");
    const old = (data?.linked || []).find((c) => c.kind === kind && c.norm === nb && !g.some((r) => r.id === c.id));
    g.sort((a, b) => (b.lang === data?.base) - (a.lang === data?.base) || ord(a.lang) - ord(b.lang) || a.i - b.i);
    const head = old ? { name: old.name, lang: old.lang, base: bname(old.name) } : g[0];
    const seen = { [head.lang]: old ? old.name : `${head.base} [${tag(head.lang)}]` };
    g.forEach((r) => {
      const name = `${head.base} [${tag(r.lang)}]`;
      if (r === head) out[r.id] = { name, note: g.length > 1 ? "others follow it" : "" };
      else if (seen[r.lang]) out[r.id] = { name: seen[r.lang], note: "merged into it" };
      else { seen[r.lang] = name; out[r.id] = { name, note: `linked to ${old ? old.name : seen[head.lang]}` }; }
    });
  });
  return { out, groups: Object.keys(groups).length };
}

function Row({ r, s, p, langs, set }) {
  const ch = changed(r, s);
  return (
    <div className={cx("grid grid-cols-2 sm:grid-cols-[1fr_9rem_10rem_1fr] gap-2 items-center rounded-md border px-3 py-2", ch ? "border-blue-500/40 bg-blue-600/10" : "border-white/10")} data-testid={`lang-import-row-${r.id}`}>
      <span className="col-span-2 sm:col-span-1 text-xs text-slate-200 truncate" title={r.name}>{r.name} <span className="text-[10px] font-mono text-slate-500">{r.kind === "movie" ? "movies" : "series"} · {r.titles}</span></span>
      <select value={s?.lang || ""} onChange={(e) => set({ ...s, lang: e.target.value })} className="bg-slate-900 border border-slate-700 rounded px-2 py-1 text-xs" data-testid={`lang-import-lang-${r.id}`}>
        {!r.linked && <option value="">No language</option>}
        {langs.map((c) => <option key={c} value={c}>{NAMES[c] || c.toUpperCase()}</option>)}
      </select>
      <Input value={s?.base || ""} disabled={!s?.lang} onChange={(e) => set({ ...s, base: e.target.value })} placeholder="Name without the language" data-testid={`lang-import-base-${r.id}`} />
      <span className="col-span-2 sm:col-span-1 text-[11px] font-mono truncate" data-testid={`lang-import-new-${r.id}`}>
        {p ? <><span className="text-emerald-300">{p.name}</span> <span className="text-slate-500">{p.note}</span></> : <span className="text-slate-600">{r.linked ? "already linked" : "unchanged"}</span>}
      </span>
    </div>
  );
}

// the categories not linked yet and the language each one is given (the one found in its name, the admin corrects it)
export function useLangCats(open) {
  const toast = useToast();
  const [data, setData] = useState(null);
  const [sel, setSel] = useState({});
  const load = () => api("/admin/vod_audio/import").then((d) => {
    setData(d);
    setSel(Object.fromEntries(d.categories.map((c) => [c.id, { lang: c.lang, base: c.base }])));
  }).catch((e) => toast(e.message, "err"));
  useEffect(() => { if (open) load(); // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open]);
  const rows = data?.categories || [];
  const langs = useMemo(() => [...new Set([...(data?.langs || []).map((l) => l.code), ...rows.map((r) => r.lang).filter(Boolean), ...Object.keys(NAMES)])], [data, rows]);
  const { out, groups } = useMemo(() => plan(rows, sel, data), [rows, sel, data]);
  const picked = rows.filter((r) => changed(r, sel[r.id]));
  const submit = async () => {
    if (!picked.length) return null;
    const r = await api("/admin/vod_audio/import", { method: "POST", body: { items: picked.map((x) => ({ id: x.id, ...sel[x.id] })) } });
    load();
    return r;
  };
  return { data, rows, sel, setSel, langs, out, groups, picked, submit };
}

export function LangCatsMap({ m }) {
  const [find, setFind] = useState("");
  const f = norm(find);
  // every category: those to link first, then those found with a language, then the others
  const rank = (r) => (changed(r, m.sel[r.id]) ? 0 : r.lang && !r.linked ? 1 : r.linked ? 3 : 2);
  const shown = m.rows.filter((r) => !f || norm(r.name).includes(f)).map((r, i) => ({ r, i })).sort((a, b) => rank(a.r) - rank(b.r) || a.i - b.i).map((x) => x.r);
  return (
    <div className="space-y-2">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <span className="flex items-center gap-1.5 text-[11px] text-slate-300" data-testid="lang-import-summary">
          <Languages className="w-3.5 h-3.5" />{m.picked.length} categories to link · {m.picked.reduce((n, r) => n + (r.titles || 0), 0)} titles
        </span>
        <span className="w-48"><Input value={find} onChange={(e) => setFind(e.target.value)} placeholder={`Search ${m.rows.length} categories`} data-testid="lang-import-search" /></span>
      </div>
      <div className="space-y-1.5 max-h-[45vh] overflow-y-auto pr-1" data-testid="lang-import-list">
        {!m.data && <p className="text-[11px] text-slate-500">Loading…</p>}
        {m.data && !shown.length && <p className="text-[11px] text-slate-500" data-testid="lang-import-empty">No category matches.</p>}
        {shown.map((r) => <Row key={r.id} r={r} s={m.sel[r.id]} p={m.out[r.id]} langs={m.langs} set={(v) => m.setSel({ ...m.sel, [r.id]: v })} />)}
      </div>
    </div>
  );
}
