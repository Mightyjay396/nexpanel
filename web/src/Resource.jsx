import { Fragment, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { useSearchParams } from "react-router-dom";
import { Search, ChevronRight, ArrowUpDown, ArrowUp, ArrowDown, Plus, Pencil, Trash2, RefreshCw, X, Columns3 } from "lucide-react";
import { FilterControl, Pager, useUrlList } from "./Filters";

import { api } from "./api";
import { DatePick } from "./DatePick";
import { ModuleView, useModuleActions } from "./moduleUi";
import { useColumnsHook, useFieldsHook } from "./panelHooks";
import { Button, Card, Confirm, Field, IconBtn, Input, Modal, PageHead, Select, Tabs, Textarea, Toggle, cx, useToast } from "./ui";


export function FormFields({ fields, value, set, lookups }) {
  return (
    <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
      {fields.map((f) => {
        if (f.show && !f.show(value)) return null;
        const v = value[f.key];
        const tid = `field-${f.key}`;
        const opts = f.optionsFrom ? f.optionsFrom(lookups || {}, value) : f.options || [];
        let el;
        switch (f.type) {
          case "textarea":
            el = <Textarea data-testid={tid} value={v ?? ""} onChange={(e) => set(f.key, e.target.value)} placeholder={f.placeholder} />;
            break;
          case "lines":
            el = <Textarea data-testid={tid} value={(v || []).join("\n")} rows={3} onChange={(e) => set(f.key, e.target.value.split("\n"))} placeholder={f.placeholder} />;
            break;
          case "number":
            el = <Input data-testid={tid} type="number" step={f.step || "1"} value={v ?? ""} onChange={(e) => set(f.key, e.target.value === "" ? null : Number(e.target.value))} placeholder={f.placeholder} />;
            break;
          case "select":
            el = <Select data-testid={tid} value={v ?? ""} options={opts} placeholder={f.noEmpty ? undefined : f.placeholder ?? "— None —"}
              onChange={(e) => set(f.key, e.target.value === "" ? null : isNaN(e.target.value) || f.stringValue ? e.target.value : Number(e.target.value))} />;
            break;
          case "multiselect":
            el = (
              <div data-testid={tid} className="flex flex-wrap gap-1.5 p-2 rounded-md bg-side border border-white/15 min-h-9">
                {opts.length === 0 && <span className="text-[11px] text-slate-500">Nothing to choose yet</span>}
                {opts.map((o) => {
                  const on = (v || []).includes(o.value);
                  return (
                    <button type="button" key={o.value} data-testid={`${tid}-opt-${o.value}`}
                      onClick={() => set(f.key, on ? (v || []).filter((x) => x !== o.value) : [...(v || []), o.value])}
                      className={cx("px-2 py-0.5 rounded text-[11px] border transition-colors", on ? "bg-blue-600/25 border-blue-500/50 text-blue-200" : "border-white/10 text-slate-400 hover:text-slate-200")}>
                      {o.label}
                    </button>
                  );
                })}
              </div>
            );
            break;
          case "toggle":
            el = <div className="h-9 flex items-center"><Toggle testid={tid} checked={!!v} onChange={(x) => set(f.key, x)} label={f.toggleLabel} /></div>;
            break;
          case "datetime":
            el = <DatePick testid={tid} value={v} onChange={(x) => set(f.key, x)} quick={f.quick} clearLabel={f.required ? undefined : f.clearLabel || "Clear"} placeholder={f.placeholder || (f.required ? "Pick a date" : "None")} />;
            break;
          case "custom":
            el = f.render(value, set, lookups);
            break;
          default:
            el = <Input data-testid={tid} type={f.type === "password" || f.type === "date" ? f.type : "text"} autoComplete={f.type === "password" ? "new-password" : undefined} value={v ?? ""} onChange={(e) => set(f.key, e.target.value)} placeholder={f.placeholder} />;
        }
        return <Field key={f.key} as={f.type === "custom" ? "div" : undefined} label={f.label + (f.required ? " *" : "")} hint={f.hint} className={f.full || ["textarea", "lines", "multiselect", "custom"].includes(f.type) ? "sm:col-span-2" : ""}>{el}</Field>;
      })}
    </div>
  );
}

export function useLookups(enabled = true) {
  const [l, setL] = useState({});
  const load = useCallback(() => { if (enabled) api("/admin/lookups").then(setL).catch(() => {}); }, [enabled]);
  useEffect(load, [load]);
  return [l, load];
}

// desktop: every column on screen without a horizontal scroll bar. When the table is too wide it gets tighter step by step
// (less padding, then text on several lines, then smaller text); only if that is still not enough are columns hidden
// (prio: higher = hidden earlier; never the first two or keep: true), with a link to show them. Phones keep the scroll bar
const TH = ["px-3 tracking-wider whitespace-nowrap", "px-2 tracking-wide whitespace-nowrap", "px-2 tracking-normal whitespace-normal", "px-1.5 tracking-normal whitespace-normal text-[10px]"];
const TD = ["px-3 whitespace-nowrap text-xs", "px-2 whitespace-nowrap text-xs", "px-2 whitespace-normal break-words text-xs", "px-1.5 whitespace-normal break-words text-[11px]"];
const PAD = ["px-3", "px-2", "px-2", "px-1.5"];

function useFit(box, columns, off) {
  const [hidden, setHidden] = useState([]);
  const [level, setLevel] = useState(0);
  const [boxW, setBoxW] = useState(0);
  const sig = columns.map((c) => c.key).join("|");
  useEffect(() => { setHidden([]); setLevel(0); }, [sig]);
  useEffect(() => {
    if (!box.current) return undefined;
    let last = 0;
    const ro = new ResizeObserver(() => {
      const w = box.current?.clientWidth || 0;
      if (w > last + 1) { setHidden([]); setLevel(0); }
      last = w;
      setBoxW(w);
    });
    ro.observe(box.current);
    return () => ro.disconnect();
  }, [box]);
  const order = useMemo(() => columns.map((c, i) => ({ k: c.key, p: c.keep ? -1 : c.prio ?? (i < 2 ? -1 : i) })).filter((x) => x.p >= 0)
    .sort((a, b) => b.p - a.p).map((x) => x.k), [sig]); // eslint-disable-line react-hooks/exhaustive-deps
  const on = window.innerWidth >= 1024;
  useLayoutEffect(() => {
    const el = box.current;
    if (!on || !el || el.scrollWidth <= el.clientWidth + 1) return;
    if (level < TD.length - 1) { setLevel(level + 1); return; }
    const next = !off && order.find((k) => !hidden.includes(k));
    if (next) setHidden((h) => (h.includes(next) ? h : [...h, next]));
  });
  return [on && !off ? hidden : [], on ? level : 0, boxW];
}

// Columns button: the columns this browser shows for this table, kept in memory (localStorage)
function useChosen(id) {
  const key = `np.cols.${id}`;
  const [off, setOff] = useState(() => { try { return id ? JSON.parse(localStorage.getItem(key) || "[]") : []; } catch { return []; } });
  const save = (next) => { setOff(next); if (id) localStorage.setItem(key, JSON.stringify(next)); };
  return [off, save];
}

const colName = (c) => (typeof c.label === "string" && c.label ? c.label : c.key);

function ColumnPicker({ columns, off, onChange, testid }) {
  const [pos, setPos] = useState(null);
  const btn = useRef(null);
  const menu = useRef(null);
  useEffect(() => {
    if (!pos) return undefined;
    const close = (e) => { if (!menu.current?.contains(e.target) && !btn.current?.contains(e.target)) setPos(null); };
    // close when the PAGE scrolls (the menu is position:fixed and would misalign) — but NOT when the user scrolls
    // inside the menu's own list, which also fires a scroll event in the capture phase.
    const gone = (e) => { if (e && e.target && menu.current?.contains(e.target)) return; setPos(null); };
    document.addEventListener("mousedown", close);
    window.addEventListener("scroll", gone, true);
    window.addEventListener("resize", gone);
    return () => { document.removeEventListener("mousedown", close); window.removeEventListener("scroll", gone, true); window.removeEventListener("resize", gone); };
  }, [pos]);
  const openMenu = () => { if (pos) { setPos(null); return; } const r = btn.current.getBoundingClientRect(); setPos({ top: r.bottom + 4, right: window.innerWidth - r.right }); };
  const shown = columns.filter((c) => !off.includes(c.key)).length;
  const flip = (k) => onChange(off.includes(k) ? off.filter((x) => x !== k) : [...off, k]);
  return (
    <>
      <button type="button" ref={btn} onClick={openMenu} data-testid={`${testid}-columns-btn`}
        className={cx("inline-flex items-center gap-1 transition-colors hover:text-slate-200", off.length > 0 && "text-blue-300")}>
        <Columns3 className="w-3.5 h-3.5" />Columns{off.length > 0 && ` ${shown}/${columns.length}`}
      </button>
      {pos && createPortal(
        <div ref={menu} style={{ top: pos.top, right: pos.right }} data-testid={`${testid}-columns-menu`}
          className="fixed z-[70] w-56 max-h-80 overflow-y-auto rounded-md border border-white/10 bg-side shadow-2xl p-1.5 space-y-0.5">
          {columns.map((c) => {
            const on = !off.includes(c.key);
            return (
              <label key={c.key} className="flex items-center gap-2 px-1.5 py-1 rounded text-xs text-slate-300 hover:bg-white/5 cursor-pointer">
                <input type="checkbox" checked={on} disabled={on && shown === 1} onChange={() => flip(c.key)} className="accent-blue-500" data-testid={`${testid}-col-${c.key}`} />{colName(c)}
              </label>
            );
          })}
          {off.length > 0 && (
            <button type="button" onClick={() => onChange([])} data-testid={`${testid}-columns-reset`}
              className="w-full text-left px-1.5 pt-1.5 mt-1 border-t border-white/5 text-[11px] text-blue-300 hover:text-blue-200">Show every column</button>
          )}
        </div>, document.body)}
    </>
  );
}

/* every column sorts (tap again: the other way) unless it says sort: false; a list without onSort sorts its rows here */
const sortVal = (c, r) => (c.sortValue ? c.sortValue(r) : r[c.sortKey || c.key]);
const cmp = (a, b) => {
  const na = a === null || a === undefined || a === "", nb = b === null || b === undefined || b === "";
  if (na || nb) return na && nb ? 0 : na ? 1 : -1;
  if (typeof a === "boolean" || typeof b === "boolean") return Number(a) - Number(b);
  if (typeof a === "number" && typeof b === "number") return a - b;
  return String(Array.isArray(a) ? a.join(", ") : a).localeCompare(String(Array.isArray(b) ? b.join(", ") : b), undefined, { numeric: true, sensitivity: "base" });
};
export function sortRows(rows, columns, sort) {
  const c = sort && columns.find((x) => (x.sortKey || x.key) === sort.key);
  if (!c) return rows;
  const d = sort.dir === "desc" ? -1 : 1;
  return [...rows].sort((a, b) => {
    const va = sortVal(c, a), vb = sortVal(c, b);
    const nulls = (va === null || va === undefined || va === "") !== (vb === null || vb === undefined || vb === "");
    return nulls ? cmp(va, vb) : d * cmp(va, vb);
  });
}
export const nextSort = (k) => (s) => ({ key: k, dir: s?.key === k && s.dir === "asc" ? "desc" : "asc" });
export function useRowSort(rows, columns) {
  const [sort, setSort] = useState(null);
  return [useMemo(() => sortRows(rows, columns, sort), [rows, sort]), { sort, onSort: (k) => setSort(nextSort(k)) }]; // eslint-disable-line react-hooks/exhaustive-deps
}
const SortIcon = ({ on, dir }) => (on ? (dir === "desc" ? <ArrowDown className="w-3 h-3 text-blue-400" /> : <ArrowUp className="w-3 h-3 text-blue-400" />) : <ArrowUpDown className="w-3 h-3 opacity-40" />);

export function DataTable({ rows: rawRows, columns: allCols, sel, setSel, sort: outSort, onSort: outOnSort, rowActions, loading, testid, onRowClick, expand }) {
  const [ownSort, setOwnSort] = useState(null);
  const sort = outOnSort ? outSort : ownSort;
  const onSort = outOnSort || ((k) => setOwnSort(nextSort(k)));
  const rows = useMemo(() => (outOnSort ? rawRows : sortRows(rawRows, allCols, ownSort)), [rawRows, ownSort, outOnSort]); // eslint-disable-line react-hooks/exhaustive-deps
  const all = rows.length > 0 && rows.every((r) => sel?.includes(r.id));
  const [open, setOpen] = useState([]);
  const toggle = (id) => setOpen((o) => (o.includes(id) ? o.filter((x) => x !== id) : [...o, id]));
  const box = useRef(null);
  const [showAll, setShowAll] = useState(false);
  const [chosenOff, setChosenOff] = useChosen(testid);
  const picked = chosenOff.length ? allCols.filter((c) => !chosenOff.includes(c.key)) : allCols;
  const [hidden, level, boxW] = useFit(box, picked, showAll);
  const columns = hidden.length ? picked.filter((c) => !hidden.includes(c.key)) : picked;
  const span = columns.length + (setSel ? 1 : 0) + (rowActions ? 1 : 0) + (expand ? 1 : 0);
  const names = picked.filter((c) => hidden.includes(c.key)).map(colName);
  const fit = (hidden.length > 0 || showAll) && window.innerWidth >= 1024;
  return (
    <>
    {(fit || testid) && (
      <div className="flex justify-end items-center gap-4 px-3 pt-1.5 text-[11px] text-slate-500" data-testid={`${testid || "table"}-bar`}>
        {fit && (
          <button type="button" className="hover:text-slate-200 transition-colors" onClick={() => setShowAll(!showAll)} data-testid={`${testid || "table"}-fit-toggle`}
            title={names.length ? `Hidden: ${names.join(", ")}` : undefined}>
            {showAll ? "Fit the table to the screen" : `${hidden.length} column${hidden.length > 1 ? "s" : ""} hidden to fit the screen (${names.join(", ")}) · show all`}
          </button>
        )}
        {testid && <ColumnPicker columns={allCols} off={chosenOff} onChange={setChosenOff} testid={testid} />}
      </div>
    )}
    <div className="overflow-x-auto" ref={box}>
      <table className={cx("w-full text-left border-collapse", level >= 2 && "[&_td_.truncate]:whitespace-normal")} data-testid={testid}>
        <thead>
          <tr>
            {expand && <th className="w-6 border-b border-white/10 bg-side/80" />}
            {setSel && (
              <th className="px-3 py-2.5 w-8 border-b border-white/10 bg-side/80">
                <input type="checkbox" data-testid="table-select-all" checked={all} onChange={() => setSel(all ? [] : rows.map((r) => r.id))} className="accent-blue-500" />
              </th>
            )}
            {columns.map((c) => {
              const can = c.sort !== false && !!c.label, k = c.sortKey || c.key, on = sort?.key === k;
              return (
                <th key={c.key} onClick={() => can && onSort(k)} data-testid={can ? `sort-${c.key}` : undefined} aria-sort={on ? (sort.dir === "desc" ? "descending" : "ascending") : undefined}
                  title={can ? (on ? `Sorted ${sort.dir === "desc" ? "high to low (Z → A)" : "low to high (A → Z)"}: tap to reverse` : "Tap to sort") : undefined}
                  className={cx("py-2.5 text-[11px] font-semibold uppercase text-slate-400 border-b border-white/10 bg-side/80 select-none", TH[level], can && "cursor-pointer hover:text-slate-200 transition-colors", on && "text-slate-200", c.className)}>
                  <span className="inline-flex items-center gap-1">{c.label}{can && (level < 2 || on) && <SortIcon on={on} dir={sort?.dir} />}</span>
                </th>
              );
            })}
            {rowActions && <th className={cx("lg:sticky lg:right-0 lg:z-[1] py-2.5 border-b border-white/10 bg-side text-right lg:shadow-[-8px_0_12px_-8px_rgba(0,0,0,0.6)] text-[11px] font-semibold uppercase tracking-wider text-slate-400", PAD[level])}>Actions</th>}
          </tr>
        </thead>
        <tbody>
          {rows.map((r) => (
            <Fragment key={r.id ?? r.conn_id}>
            <tr data-testid={`row-${r.id ?? r.conn_id}`} onClick={() => (onRowClick ? onRowClick(r) : expand && toggle(r.id))}
              className={cx("group transition-colors hover:bg-slate-800/60", sel?.includes(r.id) && "bg-blue-500/5", (onRowClick || expand) && "cursor-pointer", open.includes(r.id) && "bg-slate-800/40")}>
              {expand && (
                <td className="pl-3 py-2 border-b border-white/5 w-6" data-testid={`row-expand-toggle-${r.id}`}>
                  <ChevronRight className={cx("w-3.5 h-3.5 text-slate-500 transition-transform duration-200", open.includes(r.id) && "rotate-90 text-blue-400")} />
                </td>
              )}
              {setSel && (
                <td className="px-3 py-2 border-b border-white/5" onClick={(e) => e.stopPropagation()}>
                  <input type="checkbox" data-testid={`row-select-${r.id}`} checked={sel.includes(r.id)} onChange={() => setSel(sel.includes(r.id) ? sel.filter((x) => x !== r.id) : [...sel, r.id])} className="accent-blue-500" />
                </td>
              )}
              {columns.map((c) => (
                <td key={c.key} className={cx("py-2 text-slate-200 border-b border-white/5 align-middle", TD[level], c.className)}>
                  {c.render ? c.render(r) : r[c.key] ?? "—"}
                </td>
              ))}
              {rowActions && <td data-testid={`row-actions-${r.id ?? r.conn_id}`} className={cx("lg:sticky lg:right-0 lg:z-[1] py-1.5 border-b border-white/5 text-right whitespace-nowrap lg:bg-surface transition-colors lg:group-hover:bg-[#1b2333] lg:shadow-[-8px_0_12px_-8px_rgba(0,0,0,0.6)]", PAD[level])} onClick={(e) => e.stopPropagation()}>{rowActions(r)}</td>}
            </tr>
            {expand && open.includes(r.id) && (
              <tr data-testid={`row-expand-${r.id}`}><td colSpan={span} className="p-0 border-b border-white/10 bg-black/20"><div className="sticky left-0" style={boxW ? { width: boxW } : undefined}>{expand(r)}</div></td></tr>
            )}
            </Fragment>
          ))}
          {!rows.length && (
            <tr><td colSpan={span} className="px-3 py-10 text-center text-xs text-slate-500">{loading ? "Loading…" : "Nothing here yet"}</td></tr>
          )}
        </tbody>
      </table>
    </div>
    </>
  );
}

const BULK_LABEL = { enable: "Enable", disable: "Disable", delete: "Delete", extend: "Extend 30 days" };

/* Config-driven CRUD page used by most admin screens */
export default function ResourcePage(props) {
  const { title, sub, endpoint, filters = [], bulk = ["enable", "disable", "delete"], defaults = {}, toForm = (r) => r,
    toBody = (f) => f, rowActions, header, decorate, canCreate = true, canEdit = true, canDelete = true, lookups, createLabel = "Add",
    testid, perPage = 50, reloadKey, onRowClick, expand, beforeSave, onSaved, onLoad, modalWide, modalFull, baseQuery, compact, urlKeys = [], formTabs, bulkExtra, openNew, footerExtra } = props;
  const toast = useToast();
  // the modules may change the columns and the form of any list (window.NexPanel.ui.columns / ui.fields): "/admin/streams" -> "streams"
  const list = String(endpoint || "").split("?")[0].split("/").filter(Boolean).slice(1).join("/");
  const columns = useColumnsHook(list, props.columns, { list, endpoint });
  const fields = useFieldsHook(list, props.fields, { list, endpoint });
  const [sp, setSp] = useSearchParams();
  const [data, setData] = useState({ rows: [], total: 0 });
  // kept in the address (a refresh stays on the same category, search and page); a list inside a page uses its own keys
  const { q, setQ, fv, setFv, page, setPage, per, setPer, sort, setSort } = useUrlList([...filters.flatMap((f) => (f.type === "dates" ? ["from", "to"] : [f.key])), ...urlKeys],
    { prefix: compact ? `${testid}.` : "", per: perPage, sort: props.defaultSort || null, plain: urlKeys });
  const [sel, setSel] = useState([]);
  const [loading, setLoading] = useState(true);
  const [edit, setEdit] = useState(null);
  const [busy, setBusy] = useState(false);
  const [confirm, setConfirm] = useState(null);

  const onLoadRef = useRef(onLoad);
  onLoadRef.current = onLoad;
  const search = () => ({ ...baseQuery, q, ...Object.fromEntries(Object.entries(fv).filter(([, v]) => v)) });
  const load = useCallback(() => {
    setLoading(true);
    api(endpoint, { query: { ...search(), page, per_page: per, ...(sort ? { sort: sort.key, dir: sort.dir } : {}) } })
      .then((d) => { setData({ rows: d.rows || [], total: d.total || 0 }); onLoadRef.current?.(d.rows || []); })
      .catch((e) => toast(e.message, "err"))
      .finally(() => setLoading(false));
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [endpoint, q, page, fv, sort, per, toast, JSON.stringify(baseQuery)]);

  useEffect(() => { const t = setTimeout(load, 200); return () => clearTimeout(t); }, [load, reloadKey]);

  const rows = useMemo(() => (decorate ? decorate(data.rows) : data.rows), [data.rows, decorate]);
  const filtered = !!q || Object.values(fv).some(Boolean);
  const set = (k, v) => setEdit((e) => ({ ...e, form: { ...e.form, [k]: v } }));
  const [ftab, setFtab] = useState(null);
  const wantTab = useRef(null);
  const openKey = edit ? edit.id ?? "new" : null;
  useEffect(() => { setFtab(wantTab.current || formTabs?.[0]?.[0] || null); wantTab.current = null; }, [openKey]); // eslint-disable-line react-hooks/exhaustive-deps
  const shown = (f) => !f.show || f.show(edit.form);
  const tabsShown = edit && formTabs ? formTabs.filter(([k]) => fields.some((f) => f.tab === k && shown(f))) : [];
  const curTab = tabsShown.some(([k]) => k === ftab) ? ftab : tabsShown[0]?.[0];
  const empty = (v) => v == null || v === "" || (Array.isArray(v) && !v.some((x) => String(x).trim()));

  const save = async () => {
    const miss = formTabs && fields.find((f) => f.required && shown(f) && empty(edit.form[f.key]));
    if (miss) { setFtab(miss.tab); toast(`${miss.label} is required`, "err"); return; }
    setBusy(true);
    try {
      let body = toBody({ ...edit.form });
      if (beforeSave) body = beforeSave(body, edit);
      delete body.id; delete body.created_at;
      const saved = edit.id ? await api(`${endpoint}/${edit.id}`, { method: "PUT", body }) : await api(endpoint, { method: "POST", body });
      await onSaved?.(saved, edit);
      toast(edit.id ? "Saved" : "Created");
      setEdit(null);
      load();
    } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };

  // the whole page is ticked: tick every item the search and filters match, on all the pages
  const pageAll = rows.length > 0 && rows.every((r) => sel.includes(r.id));
  const selectAll = async () => {
    setBusy(true);
    try {
      const r = await api(endpoint, { query: { ...search(), ids_only: 1 } });
      if (!Array.isArray(r.ids)) throw new Error("This list cannot select all its pages");
      setSel(r.ids);
    } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };

  const runBulk = async (action, ids = sel) => {
    setBusy(true);
    try {
      const r = await api(`${endpoint}/bulk`, { method: "POST", body: { ids, action } });
      toast(`${BULK_LABEL[action] || action}: ${r.affected} item(s)`);
      setSel([]);
      load();
    } catch (e) { toast(e.message, "err"); }
    setBusy(false);
    setConfirm(null);
  };

  const del = async (r) => {
    setBusy(true);
    try { await api(`${endpoint}/${r.id}`, { method: "DELETE" }); toast("Deleted"); load(); } catch (e) { toast(e.message, "err"); }
    setBusy(false);
    setConfirm(null);
  };

  useEffect(() => { if (openNew) setEdit({ id: null, form: { ...defaults, ...openNew.form } }); }, [openNew]); // eslint-disable-line react-hooks/exhaustive-deps

  const ctx = { reload: load, edit: (r) => setEdit({ id: r.id, form: toForm({ ...r }) }), toast };
  const mods = useModuleActions(endpoint, load);
  const modTabs = edit?.id ? mods.tabs : [];
  const modTab = modTabs.find((t) => t.key === ftab);
  const allTabs = modTabs.length ? [...(tabsShown.length ? tabsShown : [["__form", "Details"]]), ...modTabs.map((t) => [t.key, t.label])] : tabsShown;

  // deep link: ?open=<id> opens the item, ?new=1 the add form (menu "Add ..."), ?q= and filter keys preset the list
  useEffect(() => {
    const id = sp.get("open");
    const add = sp.get("new");
    if (!id && !add) return;
    wantTab.current = sp.get("form_tab");
    if (id && canEdit && fields) api(`${endpoint}/${id}`).then((r) => r && ctx.edit(r)).catch(() => {});
    if (!id && canCreate && fields) setEdit({ id: null, form: { ...defaults } });
    const n = new URLSearchParams(sp); n.delete("open"); n.delete("form_tab"); n.delete("new"); setSp(n, { replace: true });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [sp, endpoint]);

  return (
    <div className={cx("space-y-4", !compact && "rise")} data-testid={testid}>
      <PageHead title={title} sub={sub} small={compact}>
        {header?.(ctx)}
        <IconBtn icon={RefreshCw} title="Refresh" onClick={load} data-testid="table-refresh-btn" className="h-8 w-8" />
        {canCreate && fields && <Button variant="primary" icon={Plus} data-testid="create-btn" onClick={() => setEdit({ id: null, form: { ...defaults } })}>{createLabel}</Button>}
      </PageHead>

      <Card>
        <div className="flex flex-wrap items-center gap-2 p-3 border-b border-white/10">
          <div className="relative flex-1 min-w-[180px] max-w-sm">
            <Search className="w-3.5 h-3.5 absolute left-2.5 top-2.5 text-slate-500" />
            <Input data-testid="table-search-input" placeholder="Search…" value={q} onChange={(e) => { setQ(e.target.value); setPage(1); }} className="pl-8" />
          </div>
          {filters.map((f) => <FilterControl key={f.key} f={f} fv={fv} lookups={lookups} set={(x) => { setFv({ ...fv, ...x }); setPage(1); }} />)}
          {filtered && <Button icon={X} onClick={() => { setQ(""); setFv({}); setPage(1); }} data-testid="filters-clear-btn">Clear</Button>}
          {sel.length > 0 && (
            <div className="flex flex-wrap items-center gap-2 ml-auto" data-testid="bulk-bar">
              <span className="text-[11px] text-slate-400 font-mono" data-testid="bulk-count">{sel.length} selected</span>
              {pageAll && data.total > sel.length && (
                <Button variant="ghost" loading={busy} onClick={selectAll} data-testid="bulk-select-all-btn">Select all {data.total}{filtered ? " matching" : ""}</Button>
              )}
              {bulkExtra?.(sel, () => { setSel([]); load(); })}
              {mods.bulkButtons(sel)}
              {bulk.map((b) => (
                <Button key={b} data-testid={`bulk-${b}-btn`} variant={b === "delete" ? "danger" : b === "enable" ? "success" : "secondary"}
                  onClick={() => (b === "delete" ? setConfirm({ bulk: b }) : runBulk(b))}>{BULK_LABEL[b] || b}</Button>
              ))}
            </div>
          )}
        </div>
        <DataTable testid={`${testid}-table`} rows={rows} columns={columns} loading={loading} onRowClick={onRowClick} expand={expand}
          sel={bulk.length ? sel : undefined} setSel={bulk.length ? setSel : undefined}
          sort={sort} onSort={(k) => { setSort(nextSort(k)); setPage(1); }}
          rowActions={(r) => (
            <div className="inline-flex items-center gap-0.5">
              {rowActions?.(r, ctx)}
              {mods.rowButtons(r)}
              {canEdit && fields && <IconBtn icon={Pencil} title="Edit" data-testid={`edit-btn-${r.id}`} onClick={() => ctx.edit(r)} />}
              {(typeof canDelete === "function" ? canDelete(r) : canDelete) && <IconBtn icon={Trash2} title="Delete" tone="danger" data-testid={`delete-btn-${r.id}`} onClick={() => setConfirm({ row: r })} />}
            </div>
          )} />
        <Pager total={data.total} page={page} per={per} setPage={setPage} setPer={setPer} />
      </Card>

      <Modal open={!!edit} onClose={() => setEdit(null)} title={edit?.id ? `Edit #${edit.id}${formTabs && edit.form.name ? ` · ${edit.form.name}` : ""}` : createLabel} wide={modalWide} full={modalFull} testid="resource-form-modal"
        top={allTabs.length > 0 && <Tabs testid="form-tab" value={modTab ? ftab : curTab || "__form"} onChange={setFtab} tabs={allTabs} />}
        footer={<>{footerExtra && edit && <div className="mr-auto flex items-center">{footerExtra(edit, set)}</div>}<Button onClick={() => setEdit(null)} data-testid="form-cancel-btn">Cancel</Button><Button variant="primary" loading={busy} onClick={save} data-testid="form-save-btn">Save</Button></>}>
        {edit && (modTab ? <ModuleView id={modTab.id} path={modTab.path} query={{ id: edit.id, on: mods.on }} height={modTab.height} testid="module-tab-frame" />
          : <FormFields fields={formTabs ? fields.filter((f) => f.tab === curTab) : fields} value={edit.form} set={set} lookups={lookups} />)}
      </Modal>
      {mods.modal}

      <Confirm open={!!confirm} busy={busy} title="Please confirm" onCancel={() => setConfirm(null)}
        message={confirm?.row ? `Delete "${confirm.row.name || confirm.row.username || "#" + confirm.row.id}"? This cannot be undone.` : `Delete ${sel.length} selected item(s)? This cannot be undone.`}
        onConfirm={() => (confirm.row ? del(confirm.row) : runBulk(confirm.bulk))} />
    </div>
  );
}
