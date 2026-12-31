import { Fragment } from "react";
import { Server, ArrowRight, Radio, History } from "lucide-react";
import { Button, Input, Select, Toggle } from "../ui";

const ids = (v) => (v.server_ids && v.server_ids.length ? v.server_ids : [1]);
const parentOf = (v, id) => Number((v.server_tree || {})[String(id)] || 0);

/* servers of a channel + where each one takes the stream from (source or another server of the channel) */
export function ServerTree({ value, set, lookups }) {
  const servers = lookups.servers || [];
  const sel = ids(value);
  const tree = value.server_tree || {};
  const feed = (value.feed_ids || []).map(Number);
  // at least one server of the channel keeps its viewers
  const feedToggle = (id, on) => (on ? sel.some((x) => x !== id && !feed.includes(x)) && set("feed_ids", [...feed, id]) : set("feed_ids", feed.filter((x) => x !== id)));
  const name = (id) => servers.find((s) => s.id === id)?.name || `#${id}`;
  const toggle = (id) => {
    const next = sel.includes(id) ? sel.filter((x) => x !== id) : [...sel, id];
    if (next.length === 0) return;
    const t = {};
    Object.entries(tree).forEach(([k, p]) => { if (next.includes(Number(k)) && next.includes(Number(p))) t[k] = Number(p); });
    set("server_ids", next);
    set("server_tree", t);
    set("feed_ids", feed.filter((x) => next.includes(x)));
    if (value.archive_server_id && !next.includes(value.archive_server_id)) set("archive_server_id", next[0]);
  };
  const setParent = (id, p) => {
    const t = { ...tree };
    if (Number(p)) t[String(id)] = Number(p); else delete t[String(id)];
    set("server_tree", t);
  };
  // a server cannot take the stream from itself or from one of its own children
  const below = (id) => {
    const out = new Set([id]);
    let grew = true;
    while (grew) {
      grew = false;
      sel.forEach((s) => { if (!out.has(s) && out.has(parentOf(value, s))) { out.add(s); grew = true; } });
    }
    return out;
  };
  const roots = sel.filter((id) => !parentOf(value, id) || !sel.includes(parentOf(value, id)));
  const children = (id) => sel.filter((s) => parentOf(value, s) === id);
  const branch = (id, depth) => (
    <Fragment key={id}>
      <div className="flex items-center gap-1.5 text-[11px] font-mono" style={{ paddingLeft: depth * 18 }} data-testid={`tree-node-${id}`}>
        <ArrowRight className="w-3 h-3 text-slate-600" /><Server className="w-3 h-3 text-blue-300" /><span className="text-slate-200">{name(id)}</span>
        {Number(value.archive_server_id) === id && value.tv_archive && <span className="text-[10px] text-amber-300">· records timeshift</span>}
        {feed.includes(id) && sel.length > 1 && <span className="text-[10px] text-sky-300" data-testid={`tree-feed-tag-${id}`}>· no viewers</span>}
      </div>
      {children(id).map((c) => branch(c, depth + 1))}
    </Fragment>
  );
  const anyParent = sel.some((id) => parentOf(value, id));
  const created = value.stream_type === "created";
  return (
    <div className="space-y-3" data-testid="server-tree">
      {created && sel.length > 1 && (
        <p className="text-[11px] text-slate-400" data-testid="tree-created-hint">
          A server without the files takes the channel through the server that has them (Its own files = the files saved on that server): its viewers use its own bandwidth, the server with the files sends it the channel only once.
        </p>
      )}
      <div className="flex flex-wrap gap-1.5">
        {servers.map((s) => {
          const on = sel.includes(s.id);
          return (
            <button type="button" key={s.id} onClick={() => toggle(s.id)} data-testid={`server-pick-${s.id}`}
              className={`px-2 py-1 rounded text-[11px] border transition-colors ${on ? "bg-blue-600/25 border-blue-500/50 text-blue-200" : "border-white/10 text-slate-400 hover:text-slate-200"}`}>
              {s.name}{s.role === "main" ? " (main)" : ""}
            </button>
          );
        })}
      </div>
      <div className="rounded-md border border-white/10 divide-y divide-white/5">
        {sel.map((id) => {
          const blocked = below(id);
          return (
            <div key={id} className="flex flex-col sm:flex-row sm:items-center gap-2 px-3 py-2" data-testid={`tree-row-${id}`}>
              <span className="text-xs font-medium sm:w-40 truncate">{name(id)}</span>
              <span className="text-[11px] text-slate-500 shrink-0">takes the stream from</span>
              <div className="sm:w-56">
                <Select data-testid={`tree-parent-${id}`} value={parentOf(value, id) || ""} placeholder={created ? "Its own files" : "The source directly"}
                  onChange={(e) => setParent(id, e.target.value)}
                  options={sel.filter((x) => !blocked.has(x)).map((x) => ({ value: x, label: name(x) }))} />
              </div>
              {sel.length > 1 && (
                <div className="sm:ml-auto" title="Its viewers go to the other servers of the channel: it only sends the channel to the servers that take it through it">
                  <Toggle testid={`tree-feed-${id}`} checked={feed.includes(id)}
                    onChange={(x) => feedToggle(id, x)} label="No viewers here" />
                </div>
              )}
            </div>
          );
        })}
      </div>
      <div className="rounded-md bg-black/20 px-3 py-2 space-y-1" data-testid="tree-preview">
        <div className="flex items-center gap-1.5 text-[11px] font-mono text-emerald-300"><Radio className="w-3 h-3" />{created ? "Files" : "Source"}</div>
        {roots.map((id) => branch(id, 1))}
      </div>
      {anyParent && (
        <div className="space-y-1">
          <Toggle testid="field-tree_fallback" checked={!!value.tree_fallback} onChange={(x) => set("tree_fallback", x)} label="If the parent server fails, take the source directly" />
          <p className="text-[10px] text-slate-500">Must be on for the fallback to work. Off: the channel stops on that server until its parent is back. When the parent works again, the server goes back to it by itself.</p>
        </div>
      )}
    </div>
  );
}

