import { useEffect, useState } from "react";
import { useSearchParams } from "react-router-dom";
import { ChevronLeft, ChevronRight, X } from "lucide-react";
import { api } from "./api";
import { IconBtn, Input, Select, cx } from "./ui";

/* XUI-style list tools: "Show N entries", pager, date range, searchable pickers */

/* a list's search, filters, page, page size and sort kept in the address: a refresh (or a shared link) opens it as it
   was. prefix: a second list on the same page keeps its own keys; plain: keys also read without the prefix (links) */
export function useUrlList(keys, { prefix = "", per: perDefault = 50, sort: sortDefault = null, plain = [] } = {}) {
  const [sp, setSp] = useSearchParams();
  const get = (k) => sp.get(prefix + k) || (prefix && plain.includes(k) ? sp.get(k) : null);
  const [q, setQ] = useState(() => get("q") || "");
  const [fv, setFv] = useState(() => Object.fromEntries(keys.map((k) => [k, get(k)]).filter(([, v]) => v)));
  const [page, setPage] = useState(() => Math.max(1, Number(get("page")) || 1));
  const [per, setPer] = useState(() => Number(get("per")) || perDefault);
  const [sort, setSort] = useState(() => {
    const [key, dir] = (get("sort") || "").split(":");
    return key ? { key, dir: dir === "desc" ? "desc" : "asc" } : sortDefault;
  });
  const sig = JSON.stringify([q, keys.map((k) => fv[k] ?? ""), page, per, sort]);
  useEffect(() => {
    const cur = new URLSearchParams(window.location.search);
    const n = new URLSearchParams(cur);
    const put = (k, v) => (v || v === 0 ? n.set(prefix + k, String(v)) : n.delete(prefix + k));
    put("q", q);
    keys.forEach((k) => put(k, fv[k]));
    put("page", page > 1 ? page : "");
    put("per", per !== perDefault ? per : "");
    put("sort", sort && JSON.stringify(sort) !== JSON.stringify(sortDefault) ? `${sort.key}:${sort.dir}` : "");
    if (n.toString() !== cur.toString()) setSp(n, { replace: true });
  }, [sig]); // eslint-disable-line react-hooks/exhaustive-deps
  return { q, setQ, fv, setFv, page, setPage, per, setPer, sort, setSort };
}
export const PAGE_SIZES = [10, 25, 50, 100, 250];

export function Pager({ total, page, per, setPage, setPer, testid = "table", sizes = PAGE_SIZES }) {
  const pages = Math.max(1, Math.ceil(total / per));
  return (
    <div className="flex flex-wrap items-center justify-between gap-2 px-3 py-2 text-[11px] text-slate-500 font-mono">
      <span className="flex items-center gap-2">
        <span data-testid={`${testid}-total`}>{total} total</span>
        <span className="flex items-center gap-1">Show
          <Select value={per} onChange={(e) => { setPer(Number(e.target.value)); setPage(1); }} data-testid={`${testid}-page-size`} className="h-7 w-[68px] text-[11px]"
            options={sizes.map((n) => ({ value: n, label: String(n) }))} />
        </span>
      </span>
      <div className="flex items-center gap-1">
        <IconBtn icon={ChevronLeft} title="Previous" disabled={page <= 1} onClick={() => setPage(page - 1)} data-testid="page-prev-btn" />
        <span>{page} / {pages}</span>
        <IconBtn icon={ChevronRight} title="Next" disabled={page >= pages} onClick={() => setPage(page + 1)} data-testid="page-next-btn" />
      </div>
    </div>
  );
}

export function DateRange({ from, to, onChange, testid = "filter-date" }) {
  return (
    <div className="flex items-center gap-1" data-testid={testid}>
      <Input type="date" value={from || ""} max={to || undefined} onChange={(e) => onChange({ from: e.target.value, to })} className="w-[140px] px-2" title="From" data-testid={`${testid}-from`} />
      <span className="text-slate-600 text-xs">→</span>
      <Input type="date" value={to || ""} min={from || undefined} onChange={(e) => onChange({ from, to: e.target.value })} className="w-[140px] px-2" title="To" data-testid={`${testid}-to`} />
    </div>
  );
}

