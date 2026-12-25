import { useEffect, useState } from "react";
import { ChevronDown, ChevronUp, GripVertical } from "lucide-react";
import { api } from "../api";
import { Button, Modal, cx, useToast } from "../ui";

const tag = (n) => (/ \[([^\]]+)\]$/.exec(n || "") || [])[1] || "";
const base = (n) => (n || "").replace(/ \[[^\]]+\]$/, "").toLowerCase();

// Categories > Reorder: drag and drop like XC VM; apps, playlists, MAG and Enigma2 list the categories in this order
export function CategoryOrder({ kind, label, open, onClose, onSaved }) {
  const toast = useToast();
  const [list, setList] = useState(null);
  const [langs, setLangs] = useState([]);
  const [drag, setDrag] = useState(null);
  const [busy, setBusy] = useState(false);
  useEffect(() => {
    if (!open) return;
    setList(null);
    api("/admin/categories", { query: { kind, per_page: 5000 } }).then(async (d) => {
      // the languages in the order of Movies › Audio languages (French first), then the others as they come
      const r = await api("/admin/vod_audio").catch(() => null);
      setLangs([...new Set([...(r?.rules?.langs || []).map((l) => l.tag || l.code.toUpperCase()), ...(d.rows || []).map((c) => tag(c.name))])]);
      setList(d.rows || []);
    }).catch((e) => toast(e.message, "err"));
  }, [open, kind, toast]);
  const by = (f) => setList([...list].map((c, i) => ({ c, i })).sort((a, b) => f(a.c, b.c) || a.i - b.i).map((x) => x.c));
  const az = (a, b) => a.name.localeCompare(b.name, undefined, { sensitivity: "base", numeric: true });
  const lo = (a, b) => langs.indexOf(tag(a.name)) - langs.indexOf(tag(b.name));
  const SORTS = [
    ["az", "A → Z", () => by(az)],
    ["lang", "By language", () => by(lo)],
    ["pairs", "Languages side by side", () => by((a, b) => { const p = list.findIndex((c) => base(c.name) === base(a.name)), q = list.findIndex((c) => base(c.name) === base(b.name)); return p - q || lo(a, b); })],
  ];
  const move = (from, to) => { if (to < 0 || to >= list.length) return; const a = [...list]; const [x] = a.splice(from, 1); a.splice(to, 0, x); setList(a); };
  const save = () => {
    setBusy(true);
    api("/admin/categories/order", { method: "POST", body: { kind, ids: list.map((c) => c.id) } })
      .then(() => { toast("Category order saved"); onSaved(); onClose(); })
      .catch((e) => toast(e.message, "err"))
      .finally(() => setBusy(false));
  };
  return (
    <Modal open={open} onClose={onClose} title={`Category order · ${label}`} testid="category-order-modal"
      footer={<><Button onClick={onClose} data-testid="category-order-cancel-btn">Cancel</Button><Button variant="primary" loading={busy} disabled={!list?.length} onClick={save} data-testid="category-order-save-btn">Save order</Button></>}>
      <p className="text-[11px] text-slate-500 mb-2">Drag, use the arrows or type a position. Apps, playlists, MAG and Enigma2 show the categories in this order; it stays as you set it.</p>
      {list?.length > 1 && (
        <div className="flex flex-wrap items-center gap-1.5 mb-2" data-testid="category-order-sorts">
          <span className="text-[11px] text-slate-500">Quick order:</span>
          {SORTS.map(([k, t, f]) => <Button key={k} onClick={f} data-testid={`category-order-sort-${k}`}>{t}</Button>)}
        </div>
      )}
      {!list ? <p className="text-xs text-slate-500 p-4" data-testid="category-order-loading">Loading…</p> : (
        <div className="max-h-[60vh] overflow-y-auto overscroll-contain rounded border border-white/10" data-testid="category-order-list">
          {list.map((c, i) => (
            <div key={c.id} draggable onDragStart={() => setDrag(i)} onDragOver={(e) => e.preventDefault()} onDrop={() => { if (drag !== null) move(drag, i); setDrag(null); }} onDragEnd={() => setDrag(null)}
              className={cx("flex items-center gap-1.5 pl-1 pr-2 h-10 border-b border-white/5 text-[13px] text-slate-200 hover:bg-white/5", drag === i && "opacity-40")} data-testid={`category-order-${c.id}`}>
              <GripVertical className="w-4 h-4 text-slate-600 cursor-grab shrink-0" />
              <input key={`${c.id}-${i}`} type="number" min={1} max={list.length} defaultValue={i + 1} inputMode="numeric" aria-label="Position"
                onBlur={(e) => { const n = Number(e.target.value); if (n && n - 1 !== i) move(i, Math.min(list.length, Math.max(1, n)) - 1); else e.target.value = i + 1; }}
                onKeyDown={(e) => e.key === "Enter" && e.currentTarget.blur()}
                className="w-11 shrink-0 bg-transparent border border-white/10 rounded px-1 py-0.5 text-right font-mono text-[11px] text-slate-400 focus:border-blue-500 focus:outline-none" data-testid={`category-order-pos-${c.id}`} />
              <span className="flex-1 min-w-0 truncate">{c.name}</span>
              {c.is_adult && <span className="text-[10px] font-semibold px-1.5 py-0.5 rounded bg-rose-500/15 text-rose-300">18+</span>}
              <button type="button" disabled={i === 0} onClick={() => move(i, i - 1)} className="h-8 w-8 inline-flex items-center justify-center rounded text-slate-400 hover:bg-white/10 disabled:opacity-25" data-testid={`category-order-up-${c.id}`}><ChevronUp className="w-4 h-4" /></button>
              <button type="button" disabled={i === list.length - 1} onClick={() => move(i, i + 1)} className="h-8 w-8 inline-flex items-center justify-center rounded text-slate-400 hover:bg-white/10 disabled:opacity-25" data-testid={`category-order-down-${c.id}`}><ChevronDown className="w-4 h-4" /></button>
            </div>
          ))}
        </div>
      )}
    </Modal>
  );
}
