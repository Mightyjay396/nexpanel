import { useCallback, useEffect, useRef, useState } from "react";
import { CircleArrowUp, CircleCheck, Clock, ExternalLink, RefreshCw, TriangleAlert } from "lucide-react";
import { api, fmt } from "../api";
import { Button, Card, CopyBtn, Modal, PageHead, Status, cx, usePoll, useToast } from "../ui";

const DEFAULT_REPO = "Mightyjay396/nexpanel";
const ROLE = { main: "Main server", lb: "Load balancer", proxy: "Proxy server" };
const SRV_STATE = { pending: ["pending", "Waiting"], updating: ["installing", "Updating"], done: ["done", "Updated"], skipped: ["idle", "Skipped"], failed: ["failed", "Failed"] };

// one-click updates from GitHub: main server first, then load balancers and proxies one at a time
export default function Updates() {
  const [d, setD] = useState(null);
  const [busy, setBusy] = useState("");
  const [ask, setAsk] = useState(false);
  const [lost, setLost] = useState(false);
  const first = useRef(null);
  const toast = useToast();
  const running = d?.job?.status === "running";
  const load = useCallback(() => api("/admin/update").then((x) => {
    first.current = first.current || x.current;
    setD(x); setLost(false);
  }).catch((e) => (running ? setLost(true) : toast(e.message, "err"))), [running, toast]);
  usePoll(load, running ? 2500 : 30000, [load, running]);
  const jobState = d?.job ? `${d.job.id}:${d.job.status}` : "";
  useEffect(() => { if (jobState) window.dispatchEvent(new Event("np:update")); }, [jobState]);
  const act = (what, msg) => {
    setBusy(what);
    return api(`/admin/update/${what}`, { method: "POST" })
      .then((x) => { setD(x); if (msg) toast(msg); window.dispatchEvent(new Event("np:update")); })
      .catch((e) => toast(e.message, "err"))
      .finally(() => { setBusy(""); setAsk(false); });
  };
  if (!d) return <div className="p-6 text-xs text-slate-500" data-testid="updates-loading">Loading…</div>;
  const target = d.update_available ? d.latest.version : d.current;
  return (
    <div className="p-4 sm:p-6 space-y-5 max-w-5xl" data-testid="updates-page">
      <PageHead title="Updates" sub="New NexPanel versions are published on GitHub. Nothing is installed until you click Update.">
        <Button icon={RefreshCw} loading={busy === "check"} onClick={() => act("check")} data-testid="updates-check-btn">Check now</Button>
      </PageHead>
      {first.current && d.current !== first.current && <Reloaded v={d.current} />}
      {lost && <Note tone="blue" testid="updates-restarting">The panel is restarting with the new version. This page reconnects by itself.</Note>}
      <Versions d={d} />
      {(!d.configured || !d.updater) && <Setup repo={d.repo || DEFAULT_REPO} />}
      <Available d={d} running={running} busy={busy} onUpdate={() => setAsk(true)} onLater={() => act("later", "We'll remind you tomorrow")} />
      {d.job && <Job job={d.job} mainLog={d.main_log} />}
      <Servers servers={d.servers} job={running || d.job?.status === "failed" ? d.job : null} />
      <ConfirmUpdate open={ask} d={d} target={target} busy={busy === "start"} onCancel={() => setAsk(false)} onOk={() => act("start", "Update started")} />
    </div>
  );
}

function Note({ tone = "amber", testid, children }) {
  const c = tone === "amber" ? "bg-amber-500/10 border-amber-500/30 text-amber-100" : "bg-blue-500/10 border-blue-500/30 text-blue-100";
  return <div className={cx("rounded-lg border px-4 py-3 text-xs leading-relaxed", c)} data-testid={testid}>{children}</div>;
}

function Reloaded({ v }) {
  return (
    <Note tone="blue" testid="updates-reload-note">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <span>The main server now runs NexPanel {v}. Reload the page to use the new version of the panel.</span>
        <Button variant="primary" onClick={() => window.location.reload()} data-testid="updates-reload-btn">Reload</Button>
      </div>
    </Note>
  );
}

