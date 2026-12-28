import { useNavigate } from "react-router-dom";
import { useState } from "react";
import { Eye, Unplug } from "lucide-react";
import { api, fmt } from "./api";
import { Confirm, Go, IconBtn, Modal, cx, usePoll, useToast } from "./ui";
import { GeoBadge } from "./pages/Connections";
import { useLookups } from "./Resource";

/* Tap the Viewers / Clients count of a channel, movie, episode or series: who watches it now (like XUI), refreshed
   every 3 seconds, each one can be disconnected */
function ViewersList({ kind, id, title, onClose }) {
  const toast = useToast();
  const [rows, setRows] = useState(null);
  const [kill, setKill] = useState(null);
  const [lk] = useLookups(true);
  const load = () => api(`/admin/connections?t=${kind}&id=${id}`).then(setRows).catch(() => setRows([]));
  usePoll(load, 3000, [kind, id]);
  const server = (r) => (lk.servers || []).find((s) => String(s.id) === String(r.node || 1))?.name || "Main server";
  const doKill = async () => {
    try { await api(`/admin/connections/${encodeURIComponent(kill.conn_id)}`, { method: "DELETE" }); toast("Connection closed"); load(); } catch (e) { toast(e.message, "err"); }
    setKill(null);
  };
  return (
    <>
      <Modal open onClose={onClose} wide title={`Connected clients (${rows?.length ?? "…"}) · ${title}`} testid="viewers-modal">
        <p className="text-[11px] text-slate-500 mb-2">Refreshes every 3 seconds.</p>
        {rows && !rows.length && <p className="text-sm text-slate-400" data-testid="viewers-empty">Nobody is watching now.</p>}
        <div className="space-y-1.5" data-testid="viewers-list">
          {(rows || []).map((r) => (
            <div key={r.conn_id} className="flex flex-wrap items-center gap-x-4 gap-y-1 rounded-md border border-white/10 px-3 py-2 text-xs" data-testid={`viewer-${r.conn_id}`}>
              <Go to={`/lines?open=${r.line_id}&q=${encodeURIComponent(r.username || "")}`} className="font-mono text-blue-300 min-w-[7rem]" testid={`viewer-line-${r.conn_id}`}>{r.username}</Go>
              {r.is_restreamer && <span className="px-1.5 py-0.5 rounded border border-cyan-500/30 bg-cyan-500/10 text-[10px] font-medium text-cyan-300" data-testid={`viewer-restreamer-${r.conn_id}`}>Restreamer</span>}
              <span className="inline-flex items-center gap-1.5 font-mono text-slate-200">{r.ip}<GeoBadge r={r} /></span>
              {kind === "server" ? <span className="text-slate-200 truncate max-w-[16rem]" data-testid={`viewer-content-${r.conn_id}`}><span className="text-[10px] uppercase tracking-wider text-slate-500 mr-1.5">{r.type}</span>{r.content_name}</span>
                : <span className="font-mono text-[11px] text-slate-400">{server(r)}</span>}
              {kind === "series" && <span className="text-slate-400">{(r.content_name || "").match(/S\d+E\d+$/)?.[0]}</span>}
              <span className="text-slate-400 truncate max-w-[16rem]" title={r.ua}>{r.ua || "—"}</span>
              <span className="font-mono text-emerald-300">{fmt.dur(r.duration)}</span>
              <span className="ml-auto"><IconBtn icon={Unplug} tone="danger" title="Disconnect" data-testid={`viewer-kill-${r.conn_id}`} onClick={() => setKill(r)} /></span>
            </div>
          ))}
        </div>
      </Modal>
      <Confirm open={!!kill} title="Disconnect viewer" message={`Close the connection of "${kill?.username}" watching ${kill?.content_name}?`} onCancel={() => setKill(null)} onConfirm={doKill} />
    </>
  );
}

export function ViewersCount({ n, kind, id, title, testid }) {
  const [open, setOpen] = useState(false);
  const nav = useNavigate();
  // a server: Live Connections filtered on it
  const show = () => (kind === "server" ? nav(`/connections?node=${id}`) : setOpen(true));
  return (
    <>
      <button type="button" disabled={!n} onClick={(e) => { e.stopPropagation(); show(); }} data-testid={testid} title={n ? `${n} watching now: tap to see who` : "Nobody watching"}
        className={cx("inline-flex items-center gap-1 rounded px-1.5 py-1 -mx-1.5 font-mono text-[11px] transition-colors", n ? "text-blue-300 hover:bg-blue-500/15 underline decoration-dotted underline-offset-2" : "text-slate-600 cursor-default")}>
        <Eye className="w-3 h-3" />{n}
      </button>
      {open && <ViewersList kind={kind} id={id} title={title} onClose={() => setOpen(false)} />}
    </>
  );
}