// searchable picker over a list endpoint (lines, channels…), like XUI's select2 filters
export function LookupSelect({ endpoint, query, value, onChange, placeholder, labelOf = (r) => r.name, testid, className }) {
  const [q, setQ] = useState("");
  const [opts, setOpts] = useState([]);
  const [open, setOpen] = useState(false);
  const [label, setLabel] = useState("");
  useEffect(() => { if (!value) setLabel(""); }, [value]);
  useEffect(() => {
    if (!open) return undefined;
    const t = setTimeout(() => api(endpoint, { query: { ...query, q, per_page: 15 } }).then((d) => setOpts(d.rows || d)).catch(() => {}), 250);
    return () => clearTimeout(t);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [q, open, endpoint]);
  if (value) return (
    <div className={cx("flex items-center gap-1 h-9 rounded-md border border-blue-500/40 bg-blue-600/10 pl-2.5 pr-1 text-xs", className)} data-testid={testid}>
      <span className="truncate flex-1">{label || `#${value}`}</span>
      <IconBtn icon={X} title="Clear" onClick={() => onChange("")} data-testid={`${testid}-clear`} className="h-6 w-6" />
    </div>
  );
  return (
    <div className={cx("relative", className)}>
      <Input value={q} placeholder={placeholder} onChange={(e) => { setQ(e.target.value); setOpen(true); }} onFocus={() => setOpen(true)} onBlur={() => setTimeout(() => setOpen(false), 200)} data-testid={testid} />
      {open && opts.length > 0 && (
        <div className="absolute left-0 right-0 z-30 mt-1 max-h-64 overflow-y-auto rounded-lg border border-white/10 bg-slate-900 shadow-xl" data-testid={`${testid}-results`}>
          {opts.map((o) => (
            <button type="button" key={o.id} onMouseDown={(e) => e.preventDefault()} onClick={() => { setLabel(labelOf(o)); setQ(""); setOpen(false); onChange(String(o.id)); }}
              className="w-full px-3 py-2 text-left text-xs hover:bg-white/5 truncate" data-testid={`${testid}-pick-${o.id}`}>{labelOf(o)} <span className="text-slate-500 font-mono">#{o.id}</span></button>
          ))}
        </div>
      )}
    </div>
  );
}

// one filter control from a config: select (default), text, lookup or dates
export function FilterControl({ f, fv, set, lookups }) {
  const v = fv[f.key] || "";
  const w = f.w || (f.type === "text" ? "w-28" : f.type === "lookup" ? "w-48" : "w-40");
  if (f.type === "dates") return <DateRange from={fv.from} to={fv.to} onChange={(d) => set(d)} testid="filter-dates" />;
  if (f.type === "text") return <div className={w}><Input placeholder={f.label} value={v} onChange={(e) => set({ [f.key]: e.target.value })} data-testid={`filter-${f.key}`} /></div>;
  if (f.type === "lookup") return <LookupSelect className={w} endpoint={f.endpoint} query={f.query} labelOf={f.labelOf} placeholder={f.label} value={v} onChange={(x) => set({ [f.key]: x })} testid={`filter-${f.key}`} />;
  return (
    <div className={w}>
      <Select data-testid={`filter-${f.key}`} value={v} placeholder={f.label} options={typeof f.options === "function" ? f.options(lookups || {}) : f.options}
        onChange={(e) => set({ [f.key]: e.target.value })} />
    </div>
  );
}

// reseller portal: "Me" + every sub-reseller of the branch, for owner filters
export function useBranchOwners(me) {
  const [o, setO] = useState([]);
  useEffect(() => {
    if (!me) return;
    api("/reseller/subresellers", { query: { per_page: 1000 } })
      .then((d) => setO([{ value: me.id, label: "Me" }, ...(d.rows || []).map((r) => ({ value: r.id, label: r.username }))])).catch(() => {});
  }, [me]);
  return o;
}