function Versions({ d }) {
  return (
    <div className="grid grid-cols-1 sm:grid-cols-3 gap-3">
      <Stat label="Installed" value={d.current} testid="updates-current-version" />
      <Stat label="Latest on GitHub" value={d.latest ? d.latest.version : "—"} testid="updates-latest-version" accent={d.update_available} />
      <Card className="p-4" data-testid="updates-last-check">
        <div className="text-[11px] uppercase tracking-wider text-slate-500">Last check</div>
        <div className="mt-1 text-sm text-slate-200 font-mono">{d.checked_at ? fmt.dateTime(d.checked_at * 1000) : "Not checked yet"}</div>
        {d.error && <div className="mt-1 text-[11px] text-amber-300" data-testid="updates-check-error">{d.error}</div>}
        <div className="mt-1 text-[11px] text-slate-500">Checked automatically every 6 hours</div>
      </Card>
    </div>
  );
}

function Stat({ label, value, testid, accent }) {
  return (
    <Card className={cx("p-4", accent && "border-blue-500/40")}>
      <div className="text-[11px] uppercase tracking-wider text-slate-500">{label}</div>
      <div className={cx("mt-1 font-mono text-2xl font-bold", accent ? "text-blue-300" : "text-slate-100")} data-testid={testid}>{value}</div>
    </Card>
  );
}

function Setup({ repo }) {
  const cmd = `curl -fsSL https://raw.githubusercontent.com/${repo}/main/install.sh | sudo bash`;
  return (
    <Note testid="updates-setup-note">
      <div className="font-semibold mb-1">One-click updates are not set up on this server yet</div>
      <div className="text-amber-100/80 mb-2">Run the installer once on the main server (as root). It keeps your data, ports and passwords, and adds the updater used by this page.</div>
      <div className="flex items-center gap-2 rounded-md bg-black/40 border border-white/10 px-3 py-2 font-mono text-[11px] text-slate-200">
        <span className="flex-1 break-all" data-testid="updates-setup-cmd">{cmd}</span>
        <CopyBtn text={cmd} what="Command copied" testid="updates-setup-copy-btn" />
      </div>
    </Note>
  );
}

function Available({ d, running, busy, onUpdate, onLater }) {
  if (d.update_available) {
    const r = d.latest;
    const blocked = running || !r.has_files || !d.updater;
    return (
      <Card className="p-5 space-y-4 border-blue-500/30" data-testid="updates-available-card">
        <div className="flex flex-col sm:flex-row sm:items-start justify-between gap-3">
          <div>
            <div className="flex items-center gap-2 text-blue-200"><CircleArrowUp className="w-5 h-5" /><span className="font-mono text-[15px] font-semibold" data-testid="updates-available-title">{d.main_behind ? `The update to NexPanel ${r.version} did not finish` : `NexPanel ${r.version} is available`}</span></div>
            <div className="mt-1 text-[11px] text-slate-500">{r.name !== r.tag ? `${r.name} · ` : ""}Published {fmt.date(r.published_at)}
              {r.url && <a href={r.url} target="_blank" rel="noreferrer" className="ml-2 inline-flex items-center gap-1 text-blue-300 hover:underline" data-testid="updates-release-link">Release page <ExternalLink className="w-3 h-3" /></a>}
            </div>
          </div>
          <div className="flex gap-2">
            <Button variant="primary" icon={CircleArrowUp} disabled={blocked} loading={busy === "start"} onClick={onUpdate} data-testid="updates-start-btn">Update now</Button>
            {!d.main_behind && <Button icon={Clock} disabled={running} loading={busy === "later"} onClick={onLater} data-testid="updates-later-btn">Later</Button>}
          </div>
        </div>
        {d.main_behind && <div className="text-[11px] text-amber-300" data-testid="updates-main-behind">The streaming engine of the main server did not switch to {r.version}. Update now runs it again on the main server first; the other servers are updated after it.</div>}
        {d.snoozed && <div className="text-[11px] text-slate-400" data-testid="updates-snoozed">Postponed: the reminder in the top bar comes back tomorrow. You can still update from here at any time.</div>}
        {!r.has_files && <div className="text-[11px] text-amber-300" data-testid="updates-no-files">The files of this release are still being prepared on GitHub. Check again in a few minutes.</div>}
        <Notes text={r.notes} />
      </Card>
    );
  }
  if (d.servers_behind > 0) {
    return (
      <Card className="p-5 flex flex-col sm:flex-row sm:items-center justify-between gap-3 border-amber-500/30" data-testid="updates-behind-card">
        <div className="flex items-center gap-2 text-amber-200 text-sm"><TriangleAlert className="w-4 h-4" />
          <span>{d.servers_behind} server(s) still run an older streaming engine than the main server ({d.current}).</span></div>
        <Button variant="primary" disabled={running} loading={busy === "start"} onClick={onUpdate} data-testid="updates-servers-btn">Update servers</Button>
      </Card>
    );
  }
  return (
    <Card className="p-5 flex items-center gap-2 text-sm text-emerald-300" data-testid="updates-uptodate">
      <CircleCheck className="w-4 h-4" /> NexPanel is up to date ({d.current}) on every online server.
    </Card>
  );
}

