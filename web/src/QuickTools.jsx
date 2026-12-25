import { useEffect, useRef, useState } from "react";
import { Zap, ChevronDown, Radio, Film, Users, Tv2, ScrollText, Wrench, ListChecks, Shield, Megaphone, BellRing } from "lucide-react";
import { NavLink } from "react-router-dom";
import { api } from "./api";
import { Button, Modal, cx, useToast } from "./ui";

// XUI quick tools that apply to NexPanel: [key, label, what it does, destructive]
export const QUICK_TOOLS = [
  ["Channels", Radio, [
    ["restart_all_streams", "Restart all channels", "Every running channel restarts on every server (viewers see a short cut)."],
    ["restart_online_streams", "Restart online channels", "Only the channels playing right now restart."],
    ["restart_down_streams", "Restart down channels", "Channels down or reconnecting try their sources again at once. Healthy copies on other servers are not touched."],
    ["restart_missing_codecs", "Restart channels with missing codecs", "Online channels with no video or audio track detected restart."],
    ["start_offline_streams", "Start every stopped channel", "Every stopped or disabled channel is started again (on-demand channels start with their first viewer)."],
    ["stop_online_streams", "Stop online channels", "Every channel playing right now is stopped: on-demand ones go back to idle (next viewer restarts them), 24/7 ones stay stopped until Start.", true],
    ["stop_down_streams", "Stop down channels", "Every channel that is down is stopped: on-demand ones go back to idle (next viewer restarts them), 24/7 ones stay stopped until Start.", true],
  ]],
  ["Movies & series", Film, [
    ["delete_duplicate_vod", "Delete duplicate movies & episodes", "Movies (and episodes of a series) with exactly the same source: the oldest copy is kept.", true],
    ["replace_movie_years", "Move years out of movie names", "\"Dune (2021)\" becomes \"Dune\" with the year 2021."],
    ["replace_series_years", "Move years out of series names", "\"Dark (2017)\" becomes \"Dark\" with the year 2017."],
    ["tmdb_add_movies", "Add TMDB info to movies", "Movies without TMDB info are matched by name and year: poster, plot, rating, genre (only empty fields are filled)."],
    ["tmdb_refresh_movies", "Refresh TMDB info of movies", "Movies linked to TMDB get their poster, plot, rating and genre again."],
    ["tmdb_add_series", "Add TMDB info to series", "Series without TMDB info are matched by name (only empty fields are filled)."],
    ["tmdb_refresh_series", "Refresh TMDB info of series", "Series linked to TMDB get their poster, plot, rating and genre again."],
    ["rescan_watch_folders", "Scan every watch folder now", "New files are added without waiting for the next scan."],
    ["vod_audio_migrate", "Split movies by audio language", "Every movie (and series, when ticked) goes into the categories of its audio languages, one entry per language, with the rules of Movies > Audio languages. New watch folder titles follow on their own."],
  ]],
  ["Lines", Users, [
    ["remove_expired_lines", "Delete expired lines", "Lines whose expiry date has passed (MAG / Enigma2 devices are in their own tools).", true],
    ["remove_trial_lines", "Delete trial lines", "Every trial line.", true],
    ["remove_expired_trial_lines", "Delete expired trial lines", "Trial lines whose expiry date has passed.", true],
    ["block_trial_lines", "Disable trial lines", "Every trial line is disabled and disconnected."],
    ["unblock_trial_lines", "Enable trial lines", "Every disabled trial line is enabled again."],
    ["flush_ip_locks", "Remove every IP lock", "Lines locked to one IP address can be used from any IP."],
    ["flush_ua_locks", "Remove every app lock", "Lines locked to one app (user agent) can be used with any app."],
    ["flush_country_locks", "Remove every country lock", "Lines locked to one country (forced country) can be used from any allowed country. With \"Override country with first connection\" on, the next connection locks them again."],
    ["kill_all_connections", "Disconnect everyone", "Every live connection is closed; players reconnect by themselves.", true],
  ]],
  ["MAG & Enigma2", Tv2, [
    ["remove_expired_devices", "Delete expired devices", "MAG and Enigma2 devices whose line has expired.", true],
    ["remove_trial_devices", "Delete trial devices", "MAG and Enigma2 devices on a trial line.", true],
    ["flush_device_locks", "Remove every device lock", "Devices locked to their MAC / serial can log in from another box."],
  ]],
  ["Anti-block regions", Shield, [
    ["anti_block_on", "Turn on every anti-block region", "Viewers of their countries go through their proxies (match day). Each region also has its own switch in Proxies > Anti-block regions. Viewers already watching are not cut."],
    ["anti_block_off", "Turn off every anti-block region", "Viewers of their countries go straight to the servers again; lines with Force proxy keep using a proxy. Viewers already watching are not cut."],
  ]],
  ["Logs", ScrollText, [
    ["clear_activity_logs", "Clear activity logs", "Every entry of Logs > Activity.", true],
    ["clear_stream_logs", "Clear stream logs", "Every entry of Logs > Streams.", true],
    ["clear_connection_history", "Clear connection history", "Every finished connection of Logs > Connection history.", true],
    ["clear_client_logs", "Clear client logs", "Every refused connection attempt of Logs > Client logs.", true],
    ["clear_watch_logs", "Clear watch folder logs", "Every entry of the watch folders log.", true],
    ["clear_resale_alerts", "Clear resale alerts", "Every resale alert, open or handled.", true],
    ["clear_login_flood", "Unblock IPs blocked by flood protection", "IPs blocked after failed logins or too many requests can connect again."],
  ]],
  ["General", Wrench, [
    ["flush_blocked_ips", "Remove every blocked IP", "Empties the IP list of Blocks.", true],
    ["flush_blocked_uas", "Remove every blocked user agent", "Empties the user agent list of Blocks.", true],
    ["flush_blocked_asns", "Remove every blocked ASN / ISP", "Empties the ASN list of Blocks.", true],
    ["flush_blocked_countries", "Remove every blocked country", "Empties the country list of Blocks.", true],
    ["force_epg_update", "Update the TV guide now", "Every guide source is downloaded again."],
    ["clear_cache", "Clear the catalogue cache", "Playlists, guide and lists are built again."],
    ["push_settings", "Send settings to every server", "Every streaming server reloads the settings."],
    ["cleanup_database", "Clean up the database", "Removes deleted content from bouquets, deleted servers from channels and deleted bouquets from lines and packages."],
  ]],
];

