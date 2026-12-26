import { useEffect, useState } from "react";
import { CalendarClock } from "lucide-react";
import { api, fmt } from "../api";
import ResourcePage, { useLookups } from "../Resource";
import { Go, Select, Status, useToast } from "../ui";

const movieCats = (l) => (l.categories || []).filter((c) => c.kind === "movie").map((c) => ({ value: c.id, label: c.name }));

/* upcoming programmes of the chosen channel: a click fills title, times and description */
const MAX = 12 * 3600 * 1000;
const sameDay = (a, b) => new Date(a).toDateString() === new Date(b).toDateString();
const hm = (v) => new Date(v).toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" });

function GuidePicker({ v, set }) {
  const toast = useToast();
  const [list, setList] = useState(null);
  useEffect(() => {
    setList(null);
    if (v.stream_id) api(`/admin/epg/programmes/${v.stream_id}`).then(setList).catch(() => setList([]));
  }, [v.stream_id]);
  if (!v.stream_id) return <div className="text-[11px] text-slate-500" data-testid="rec-guide-nochannel">Choose a channel first</div>;
  if (list === null) return <div className="text-[11px] text-slate-500" data-testid="rec-guide-loading">Loading the guide…</div>;
  if (!list.length) return <div className="text-[11px] text-slate-500" data-testid="rec-guide-empty">No upcoming programme in the guide for this channel: enter the times yourself</div>;
  return (
    <div className="rounded-md border border-white/10 divide-y divide-white/5 max-h-52 overflow-y-auto" data-testid="rec-guide-list">
      {list.map((p, i) => {
        const now = Date.now();
        const live = new Date(p.start).getTime() <= now;
        const long = new Date(p.end) - new Date(p.start) > MAX;
        const pick = () => {
          const start = live ? new Date(now + 5000).toISOString() : p.start;
          const end = new Date(start).getTime() + MAX < new Date(p.end).getTime() ? new Date(new Date(start).getTime() + MAX).toISOString() : p.end;
          set("title", p.title || ""); set("description", p.description || ""); set("start_at", start); set("end_at", end);
          if (end !== p.end) toast("This programme lasts more than 12 hours: the recording stops 12 hours after its start");
          else if (live) toast("This programme has already started: it is recorded from now");
        };
        return (
          <button type="button" key={i} data-testid={`rec-guide-item-${i}`} onClick={pick}
            className="w-full flex flex-wrap items-center gap-x-3 gap-y-0.5 px-2 py-1.5 text-left text-xs hover:bg-white/5 transition-colors">
            <span className="font-mono text-slate-400 shrink-0">{fmt.dateTime(p.start)} → {sameDay(p.start, p.end) ? hm(p.end) : fmt.dateTime(p.end)}</span>
            {live && <span className="text-[9px] uppercase tracking-wider px-1 py-0.5 rounded bg-rose-500/15 text-rose-300" data-testid={`rec-guide-live-${i}`}>On now</span>}
            {long && <span className="text-[9px] uppercase tracking-wider px-1 py-0.5 rounded bg-amber-500/15 text-amber-300" data-testid={`rec-guide-long-${i}`}>Over 12 h</span>}
            <span className="truncate min-w-0 flex-1">{p.title}</span>
          </button>
        );
      })}
    </div>
  );
}

const STATES = [{ value: "scheduled", label: "Scheduled" }, { value: "recording", label: "Recording" }, { value: "done", label: "Done" }, { value: "failed", label: "Failed" }];

export default function Recordings() {
  const [lk] = useLookups();
  const [chans, setChans] = useState([]);
  useEffect(() => { api("/admin/content/live").then(setChans).catch(() => {}); }, []);
  const chanOpts = chans.map((c) => ({ value: c.id, label: `#${c.id} ${c.name}${c.category ? ` · ${c.category}` : ""}` }));
  return (
    <ResourcePage testid="recordings-page" title="Recordings" endpoint="/admin/recordings" lookups={lk} createLabel="Schedule a recording" modalWide
      sub="The channel is recorded as it is (no re-encoding) on its timeshift server, or its first server. When it ends, the recording becomes a movie in the chosen category and bouquets. Deleting that movie also deletes its recording file; movie and series files of the library are never deleted from the disk."
      defaults={{ stream_id: null, server_id: null, bouquet_ids: [], title: "", description: "" }}
      toBody={({ stream_name, server_name, status, bytes, movie_id, error, created_at, ...f }) => f}
      filters={[{ key: "status", label: "Any state", options: STATES }]}
      fields={[
        { key: "stream_id", label: "Channel", required: true, type: "custom", render: (v, set) => <Select data-testid="field-stream_id" value={v.stream_id ?? ""} options={chanOpts} placeholder="— Choose a channel —" onChange={(e) => set("stream_id", e.target.value ? Number(e.target.value) : null)} /> },
        { key: "guide", label: "From the TV guide", type: "custom", render: (v, set) => <GuidePicker v={v} set={set} /> },
        { key: "title", label: "Title", placeholder: "Channel name by default", full: true },
        { key: "start_at", label: "Start", type: "datetime", required: true },
        { key: "end_at", label: "End", type: "datetime", required: true },
        { key: "category_id", label: "Movie category", type: "select", optionsFrom: movieCats },
        { key: "server_id", label: "Recording server", type: "select", optionsFrom: (l) => (l.servers || []).map((s) => ({ value: s.id, label: s.name })), placeholder: "Channel's timeshift / first server" },
        { key: "bouquet_ids", label: "Add the movie to these bouquets", type: "multiselect", optionsFrom: (l) => (l.bouquets || []).map((b) => ({ value: b.id, label: b.name })) },
        { key: "description", label: "Description", type: "textarea" },
      ]}
      columns={[
        { key: "id", label: "ID", sort: true, render: (r) => <span className="font-mono text-slate-500">{r.id}</span> },
        { key: "title", label: "Programme", render: (r) => <div className="min-w-0"><div className="font-medium truncate">{r.title || r.stream_name}</div><div className="text-[10px] text-slate-500">{r.stream_name}</div></div> },
        { key: "start_at", label: "When", sort: true, render: (r) => <span className="font-mono text-[11px] text-slate-400" data-testid={`rec-when-${r.id}`}><CalendarClock className="inline w-3 h-3 mr-1" />{fmt.dateTime(r.start_at)} · {fmt.dur((new Date(r.end_at) - new Date(r.start_at)) / 1000)}</span> },
        { key: "server_name", label: "Server", render: (r) => <span className="text-[11px] font-mono text-slate-400">{r.server_name || "—"}</span> },
        { key: "status", label: "State", render: (r) => <span title={r.error || ""}><Status value={r.status} testid={`rec-status-${r.id}`} /></span> },
        { key: "bytes", label: "Size", render: (r) => <span className="font-mono text-slate-400">{r.bytes ? fmt.bytes(r.bytes) : "—"}</span> },
        { key: "movie", label: "Movie", sortKey: "movie_id", render: (r) => r.movie_id ? <Go to={`/movies?q=${encodeURIComponent(r.title || r.stream_name || "")}`} testid={`rec-movie-${r.id}`} className="text-[11px] text-blue-300">#{r.movie_id}</Go> : <span className="text-slate-600">—</span> },
      ]}
    />
  );
}
