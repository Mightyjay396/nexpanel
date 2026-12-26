import { useEffect, useMemo, useRef, useState } from "react";
import { FolderOpen, ListPlus, Plus, Upload } from "lucide-react";
import { api } from "../api";
import { DataTable, useRowSort } from "../Resource";
import { Pager } from "../Filters";
import { Button, Input, Modal, Select, Tabs, Textarea, Toggle, cx, useToast } from "../ui";
import { FileBrowser, ServerChips } from "./VodPickers";

const opts = (list) => (list || []).map((x) => ({ value: x.id, label: x.name }));
const VIDEO = /\.(mp4|mkv|avi|m4v|mov|webm|mpg|mpeg|wmv|flv|m2ts|ts)$/i;

/* inline "New" next to a picker: a name, then created on Enter / OK */
function NewInline({ label, create, testid }) {
  const toast = useToast();
  const [name, setName] = useState(null);
  const ok = async () => {
    if (!name?.trim()) return setName(null);
    try { await create(name.trim()); setName(null); } catch (e) { toast(e.message, "err"); }
  };
  if (name === null) return <button type="button" className="text-[11px] text-blue-300 hover:text-blue-200 inline-flex items-center gap-1" onClick={() => setName("")} data-testid={`${testid}-new-btn`}><Plus className="w-3 h-3" />{label}</button>;
  return (
    <div className="flex items-center gap-1.5">
      <Input autoFocus className="h-7 w-48 text-xs" value={name} placeholder={label} onChange={(e) => setName(e.target.value)} onKeyDown={(e) => { if (e.key === "Enter") { e.preventDefault(); ok(); } if (e.key === "Escape") setName(null); }} data-testid={`${testid}-new-input`} />
      <Button className="h-7" onClick={ok} data-testid={`${testid}-new-ok`}>OK</Button>
    </div>
  );
}

/* category select + create a category without leaving the form */
export function CategoryPick({ kind, value, set, lookups, reload, testid = "field-category_id" }) {
  const [added, setAdded] = useState([]);
  const list = [...(lookups.categories || []).filter((c) => c.kind === kind), ...added.filter((a) => !(lookups.categories || []).some((c) => c.id === a.id))];
  return (
    <div className="space-y-1.5">
      <Select value={value ?? ""} placeholder="No category" options={opts(list)} onChange={(e) => set(e.target.value === "" ? null : Number(e.target.value))} data-testid={testid} />
      <NewInline label="New category" testid={testid} create={async (name) => { const c = await api("/admin/categories", { method: "POST", body: { kind, name } }); setAdded((a) => [...a, c]); set(c.id); reload?.(); }} />
    </div>
  );
}

/* bouquets of the movie / series, saved with the form (onSaved) */
export function BouquetsPick({ res, id, value, set, lookups, reload }) {
  const [added, setAdded] = useState([]);
  useEffect(() => { if (id && value === undefined) api(`/admin/${res}/${id}/bouquets`).then((ids) => set(ids)).catch(() => {}); }, [id]); // eslint-disable-line react-hooks/exhaustive-deps
  const list = [...(lookups.bouquets || []), ...added.filter((a) => !(lookups.bouquets || []).some((b) => b.id === a.id))];
  const cur = value || [];
  return (
    <div className="space-y-1.5" data-testid="field-bouquet_ids">
      <div className="flex flex-wrap gap-1.5">
        {list.map((b) => { const on = cur.includes(b.id); return (
          <button type="button" key={b.id} onClick={() => set(on ? cur.filter((x) => x !== b.id) : [...cur, b.id])} data-testid={`field-bouquet_ids-opt-${b.id}`}
            className={cx("px-2 py-0.5 rounded text-[11px] border transition-colors", on ? "bg-blue-600/25 border-blue-500/50 text-blue-200" : "border-white/10 text-slate-400 hover:text-slate-200")}>{b.name}</button>); })}
        {!list.length && <span className="text-[11px] text-slate-500">No bouquet yet</span>}
      </div>
      <NewInline label="New bouquet" testid="field-bouquet_ids" create={async (name) => { const b = await api("/admin/bouquets", { method: "POST", body: { name } }); setAdded((a) => [...a, b]); set([...cur, b.id]); reload?.(); }} />
    </div>
  );
}