/* catch-up recording: duration chosen by the admin, recorded on one server of the channel */
export function TimeshiftField({ value, set, lookups }) {
  const servers = lookups.servers || [];
  const sel = ids(value);
  const on = !!value.tv_archive;
  const enable = (x) => {
    set("tv_archive", x);
    if (x && !sel.includes(Number(value.archive_server_id))) set("archive_server_id", sel[0]);
  };
  // an on demand channel starts only with its viewers: it cannot record (saved without timeshift)
  if (value.on_demand) return (
    <div className="space-y-2 rounded-md border border-amber-500/25 bg-amber-500/[0.06] px-3 py-2.5" data-testid="timeshift-blocked">
      <p className="flex gap-1.5 text-[11px] text-amber-200"><History className="w-3.5 h-3.5 shrink-0 mt-px" />
        On demand: the channel starts only when someone watches, so it cannot record timeshift.</p>
      <Button onClick={() => { set("on_demand", false); enable(true); }} data-testid="timeshift-make-247-btn">Switch to 24/7 and record timeshift</Button>
    </div>
  );
  return (
    <div className="space-y-3" data-testid="timeshift-field">
      <Toggle testid="field-tv_archive" checked={on} onChange={enable} label="Record this channel for timeshift (catch-up)" />
      {on && (
        <div className="grid sm:grid-cols-2 gap-3">
          <div className="space-y-1">
            <span className="text-[11px] text-slate-400">Keep recordings for (days) *</span>
            <Input data-testid="field-tv_archive_days" type="number" min="1" max="365" value={value.tv_archive_days || ""} placeholder="e.g. 3"
              onChange={(e) => set("tv_archive_days", e.target.value === "" ? 0 : Number(e.target.value))} />
          </div>
          <div className="space-y-1">
            <span className="text-[11px] text-slate-400">Recorded on</span>
            <Select data-testid="field-archive_server_id" value={value.archive_server_id ?? ""} placeholder="Choose a server"
              onChange={(e) => set("archive_server_id", e.target.value ? Number(e.target.value) : null)}
              options={sel.map((id) => ({ value: id, label: servers.find((s) => s.id === id)?.name || `#${id}` }))} />
          </div>
          <p className="sm:col-span-2 flex gap-1.5 text-[10px] text-slate-500"><History className="w-3 h-3 shrink-0 mt-0.5" />
            The channel stays live on that server to record. Older recordings are deleted automatically. About 1 GB per hour for a 2–3 Mb/s channel.
            If the disk gets too full (Settings › Streaming › Timeshift), recording stops and you are warned.</p>
        </div>
      )}
    </div>
  );
}
