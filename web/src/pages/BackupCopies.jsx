import { useState } from "react";
import { Send } from "lucide-react";
import { api, fmt } from "../api";
import { Button, Status, Toggle, useToast } from "../ui";

// how many servers hold a backup (Backups list badge)
export const copiedOn = (c, name) => (c?.servers || []).filter((s) => s.copies.includes(name)).length;

function ServerRow({ s, running }) {
  const [st, label] = running ? ["connecting", "Sending"] : s.ok === null ? ["pending", "Not yet"] : s.ok ? ["done", "Up to date"] : ["failed", "Error"];
  const n = s.copies.length;
  return (
    <div className="flex flex-wrap items-center gap-x-3 gap-y-1 p-3 text-xs" data-testid={`backup-copy-server-${s.id}`}>
      <span className="text-slate-200 font-medium min-w-[110px]">{s.name || `Server ${s.id}`}</span>
      <Status value={st} label={label} testid={`backup-copy-status-${s.id}`} />
      <span className="text-slate-400" data-testid={`backup-copy-count-${s.id}`}>{n} {n === 1 ? "copy" : "copies"}</span>
      {s.free_gb !== null && <span className="text-slate-500" data-testid={`backup-copy-free-${s.id}`}>{s.free_gb} GB free</span>}
      {s.at && <span className="text-slate-500 sm:ml-auto">checked {fmt.dateTime(s.at * 1000)}{s.sent ? ` · ${s.sent} sent` : ""}</span>}
      {s.error && <div className="basis-full text-rose-300" data-testid={`backup-copy-error-${s.id}`}>{s.error}</div>}
    </div>
  );
}

export function BackupCopies({ c, keep, reload }) {
  const toast = useToast();
  const [busy, setBusy] = useState(false);
  const later = () => setTimeout(reload, 600);
  const turn = async (on) => {
    if (busy) return;
    setBusy(true);
    try {
      await api("/admin/settings", { method: "PUT", body: { backup_copy_servers: on } });
      if (on) await api("/admin/backups/copy", { method: "POST", body: {} });
      toast(on ? "On: the backups are being sent to every server" : "Off: no more copies are sent (the copies already on the servers stay there)");
      later();
    } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const now = async () => {
    try { await api("/admin/backups/copy", { method: "POST", body: {} }); toast("Sending the backups to every server"); later(); }
    catch (e) { toast(e.message, "err"); }
  };
  return (
    <div className="space-y-3 border-t border-white/5 pt-4" data-testid="backup-copies">
      <Toggle checked={c.enabled} onChange={turn} testid="backup-copy-toggle" label={<span className="font-medium text-slate-200">Keep a copy on every server</span>} />
      <p className="text-[11px] text-slate-500 max-w-3xl">
        After each backup, the backups kept here are also sent to every other server of the Servers page (folder /var/backups/nexpanel, root only).
        Old copies are removed there after the same Keep ({keep} {keep === 1 ? "day" : "days"}), only once the new ones have arrived: if this server goes down,
        every server keeps its last copies. To bring one back, copy it from a server to your computer, then Upload a backup (here or on a new main server) and Restore.
      </p>
      {c.enabled && (
        <div className="rounded-md border border-white/5 divide-y divide-white/5" data-testid="backup-copy-servers">
          {!c.servers.length && <div className="p-3 text-xs text-slate-500">No other server yet: add one in Servers.</div>}
          {c.servers.map((s) => <ServerRow key={s.id} s={s} running={c.running} />)}
        </div>
      )}
      {c.enabled && c.servers.length > 0 && (
        <Button icon={Send} loading={c.running} disabled={c.running} onClick={now} data-testid="backup-copy-now-btn">{c.running ? "Sending..." : "Send to the servers now"}</Button>
      )}
    </div>
  );
}