/* container: "Auto" reads it from the file (on its server) or the link when saving; the result is shown as you type */
const HOW = { file: "read from the file on the server", link: "read from the link", name: "from the name only: the file / link could not be read" };

export function ContainerPick({ form, set, options }) {
  const [det, setDet] = useState(null);
  const first = useRef({ src: form.source, c: form.container });
  useEffect(() => {
    if (form.id && form.source !== first.current.src && form.container === first.current.c) set("container", "auto");
  }, [form.source]); // eslint-disable-line react-hooks/exhaustive-deps
  useEffect(() => {
    const src = (form.source || "").trim();
    if (form.container !== "auto" || !src) { setDet(null); return undefined; }
    let live = true;
    setDet({ busy: true });
    const t = setTimeout(() => api("/admin/vod_container", { method: "POST", body: { source: src, server_id: form.server_id || 0 } })
      .then((r) => live && setDet(r)).catch(() => live && setDet(null)), 700);
    return () => { live = false; clearTimeout(t); };
  }, [form.container, form.source, form.server_id]);
  return (
    <div className="space-y-1">
      <Select value={form.container || "auto"} options={[{ value: "auto", label: "Auto (read from the file / link)" }, ...options]} onChange={(e) => set("container", e.target.value)} data-testid="field-container" />
      {det && <p className="text-[11px] text-slate-400" data-testid="container-detected">{det.busy ? "Reading the file…" : <>Detected: <b className="font-mono uppercase text-emerald-300">{det.container}</b> ({HOW[det.how] || det.how})</>}</p>}
    </div>
  );
}

export const saveBouquets = (res, saved, edit) => {
  const id = edit?.id || saved?.id;
  if (id && edit?.form?.bouquet_ids !== undefined) return api(`/admin/${res}/${id}/bouquets`, { method: "PUT", body: { ids: edit.form.bouquet_ids } });
  return null;
};

/* ---- M3U import --------------------------------------------------------------------------------------------- */

function CatMode({ label, kind, value, set, lookups, testid }) {
  return (
    <div className="space-y-1"><div className="text-[11px] text-slate-400">{label}</div>
      <Select value={String(value)} onChange={(e) => set(e.target.value === "group" || e.target.value === "none" ? e.target.value : Number(e.target.value))} data-testid={testid}
        options={[{ value: "group", label: "From the list's groups (created if missing)" }, { value: "none", label: "No category" }, ...opts((lookups.categories || []).filter((c) => c.kind === kind))]} />
    </div>
  );
}

