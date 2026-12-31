import { useEffect, useMemo, useState } from "react";
import { ArrowDownAZ, ChevronDown, ChevronUp, ChevronsDown, ChevronsUp, GripVertical, RotateCcw, Search, X } from "lucide-react";
import { api } from "../api";
import { Button, Go, Input, cx } from "../ui";

// several channels at once (like XUI): the ticked ones move as a block, keeping their order
const moveSet = (list, sel, how) => {
  const a = [...list];
  if (how === "top" || how === "bottom") {
    const s = a.filter((c) => sel.has(c.id)), o = a.filter((c) => !sel.has(c.id));
    return how === "top" ? [...s, ...o] : [...o, ...s];
  }
  const step = how === "up" ? -1 : 1;
  const idx = a.map((c, i) => (sel.has(c.id) ? i : -1)).filter((i) => i >= 0);
  for (const i of step < 0 ? idx : idx.reverse()) {
    const j = i + step;
    if (j >= 0 && j < a.length && !sel.has(a[j].id)) [a[i], a[j]] = [a[j], a[i]];
  }
  return a;
};
// dropped on a row: the dragged channel (or the ticked block it belongs to) goes where that row is
const dropSet = (list, ids, target) => {
  if (ids.has(target)) return list;
  const moving = list.filter((c) => ids.has(c.id));
  const rest = list.filter((c) => !ids.has(c.id));
  const at = rest.findIndex((c) => c.id === target);
  const pos = at < 0 ? rest.length : list.findIndex((c) => c.id === target) > list.findIndex((c) => ids.has(c.id)) ? at + 1 : at;
  return [...rest.slice(0, pos), ...moving, ...rest.slice(pos)];
};

function SelBar({ n, onMove, onClear }) {
  const b = (how, Icon, label) => <Button icon={Icon} onClick={() => onMove(how)} data-testid={`category-channels-sel-${how}`}>{label}</Button>;
  return (
    <div className="flex flex-wrap items-center gap-2 rounded-md border border-blue-400/30 bg-blue-500/10 px-2.5 py-1.5" data-testid="category-channels-selbar">
      <span className="text-[11px] text-blue-100 mr-1" data-testid="category-channels-sel-count">{n} selected</span>
      {b("top", ChevronsUp, "Top")}{b("up", ChevronUp, "Up")}{b("down", ChevronDown, "Down")}{b("bottom", ChevronsDown, "Bottom")}
      <Button icon={X} onClick={onClear} data-testid="category-channels-sel-clear">Clear</Button>
    </div>
  );
}