function Notes({ text }) {
  if (!text) return <div className="text-xs text-slate-500" data-testid="updates-notes-empty">No release notes.</div>;
  return (
    <div data-testid="updates-notes">
      <div className="text-[11px] uppercase tracking-wider text-slate-500 mb-1.5">What's new</div>
      <div className="max-h-72 overflow-y-auto break-words rounded-md bg-black/30 border border-white/10 p-3 text-[12px] leading-relaxed text-slate-300">
        {text.trim().split("\n").map((l, i) => /^#+\s/.test(l)
          ? <div key={i} className="text-slate-100 font-semibold mt-2 first:mt-0">{l.replace(/^#+\s*/, "")}</div>
          : <div key={i} className="whitespace-pre-wrap">{l || "\u00a0"}</div>)}
      </div>
    </div>
  );
}

const JOB_STATUS = { running: ["installing", "In progress"], done: ["done", "Finished"], failed: ["failed", "Stopped"] };

function Job({ job, mainLog }) {
  const [st, label] = JOB_STATUS[job.status] || ["idle", job.status];
  const n = job.servers.length, ok = job.servers.filter((s) => s.state === "done").length;
  return (
    <Card className="p-5 space-y-4" data-testid="updates-job-card">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div className="font-mono text-sm font-semibold text-slate-100">Update to {job.version} <span className="text-slate-500 font-normal">· {fmt.dateTime(job.created_at)} by {job.created_by || "—"}</span></div>
        <Status value={st} label={label} testid="updates-job-status" />
      </div>
      <div className="grid grid-cols-1 sm:grid-cols-2 gap-2">
        <Step n="1" title="Main server" testid="updates-step-main"
          state={job.stage === "main" ? (job.status === "failed" ? "failed" : "active") : "done"} />
        <Step n="2" title={`Load balancers & proxies, one by one (${ok}/${n})`} testid="updates-step-servers"
          state={job.stage === "main" ? "wait" : job.stage === "done" ? "done" : job.status === "failed" ? "failed" : "active"} />
      </div>
      <EngineNote log={mainLog} />
      <pre className="max-h-64 overflow-y-auto whitespace-pre-wrap break-words rounded-md bg-black/40 border border-white/10 p-3 text-[11px] leading-relaxed text-slate-300 font-mono" data-testid="updates-job-log">{job.log || "…"}</pre>
      {mainLog && (
        <details className="group" data-testid="updates-main-log">
          <summary className="cursor-pointer text-[11px] text-slate-400 hover:text-slate-200">Main server installer output</summary>
          <pre className="mt-2 max-h-72 overflow-y-auto whitespace-pre-wrap break-words rounded-md bg-black/40 border border-white/10 p-3 text-[11px] text-slate-400 font-mono">{mainLog}</pre>
        </details>
      )}
    </Card>
  );
}

const ENGINE_NOTE = [
  [/Streaming engine: unchanged/, "kept", "border-emerald-500/30 bg-emerald-500/10 text-emerald-200", "Streaming engine left running on the main server: channels stayed connected to their sources, uptime keeps counting"],
  [/Streaming engine: seamless switch/, "switched", "border-blue-500/30 bg-blue-500/10 text-blue-200", "New streaming engine on the main server: switched without cutting viewers, channels keep their uptime"],
  [/Streaming engine: restarted/, "restarted", "border-amber-500/30 bg-amber-500/10 text-amber-200", "Streaming engine restarted on the main server: channels reconnected to their sources"],
];

// what the update did to the main server's streaming engine (from the installer output)
function EngineNote({ log }) {
  const m = log && ENGINE_NOTE.find(([re]) => re.test(log));
  if (!m) return null;
  return <div className={cx("rounded-md border px-3 py-2 text-xs", m[2])} data-testid="updates-engine-note" data-state={m[1]}>{m[3]}</div>;
}

const STEP = { done: "border-emerald-500/30 text-emerald-300", active: "border-blue-500/40 text-blue-200", failed: "border-rose-500/40 text-rose-300", wait: "border-white/10 text-slate-500" };

function Step({ n, title, state, testid }) {
  return (
    <div className={cx("flex items-center gap-3 rounded-md border px-3 py-2 text-xs", STEP[state])} data-testid={testid} data-state={state}>
      <span className={cx("w-6 h-6 shrink-0 rounded-full border flex items-center justify-center font-mono", state === "active" && "animate-pulse")}>{state === "done" ? "✓" : n}</span>
      <span>{title}</span>
    </div>
  );
}

function Servers({ servers, job }) {
  const byId = Object.fromEntries((job?.servers || []).map((s) => [s.id, s]));
  return (
    <Card className="overflow-hidden" data-testid="updates-servers">
      <div className="px-4 py-3 border-b border-white/10 font-mono text-sm font-semibold text-slate-200">Servers</div>
      <div className="divide-y divide-white/5">
        {servers.map((s) => {
          const j = byId[s.id];
          const [js, jl] = j ? SRV_STATE[j.state] || ["idle", j.state] : [];
          return (
            <div key={s.id} className="px-4 py-2.5 flex flex-wrap items-center gap-x-4 gap-y-1 text-xs" data-testid={`updates-server-${s.id}`}>
              <span className="flex-1 min-w-[140px] text-slate-200 font-medium">{s.name}<span className="ml-2 text-[11px] text-slate-500">{ROLE[s.role] || s.role}</span></span>
              <Status value={s.online ? "online" : "offline"} testid={`updates-server-${s.id}-online`} />
              <span className={cx("w-36 font-mono", s.outdated ? "text-amber-300" : "text-slate-400")} data-testid={`updates-server-${s.id}-version`}>
                {s.version || "—"}
                {s.engine && s.engine !== s.version && <span className="ml-1.5 text-[10px] text-slate-500" data-testid={`updates-server-${s.id}-engine`}>engine {s.engine}</span>}
              </span>
              <span className="w-56 text-[11px] text-slate-500 truncate" title={j?.msg}>{j ? <Status value={js} label={jl} testid={`updates-server-${s.id}-state`} /> : s.outdated ? "Older engine" : ""}{j?.msg ? ` ${j.msg}` : ""}</span>
            </div>
          );
        })}
      </div>
    </Card>
  );
}

function ConfirmUpdate({ open, d, target, busy, onCancel, onOk }) {
  const others = d.servers.filter((s) => s.role !== "main");
  return (
    <Modal open={open} onClose={onCancel} title={d.update_available ? `Update to NexPanel ${target}?` : "Update the servers?"} testid="updates-confirm-dialog"
      footer={<><Button onClick={onCancel} data-testid="updates-confirm-cancel-btn">Cancel</Button>
        <Button variant="primary" loading={busy} onClick={onOk} data-testid="updates-confirm-ok-btn">Update now</Button></>}>
      <ol className="space-y-2.5 text-xs text-slate-300 list-decimal pl-4">
        {d.update_available && <li>The <b>main server</b> is updated first. The panel restarts (about 30 seconds) and viewers on the main server reconnect automatically.</li>}
        <li>Then {others.length ? `the ${others.length} load balancer(s) and proxy server(s)` : "the load balancers and proxy servers"} are updated <b>one at a time</b>. The next one starts only when the previous one is back online with the new version.</li>
        <li>If a server fails, the update stops there: the remaining servers keep their current version and keep streaming.</li>
        <li>Offline servers are skipped. Click Update again once they are back online.</li>
      </ol>
    </Modal>
  );
}