function RunTool({ tool, onClose }) {
  const toast = useToast();
  const [busy, setBusy] = useState(false);
  const [done, setDone] = useState(null);
  useEffect(() => { setDone(null); }, [tool]);
  if (!tool) return null;
  const [key, label, desc, danger] = tool;
  const run = async () => {
    setBusy(true);
    try { const r = await api(`/admin/quick_tools/${key}`, { method: "POST", body: {} }); setDone(r.message); toast(r.message); }
    catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  return (
    <Modal open onClose={onClose} title={label} testid="quick-tool-dialog"
      footer={done ? <Button onClick={onClose} data-testid="quick-tool-close-btn">Close</Button>
        : <><Button onClick={onClose} data-testid="quick-tool-cancel-btn">Cancel</Button>
          <Button variant={danger ? "danger" : "primary"} loading={busy} onClick={run} icon={Zap} data-testid="quick-tool-run-btn">Run on every server</Button></>}>
      <p className="text-sm text-slate-300" data-testid="quick-tool-desc">{desc}</p>
      {danger && !done && <p className="mt-3 text-[11px] text-rose-300" data-testid="quick-tool-warning">This cannot be undone.</p>}
      {done && <p className="mt-3 text-xs font-mono text-emerald-300" data-testid="quick-tool-result">{done}</p>}
    </Modal>
  );
}

export function QuickToolsMenu() {
  const [open, setOpen] = useState(false);
  const [tool, setTool] = useState(null);
  const box = useRef(null);
  useEffect(() => {
    if (!open) return undefined;
    const close = (e) => { if (box.current && !box.current.contains(e.target)) setOpen(false); };
    const esc = (e) => e.key === "Escape" && setOpen(false);
    document.addEventListener("mousedown", close);
    document.addEventListener("keydown", esc);
    return () => { document.removeEventListener("mousedown", close); document.removeEventListener("keydown", esc); };
  }, [open]);
  return (
    <div className="relative" ref={box}>
      <button onClick={() => setOpen(!open)} data-testid="topbar-quick-tools-btn" aria-expanded={open}
        className={cx("inline-flex items-center gap-1.5 h-8 px-3 rounded-md text-xs font-medium border transition-colors",
          open ? "bg-amber-500/15 border-amber-400/40 text-amber-200" : "border-white/10 text-slate-300 hover:text-amber-200 hover:border-amber-400/30")}>
        <Zap className="w-3.5 h-3.5" />Quick Tools<ChevronDown className={cx("w-3 h-3 transition-transform", open && "rotate-180")} />
      </button>
      {open && (
        <div className="rise fixed left-2 right-2 top-14 sm:absolute sm:left-0 sm:right-auto sm:top-10 z-50 sm:w-[min(980px,calc(100vw-2rem))] max-h-[75vh] overflow-y-auto rounded-lg border border-white/10 bg-side/95 backdrop-blur-xl shadow-2xl p-4"
          data-testid="quick-tools-menu">
          <div className="flex items-center justify-between mb-3">
            <span className="text-[11px] font-mono text-slate-400">Every tool runs on every server, after a confirmation</span>
          </div>
          <div className="grid sm:grid-cols-2 lg:grid-cols-3 gap-4">
            {QUICK_TOOLS.map(([g, Icon, items]) => (
              <div key={g} data-testid={`quick-tools-group-${g.toLowerCase().replace(/[^a-z]+/g, "-")}`}>
                <div className="flex items-center gap-1.5 px-2 mb-1 text-[10px] font-semibold uppercase tracking-[0.14em] text-slate-500"><Icon className="w-3.5 h-3.5" />{g}</div>
                {items.map((t) => (
                  <button key={t[0]} onClick={() => { setTool(t); setOpen(false); }} data-testid={`qt-${t[0]}`} title={t[2]}
                    className={cx("w-full text-left px-2 py-1.5 rounded text-xs transition-colors hover:bg-white/5", t[3] ? "text-slate-300 hover:text-rose-200" : "text-slate-300 hover:text-amber-100")}>
                    {t[1]}
                  </button>
                ))}
              </div>
            ))}
          </div>
        </div>
      )}
      <RunTool tool={tool} onClose={() => setTool(null)} />
    </div>
  );
}

export function MassEditLink() {
  return (
    <NavLink to="/mass-edit" data-testid="topbar-mass-edit-link"
      className={({ isActive }) => cx("inline-flex items-center gap-1.5 h-8 px-3 rounded-md text-xs font-medium border transition-colors",
        isActive ? "bg-blue-600/15 border-blue-500/40 text-blue-200" : "border-white/10 text-slate-300 hover:text-blue-200 hover:border-blue-400/30")}>
      <ListChecks className="w-3.5 h-3.5" />Mass Edit
    </NavLink>
  );
}

// Announcement cards (np_cards / engine card.go)
export function CardsLink() {
  return (
    <NavLink to="/cards" data-testid="topbar-cards-link" title="Announcement Cards"
      className={({ isActive }) => cx("inline-flex items-center gap-1.5 h-8 px-3 rounded-md text-xs font-medium border transition-colors",
        isActive ? "bg-blue-600/15 border-blue-500/40 text-blue-200" : "border-white/10 text-slate-300 hover:text-blue-200 hover:border-blue-400/30")}>
      <Megaphone className="w-3.5 h-3.5" /><span className="hidden sm:inline">Cards</span>
      <span className="hidden sm:inline text-[9px] font-mono font-semibold uppercase tracking-wider text-amber-300" data-testid="topbar-cards-beta">Beta</span>
    </NavLink>
  );
}

// the resellers' renewal cards waiting for the admin's approval (np_rcards)
export function RenewalApprovals() {
  const [n, setN] = useState(0);
  useEffect(() => {
    const load = () => api("/admin/cards/renewal/options").then((o) => setN(o.pending || 0)).catch(() => {});
    load();
    const t = setInterval(load, 60000);
    window.addEventListener("np-renewal", load);
    return () => { clearInterval(t); window.removeEventListener("np-renewal", load); };
  }, []);
  if (!n) return null;
  return (
    <NavLink to="/cards?tab=renewal" data-testid="topbar-renewal-approvals" title="Reseller renewal cards waiting for your approval"
      className="inline-flex items-center gap-1.5 h-8 px-3 rounded-md text-xs font-medium border border-amber-500/40 bg-amber-500/10 text-amber-200 hover:bg-amber-500/20 transition-colors">
      <BellRing className="w-3.5 h-3.5" /><span data-testid="topbar-renewal-approvals-count">{n}</span><span className="hidden sm:inline">card{n === 1 ? "" : "s"} to approve</span>
    </NavLink>
  );
}
