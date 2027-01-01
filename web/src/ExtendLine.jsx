import { useEffect, useState } from "react";
import { AlertTriangle, ArrowRight, CalendarCheck, Check } from "lucide-react";
import { api, fmt } from "./api";
import { Button, Modal, cx } from "./ui";

const left = (q) => (!q.current_expires_at ? "never expires" : q.days_left >= 1 ? `${q.days_left} day${q.days_left > 1 ? "s" : ""} left` : q.hours_left > 0 ? `${q.hours_left} h left` : "expired");
const conn = (n) => `${n} connection${n > 1 ? "s" : ""}`;
// what the renewal adds: "1 month (31 days)", "30 days"
const added = (q) => `${fmt.pkgDur({ duration_months: q.months, duration_days: q.days })}${q.months ? ` (${q.added_days} days)` : ""}`;

function PackageCard({ p, on, line, cost, pick }) {
  const change = line.max_connections !== p.max_connections;
  return (
    <button type="button" onClick={pick} data-testid={`extend-pkg-${p.id}`}
      className={cx("text-left rounded-md border px-3 py-2.5 transition-colors", on ? "border-blue-500/60 bg-blue-500/10" : "border-white/10 bg-side hover:border-white/25")}>
      <div className="flex items-center justify-between gap-2">
        <span className="text-xs font-semibold text-slate-100 truncate">{p.name}</span>
        {on && <Check className="w-3.5 h-3.5 text-blue-300 shrink-0" />}
      </div>
      <div className="text-[11px] font-mono text-slate-400 mt-0.5">{fmt.pkgDur(p)} · {conn(p.max_connections)}{cost ? ` · ${fmt.credits(p.credit_cost)} cr` : ""}</div>
      <div className="flex flex-wrap gap-1 mt-1.5">
        {line.package_id === p.id && <span className="px-1.5 py-px rounded text-[10px] bg-emerald-500/15 text-emerald-300">Current package</span>}
        {change && <span className="px-1.5 py-px rounded text-[10px] bg-amber-500/15 text-amber-300">{line.max_connections} → {p.max_connections} conn.</span>}
      </div>
    </button>
  );
}

function Result({ q, cost }) {
  if (q.error) return <p className="text-xs text-rose-300" data-testid="extend-error">{q.error}</p>;
  const lost = !q.carried && q.days_left > 0;
  return (
    <div className="space-y-2" data-testid="extend-result">
      <div className="rounded-md border border-white/10 bg-side p-3 grid grid-cols-[1fr_auto_1fr] items-center gap-3">
        <div><div className="text-[10px] uppercase tracking-wider text-slate-500">Now</div>
          <div className="font-mono text-xs text-slate-200" data-testid="extend-current">{q.current_expires_at ? fmt.expiry(q.current_expires_at) : "Never"}</div>
          <div className="text-[11px] text-slate-500">{conn(q.conn_from)} · {left(q)}</div></div>
        <ArrowRight className="w-4 h-4 text-slate-500" />
        <div><div className="text-[10px] uppercase tracking-wider text-slate-500">After renewal</div>
          <div className="font-mono text-xs text-emerald-300" data-testid="extend-new-expiry">{fmt.expiry(q.new_expires_at)}</div>
          <div className="text-[11px] text-slate-500" data-testid="extend-added">{conn(q.conn_to)} · +{added(q)}</div></div>
      </div>
      {!q.current_expires_at && (
        <div className="rounded-md border border-amber-500/40 bg-amber-500/10 p-3 flex gap-2 text-xs text-amber-100" data-testid="extend-never-warning">
          <AlertTriangle className="w-4 h-4 shrink-0 mt-0.5 text-amber-300" />
          <div><div className="font-semibold">This line never expires today</div>
            <div>After this renewal it gets a fixed expiry date: <b>{fmt.expiry(q.new_expires_at)}</b>. To keep it without an end date, cancel and leave it as it is.</div></div>
        </div>
      )}
      {q.carried && q.days_left > 0 && (
        <p className="text-[11px] text-emerald-300/90 flex items-center gap-1.5" data-testid="extend-carry-info"><CalendarCheck className="w-3.5 h-3.5" />Same number of connections: the {q.days_left} days left are kept and {added(q)} is added on top.</p>
      )}
      {!q.carried && (
        <div className={cx("rounded-md border p-3 flex gap-2 text-xs", lost ? "border-amber-500/40 bg-amber-500/10 text-amber-100" : "border-white/10 bg-side text-slate-300")} data-testid="extend-conn-warning">
          <AlertTriangle className={cx("w-4 h-4 shrink-0 mt-0.5", lost ? "text-amber-300" : "text-slate-400")} />
          <div>
            <div className="font-semibold">Connections change from {q.conn_from} to {q.conn_to}</div>
            {lost ? <div>The <b>{q.days_left} days left</b> on the current plan are <b>not carried over</b>: the new period starts today and ends on {fmt.expiry(q.new_expires_at)}.</div>
              : <div>The new period starts today.</div>}
          </div>
        </div>
      )}
      {cost && (
        <div className="flex items-center justify-between text-xs rounded-md border border-white/10 bg-side px-3 py-2" data-testid="extend-cost">
          <span className="text-slate-400">Cost <b className="text-slate-100 font-mono">{fmt.credits(q.cost)}</b> credit(s)</span>
          <span className={cx("font-mono", q.credits_after < 0 ? "text-rose-300" : "text-slate-300")}>Balance {fmt.credits(q.credits)} → {fmt.credits(q.credits_after)}</span>
        </div>
      )}
      {cost && q.credits_after < 0 && <p className="text-[11px] text-rose-300" data-testid="extend-no-credits">Not enough credits for this package.</p>}
    </div>
  );
}