// Categories > edit (live): the order of its channels for the clients (apps, playlists, MAG, Enigma2). The list is
// saved with the category (value = ordered ids, undefined = unchanged)
export function CategoryChannels({ id, value, onChange }) {
  const [base, setBase] = useState(null);
  const [mode, setMode] = useState("manual");
  const [drag, setDrag] = useState(null);
  const [q, setQ] = useState("");
  const [sel, setSel] = useState(new Set());
  const [last, setLast] = useState(null);
  useEffect(() => {
    setBase(null);
    setSel(new Set());
    api(`/admin/categories/${id}/channels`).then(setBase).catch(() => setBase([]));
    api("/admin/settings").then((s) => setMode(s.channel_order || "manual")).catch(() => {});
  }, [id]);
  const list = useMemo(() => {
    if (!base || !value) return base;
    const by = new Map(base.map((c) => [c.id, c]));
    return [...value.map((i) => by.get(i)).filter(Boolean), ...base.filter((c) => !value.includes(c.id))];
  }, [base, value]);
  if (!list) return <p className="text-xs text-slate-500" data-testid="category-channels-loading">Loading the channels…</p>;
  if (!list.length) return <p className="text-xs text-slate-500" data-testid="category-channels-empty">No channel in this category yet.</p>;
  const put = (a) => onChange(a.map((c) => c.id));
  const move = (from, to) => { if (to < 0 || to >= list.length || from === to) return; const a = [...list]; const [x] = a.splice(from, 1); a.splice(to, 0, x); put(a); };
  const az = () => put([...list].sort((a, b) => a.name.localeCompare(b.name, undefined, { numeric: true, sensitivity: "base" })));
  const f = q.trim().toLowerCase();
  const shown = list.filter((c) => !f || c.name.toLowerCase().includes(f));
  // a click ticks one channel; Shift+click ticks every channel shown between it and the last one ticked
  const tick = (c, shift) => {
    const s = new Set(sel);
    if (shift && last !== null) {
      const [a, b] = [shown.findIndex((x) => x.id === last), shown.findIndex((x) => x.id === c.id)].sort((x, y) => x - y);
      if (a >= 0) shown.slice(a, b + 1).forEach((x) => s.add(x.id));
    } else if (s.has(c.id)) s.delete(c.id);
    else s.add(c.id);
    setSel(s);
    setLast(c.id);
  };
  const allShown = shown.length > 0 && shown.every((c) => sel.has(c.id));
  const onDrop = (c) => { if (drag === null) return; put(dropSet(list, sel.has(drag) ? sel : new Set([drag]), c.id)); setDrag(null); };
  const btn = "h-7 w-7 inline-flex items-center justify-center rounded text-slate-400 hover:bg-white/10 hover:text-slate-100 disabled:opacity-25 transition-colors";
  return (
    <div className="space-y-2" data-testid="category-channels">
      <div className="flex flex-wrap items-center gap-2">
        <div className="relative flex-1 min-w-[160px]">
          <Search className="w-3.5 h-3.5 text-slate-500 absolute left-2.5 top-1/2 -translate-y-1/2" />
          <Input className="pl-8 text-xs" value={q} placeholder="Find a channel in the list" onChange={(e) => setQ(e.target.value)} data-testid="category-channels-search-input" />
        </div>
        <Button icon={ArrowDownAZ} onClick={az} data-testid="category-channels-az-btn">A → Z</Button>
        <Button icon={RotateCcw} onClick={() => onChange(undefined)} disabled={!value} data-testid="category-channels-reset-btn">Undo changes</Button>
      </div>
      {mode === "bouquet" && (
        <div className="text-[11px] rounded-md border border-amber-400/30 bg-amber-500/10 text-amber-200 px-2.5 py-1.5" data-testid="category-channels-bouquet-note">
          Apps follow the bouquet order for now: this order is used once <Go to="/settings?tab=playlists" testid="category-channels-settings-link" className="underline">Channel order in apps</Go> is set to “Category order, then channel order”.
        </div>
      )}
      {sel.size > 0 && <SelBar n={sel.size} onMove={(how) => put(moveSet(list, sel, how))} onClear={() => setSel(new Set())} />}
      <label className="flex items-center gap-2 px-1 text-[11px] text-slate-400 cursor-pointer select-none w-fit" data-testid="category-channels-select-shown">
        <input type="checkbox" className="accent-blue-500" checked={allShown} onChange={() => setSel(allShown ? new Set([...sel].filter((x) => !shown.some((c) => c.id === x))) : new Set([...sel, ...shown.map((c) => c.id)]))}
          data-testid="category-channels-select-shown-input" />
        {f ? `Select the ${shown.length} found` : "Select all"} <span className="text-slate-600">· Shift+click ticks a range</span>
      </label>
      <div className="max-h-[50vh] overflow-y-auto overscroll-contain rounded-md border border-white/10" data-testid="category-channels-list">
        {list.map((c, i) => (!f || c.name.toLowerCase().includes(f)) && (
          <div key={c.id} draggable onDragStart={() => setDrag(c.id)} onDragOver={(e) => e.preventDefault()} onDrop={() => onDrop(c)} onDragEnd={() => setDrag(null)}
            className={cx("flex items-center gap-1.5 pl-1 pr-1.5 h-10 border-b border-white/5 last:border-0 text-[13px] text-slate-200 hover:bg-white/5 transition-colors",
              sel.has(c.id) && "bg-blue-500/10", (drag === c.id || (drag !== null && sel.has(drag) && sel.has(c.id))) && "opacity-40")}
            data-testid={`category-channel-${c.id}`}>
            <GripVertical className="w-4 h-4 text-slate-600 cursor-grab shrink-0" />
            <input type="checkbox" className="accent-blue-500 shrink-0" checked={sel.has(c.id)} onChange={() => {}} onClick={(e) => tick(c, e.shiftKey)} data-testid={`category-channel-check-${c.id}`} />
            <span className="font-mono text-[10px] text-slate-500 w-8 text-right shrink-0" data-testid={`category-channel-pos-${c.id}`}>{i + 1}</span>
            {c.logo ? <img src={c.logo} alt="" className="w-6 h-6 object-contain rounded bg-black/30 shrink-0" loading="lazy" onError={(e) => { e.currentTarget.style.visibility = "hidden"; }} /> : <span className="w-6 h-6 shrink-0" />}
            <span className={cx("flex-1 min-w-0 truncate", !c.enabled && "text-slate-500 line-through")} title={c.enabled ? c.name : `${c.name} (disabled)`}>{c.name}</span>
            <button type="button" title="To the top" disabled={i === 0} onClick={() => move(i, 0)} className={btn} data-testid={`category-channel-top-${c.id}`}><ChevronsUp className="w-4 h-4" /></button>
            <button type="button" title="Up" disabled={i === 0} onClick={() => move(i, i - 1)} className={btn} data-testid={`category-channel-up-${c.id}`}><ChevronUp className="w-4 h-4" /></button>
            <button type="button" title="Down" disabled={i === list.length - 1} onClick={() => move(i, i + 1)} className={btn} data-testid={`category-channel-down-${c.id}`}><ChevronDown className="w-4 h-4" /></button>
            <button type="button" title="To the bottom" disabled={i === list.length - 1} onClick={() => move(i, list.length - 1)} className={btn} data-testid={`category-channel-bottom-${c.id}`}><ChevronsDown className="w-4 h-4" /></button>
          </div>
        ))}
      </div>
      <p className="text-[11px] text-slate-500" data-testid="category-channels-hint">
        {list.length} channel{list.length > 1 ? "s" : ""}. Drag or use the arrows (tick several channels to move them together), then Save: apps, playlists, MAG and Enigma2 show them in this order. A channel added later goes at the end.
        {value ? <span className="text-amber-300" data-testid="category-channels-changed"> · order changed, saved with the category</span> : null}
      </p>
    </div>
  );
}