export function M3uImport({ lookups, onDone, trigger }) {
  const toast = useToast();
  const [open, setOpen] = useState(false);
  const [src, setSrc] = useState("url");
  const [url, setUrl] = useState("");
  const [text, setText] = useState("");
  const [pv, setPv] = useState(null);
  const [sel, setSel] = useState([]);
  const [kind, setKind] = useState("all");
  const [page, setPage] = useState(1);
  const [per, setPer] = useState(100);
  const [o, setO] = useState({ movie_category: "group", series_category: "group", bouquet_ids: [], tmdb: true, server_ids: [] });
  const [busy, setBusy] = useState(false);
  const [done, setDone] = useState(null);
  const reset = () => { setPv(null); setSel([]); setDone(null); setPage(1); };
  useEffect(() => { if (trigger) { setOpen(true); reset(); } }, [trigger]);
  const preview = async () => {
    setBusy(true);
    try {
      const r = await api("/admin/vod_m3u/preview", { method: "POST", body: src === "url" ? { url } : { text } });
      const items = r.items.map((x) => ({ ...x, id: x.n }));
      setPv({ ...r, items }); setSel(items.filter((x) => !x.exists).map((x) => x.id)); setDone(null); setPage(1);
    } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const shown = useMemo(() => (pv?.items || []).filter((x) => kind === "all" || x.kind === kind), [pv, kind]);
  const run = async () => {
    setBusy(true);
    try {
      const items = pv.items.filter((x) => sel.includes(x.id));
      const r = await api("/admin/vod_m3u/import", { method: "POST", body: { ...o, items } });
      setDone(r); onDone?.();
    } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const cols = [
    { key: "kind", label: "Type", render: (r) => <span className={r.kind === "movie" ? "text-sky-300" : "text-violet-300"}>{r.kind === "movie" ? "Movie" : "Episode"}</span> },
    { key: "name", label: "Title", sortValue: (r) => (r.kind === "movie" || r.kind === "live" ? r.name : `${r.series} ${String(r.season).padStart(3, "0")}${String(r.episode).padStart(4, "0")}`), render: (r) => (r.kind === "movie" ? `${r.name}${r.year ? ` (${r.year})` : ""}` : `${r.series} · S${String(r.season).padStart(2, "0")}E${String(r.episode).padStart(2, "0")}`) },
    { key: "group", label: "Group" },
    { key: "exists", label: "", render: (r) => (r.exists ? <span className="text-amber-300 text-[11px]">already here</span> : "") },
  ];
  const [sorted, sortP] = useRowSort(shown, cols);
  return (
    <>
      <Button icon={Upload} onClick={() => { setOpen(true); reset(); }} data-testid="m3u-import-btn">Import M3U</Button>
      <Modal open={open} onClose={() => setOpen(false)} title="Import movies and series from an M3U list" wide testid="m3u-import-modal"
        footer={<>
          <Button onClick={() => setOpen(false)} data-testid="m3u-close-btn">Close</Button>
          {!pv && <Button variant="primary" loading={busy} onClick={preview} disabled={src === "url" ? !url.trim() : !text.trim()} data-testid="m3u-preview-btn">Read the list</Button>}
          {pv && !done && <Button variant="primary" loading={busy} onClick={run} disabled={!sel.length} data-testid="m3u-run-btn">Import {sel.length} item(s)</Button>}
        </>}>
        {!pv && <div className="space-y-3">
          <Tabs testid="m3u-src" value={src} onChange={setSrc} tabs={[["url", "From a URL"], ["text", "Paste the list"]]} />
          {src === "url" ? <Input value={url} onChange={(e) => setUrl(e.target.value)} placeholder="http://provider.example/get.php?username=…&type=m3u_plus" data-testid="m3u-url-input" />
            : <Textarea rows={10} value={text} onChange={(e) => setText(e.target.value)} placeholder="#EXTM3U&#10;#EXTINF:-1 tvg-logo=&quot;…&quot; group-title=&quot;Action&quot;,Movie (2020)&#10;https://…/movie.mp4" data-testid="m3u-text-input" />}
          <p className="text-[11px] text-slate-500">Movies and episodes (names with S01E02) are detected; live channels are skipped. Nothing is added before you choose.</p>
        </div>}
        {pv && done && <div className="space-y-2 text-xs" data-testid="m3u-result">
          <p className="text-emerald-300 font-semibold">Import done</p>
          <p>{done.movies_added} movie(s) added{done.movies_skipped ? `, ${done.movies_skipped} already there` : ""} · {done.episodes_added} episode(s) added in {done.series_touched} series ({done.series_created} new){done.episodes_skipped ? `, ${done.episodes_skipped} already there` : ""}</p>
          {done.categories_created > 0 && <p>{done.categories_created} categor{done.categories_created > 1 ? "ies" : "y"} created from the groups</p>}
          {done.tmdb_queued > 0 && <p className="text-slate-400">TMDB info is being added in the background ({done.tmdb_queued} title(s), about 4 per second).</p>}
        </div>}
        {pv && !done && <div className="space-y-3">
          <p className="text-xs text-slate-300" data-testid="m3u-summary">{pv.movies} movie(s), {pv.episodes} episode(s) in {pv.series} series{pv.existing ? ` · ${pv.existing} already here (not ticked)` : ""}{pv.skipped_live ? ` · ${pv.skipped_live} live channel(s) skipped` : ""}</p>
          <div className="grid sm:grid-cols-2 gap-3">
            <CatMode label="Movies go in" kind="movie" value={o.movie_category} set={(v) => setO({ ...o, movie_category: v })} lookups={lookups} testid="m3u-movie-category" />
            <CatMode label="Series go in" kind="series" value={o.series_category} set={(v) => setO({ ...o, series_category: v })} lookups={lookups} testid="m3u-series-category" />
          </div>
          <div className="space-y-1"><div className="text-[11px] text-slate-400">Also add them to these bouquets</div>
            <div className="flex flex-wrap gap-1.5">{(lookups.bouquets || []).map((b) => { const on = o.bouquet_ids.includes(b.id); return (
              <button type="button" key={b.id} onClick={() => setO({ ...o, bouquet_ids: on ? o.bouquet_ids.filter((x) => x !== b.id) : [...o.bouquet_ids, b.id] })} data-testid={`m3u-bouquet-${b.id}`}
                className={cx("px-2 py-0.5 rounded text-[11px] border", on ? "bg-blue-600/25 border-blue-500/50 text-blue-200" : "border-white/10 text-slate-400")}>{b.name}</button>); })}</div></div>
          <div className="space-y-1"><div className="text-[11px] text-slate-400">Delivered by (none ticked: the main server)</div>
            <ServerChips servers={lookups.servers} value={o.server_ids} onChange={(x) => setO({ ...o, server_ids: x })} testid="m3u-servers" /></div>
          <Toggle checked={o.tmdb} onChange={(v) => setO({ ...o, tmdb: v })} label="Add the TMDB info (poster, plot, cast, seasons...)" testid="m3u-tmdb-toggle" />
          <div className="flex items-center gap-2">
            <Tabs testid="m3u-kind" value={kind} onChange={(k) => { setKind(k); setPage(1); }} tabs={[["all", "All"], ["movie", "Movies"], ["episode", "Episodes"]]} />
            <Button className="h-7" onClick={() => setSel([...new Set([...sel, ...shown.map((x) => x.id)])])} data-testid="m3u-select-all">Tick all shown</Button>
            <Button className="h-7" onClick={() => setSel(sel.filter((id) => !shown.some((x) => x.id === id)))} data-testid="m3u-select-none">Untick all shown</Button>
            <span className="text-[11px] text-slate-400 font-mono" data-testid="m3u-selected">{sel.length} ticked</span>
          </div>
          <DataTable {...sortP} rows={sorted.slice((page - 1) * per, page * per)} columns={cols} sel={sel} setSel={(next) => {
            const ids = sorted.slice((page - 1) * per, page * per).map((x) => x.id);
            setSel([...sel.filter((x) => !ids.includes(x)), ...next.filter((x) => ids.includes(x))]);
          }} testid="m3u-table" />
          <Pager total={shown.length} page={page} per={per} setPage={setPage} setPer={setPer} testid="m3u-table" sizes={[100, 500, 1000]} />
        </div>}
      </Modal>
    </>
  );
}

/* ---- a whole season at once --------------------------------------------------------------------------------- */

// episode number from a file name: S01E05, E05 / Ep 5 / Episode 5, a leading number, else its position
export const epNumber = (name, i) => {
  const b = name.split("/").pop();
  const m = b.match(/[Ss]\d{1,2}[\s._-]*[Ee](\d{1,3})/) || b.match(/(?:^|[^a-z0-9])(?:e|ep|episode)[\s._-]*(\d{1,3})(?![0-9])/i) || b.match(/^(\d{1,3})(?![0-9])/);
  return m ? Number(m[1]) : i + 1;
};
const baseName = (p) => p.split("/").pop().replace(/\.[^.]+$/, "");

export function SeasonAdd({ series, lookups, reload }) {
  const toast = useToast();
  const [open, setOpen] = useState(false);
  const [src, setSrc] = useState("folder");
  const [season, setSeason] = useState(1);
  const [server, setServer] = useState("");
  const [path, setPath] = useState("");
  const [links, setLinks] = useState("");
  const [rows, setRows] = useState([]);
  const [tmdb, setTmdb] = useState(true);
  const [busy, setBusy] = useState(false);
  const [browse, setBrowse] = useState(false);
  const [naming, setNaming] = useState({ name_series: true, name_number: true });
  const [servers, setServers] = useState([]);
  // files / links already in the panel come unticked (XC VM skips them)
  const fromList = (list, have = []) => setRows(list.map((p, i) => ({ id: i + 1, source: p, episode: epNumber(p, i), title: "", on: !have.includes(p), exists: have.includes(p) })));
  const listFiles = async (srv = server, dir = path) => {
    setBusy(true);
    try { const f = await api("/admin/vod_files", { method: "POST", body: { server_id: Number(srv), path: dir } }); fromList(f.map((x) => x.path), f.filter((x) => x.exists).map((x) => x.path)); if (!f.length) toast("No video file in this folder", "err"); } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const useLinks = async () => {
    const list = links.split("\n").map((x) => x.trim()).filter((x) => x && (/^https?:\/\//.test(x) || x.startsWith("/")));
    const have = list.length ? await api("/admin/vod_exists", { method: "POST", body: { sources: list } }).catch(() => []) : [];
    fromList(list, have);
  };
  const add = async () => {
    setBusy(true);
    try {
      const items = rows.filter((r) => r.on).map((r) => ({ season: Number(season), episode: Number(r.episode), title: r.title, source: r.source }));
      const r = await api(`/admin/series/${series.id}/episodes`, { method: "POST", body: { items, tmdb, ...naming, server_id: src === "folder" ? Number(server) : 0, server_ids: src === "links" ? servers : [] } });
      toast(`${r.added} episode(s) added${r.skipped ? `, ${r.skipped} already there` : ""}${r.tmdb ? " · TMDB info on its way" : ""}`);
      setOpen(false); setRows([]); reload();
    } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const upd = (id, p) => setRows(rows.map((r) => (r.id === id ? { ...r, ...p } : r)));
  const dup = new Set(rows.filter((r) => r.on).map((r) => Number(r.episode)).filter((n, i, a) => a.indexOf(n) !== i));
  return (
    <>
      <Button icon={ListPlus} onClick={() => setOpen(true)} data-testid="season-add-btn">Add a season</Button>
      <Modal open={open} onClose={() => setOpen(false)} title={`${series.name}: add a whole season`} wide testid="season-add-modal"
        footer={<><Button onClick={() => setOpen(false)}>Cancel</Button>
          <Button variant="primary" loading={busy} disabled={!rows.some((r) => r.on) || dup.size > 0} onClick={add} data-testid="season-add-run">Add {rows.filter((r) => r.on).length} episode(s)</Button></>}>
        <div className="space-y-3">
          <div className="flex flex-wrap items-end gap-3">
            <div className="space-y-1"><div className="text-[11px] text-slate-400">Season</div><Input type="number" min="0" className="w-24" value={season} onChange={(e) => setSeason(e.target.value)} data-testid="season-number" /></div>
            <Tabs testid="season-src" value={src} onChange={(s) => { setSrc(s); setRows([]); }} tabs={[["folder", "Server folder", FolderOpen], ["links", "Links"]]} />
          </div>
          {src === "folder" ? <div className="flex flex-wrap items-center gap-2">
            <div className="w-48"><Select value={server} placeholder="Server" options={opts(lookups.servers)} onChange={(e) => setServer(e.target.value)} data-testid="season-server" /></div>
            <Input className="flex-1 min-w-[16rem]" value={path} onChange={(e) => setPath(e.target.value)} placeholder="/home/series/Show/Season 1" data-testid="season-path" />
            <Button icon={FolderOpen} onClick={() => setBrowse(true)} data-testid="season-browse-btn">Browse</Button>
            <Button loading={busy} disabled={!server || !path} onClick={() => listFiles()} data-testid="season-list-btn">List the files</Button>
          </div> : <div className="space-y-2">
            <Textarea rows={6} value={links} onChange={(e) => setLinks(e.target.value)} placeholder="One link per line, in episode order" data-testid="season-links" />
            <div className="space-y-1"><div className="text-[11px] text-slate-400">Delivered by (none ticked: the main server)</div>
              <ServerChips servers={lookups.servers} value={servers} onChange={setServers} testid="season-servers" /></div>
            <Button onClick={useLinks} data-testid="season-links-btn">Use these links</Button>
          </div>}
          <FileBrowser open={browse} onClose={() => setBrowse(false)} mode="folder" servers={lookups.servers} server={server ? Number(server) : null} path={path}
            onPick={({ server_id, path: p }) => { setServer(String(server_id)); setPath(p); listFiles(server_id, p); }} />
          {rows.length > 0 && <div className="max-h-[45vh] overflow-auto rounded-md border border-white/10" data-testid="season-rows">
            <table className="w-full text-xs"><thead><tr className="text-[10px] uppercase text-slate-500"><th className="p-2 w-8"></th><th className="p-2 w-20 text-left">Episode</th><th className="p-2 text-left">File / link</th><th className="p-2 text-left w-64">Title (empty = TMDB)</th></tr></thead>
              <tbody>{rows.map((r) => (
                <tr key={r.id} className={cx("border-t border-white/5", !r.on && "opacity-40")}>
                  <td className="p-2"><input type="checkbox" checked={r.on} onChange={(e) => upd(r.id, { on: e.target.checked })} data-testid={`season-row-on-${r.id}`} /></td>
                  <td className="p-2"><Input type="number" min="1" className={cx("h-7 w-16", r.on && dup.has(Number(r.episode)) && "border-rose-500")} value={r.episode} onChange={(e) => upd(r.id, { episode: e.target.value })} data-testid={`season-row-ep-${r.id}`} /></td>
                  <td className="p-2 font-mono text-[11px] text-slate-300 break-all">{VIDEO.test(r.source) || r.source.startsWith("http") ? baseName(r.source) : r.source}{r.exists && <span className="ml-2 font-sans text-[10px] text-amber-300" data-testid={`season-row-exists-${r.id}`}>already added</span>}</td>
                  <td className="p-2"><Input className="h-7" value={r.title} onChange={(e) => upd(r.id, { title: e.target.value })} data-testid={`season-row-title-${r.id}`} /></td>
                </tr>))}</tbody></table>
          </div>}
          {dup.size > 0 && <p className="text-[11px] text-rose-300">Two ticked files have the same episode number: {[...dup].join(", ")}</p>}
          <Toggle checked={tmdb} onChange={setTmdb} label="Then add the TMDB info (titles, plots, images)" testid="season-tmdb-toggle" />
          <div className="flex flex-wrap gap-4">
            <Toggle checked={naming.name_series} onChange={(x) => setNaming({ ...naming, name_series: x })} label="Add the series name to the titles" testid="season-name-series" />
            <Toggle checked={naming.name_number} onChange={(x) => setNaming({ ...naming, name_number: x })} label="Add the episode number (S01E05)" testid="season-name-number" />
          </div>
          {(naming.name_series || naming.name_number) && <p className="text-[11px] text-slate-500" data-testid="season-name-example">Example: {[naming.name_series && series.name, naming.name_number && `S${String(season).padStart(2, "0")}E01`].filter(Boolean).join(" - ")} - Episode title</p>}
        </div>
      </Modal>
    </>
  );
}