// Renew a line with a package (admin: base "/admin", reseller: base "/reseller" with credits)
export function ExtendModal({ line, base, packages, cost, onClose, onDone, toast }) {
  const list = (packages || []).filter((p) => !p.is_trial && p.enabled !== false);
  const [pid, setPid] = useState(null);
  const [q, setQ] = useState(null);
  const [busy, setBusy] = useState(false);
  useEffect(() => { setPid(line && list.some((p) => p.id === line.package_id) ? line.package_id : null); setQ(null); }, [line?.id]); // eslint-disable-line react-hooks/exhaustive-deps
  useEffect(() => {
    if (!line || !pid) return;
    setQ(null);
    api(`${base}/lines/${line.id}/extend`, { query: { package_id: pid } }).then(setQ).catch((e) => setQ({ error: e.message }));
  }, [line, pid, base]);
  const go = async () => {
    setBusy(true);
    try { await api(`${base}/lines/${line.id}/extend`, { method: "POST", body: { package_id: pid } }); toast(`${line.username} renewed until ${fmt.expiry(q.new_expires_at)}`); onDone(); } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const lost = q && !q.error && !q.carried && q.days_left > 0;
  const blocked = !q || q.error || (cost && q.credits_after < 0);
  return (
    <Modal open={!!line} onClose={onClose} title={`Renew · ${line?.username}`} testid="extend-modal"
      footer={<><Button onClick={onClose} data-testid="extend-cancel-btn">Cancel</Button>
        <Button variant="primary" loading={busy} disabled={!!blocked} onClick={go} data-testid="extend-confirm-btn">{lost ? `Renew (${q.days_left} days lost)` : "Renew"}</Button></>}>
      <div className="space-y-1.5">
        <div className="text-[11px] font-medium uppercase tracking-wider text-slate-400">Which package do you want to apply?</div>
        {list.length === 0 ? <p className="text-xs text-slate-500" data-testid="extend-no-package">No package can be used to renew yet.</p> : (
          <div className="grid sm:grid-cols-2 gap-2 max-h-64 overflow-y-auto pr-1" data-testid="extend-packages">
            {list.map((p) => <PackageCard key={p.id} p={p} on={pid === p.id} line={line || {}} cost={cost} pick={() => setPid(p.id)} />)}
          </div>
        )}
      </div>
      {pid && (q ? <Result q={q} cost={cost} /> : <p className="text-xs text-slate-500">Calculating…</p>)}
      {!pid && list.length > 0 && <p className="text-[11px] text-slate-500">Days left are kept when the package has the same number of connections as the line.</p>}
      {list.length > 0 && <p className="text-[11px] text-slate-500" data-testid="extend-bouquets-info">Bouquets: the line keeps the ones it has that are in the new package (none of them: it gets the package's).</p>}
    </Modal>
  );
}
