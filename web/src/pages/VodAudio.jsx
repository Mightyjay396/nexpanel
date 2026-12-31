import { useState } from "react";
import { AudioLines, Check, ChevronLeft, ChevronRight, RotateCw, ScanSearch } from "lucide-react";
import { api } from "../api";
import { Button, Confirm, Input, Modal, Toggle, cx, usePoll, useToast } from "../ui";
import { LangCatsMap, useLangCats } from "../LangCatsImport";
import { ViewersCount } from "../ViewersModal";

/* Movies / Series > Audio languages, in 3 steps: the languages (found in the files), the language of the current
   categories, then the options and Apply: each title goes into the category of each of its languages ("Action [FR]",
   "Action [EN]"), one entry per language, played in that language */
export const NAMES = { fr: "French", en: "English", es: "Spanish", it: "Italian", de: "German", pt: "Portuguese", ar: "Arabic", ko: "Korean", ja: "Japanese",
  zh: "Chinese", ru: "Russian", nl: "Dutch", hi: "Hindi", tr: "Turkish", pl: "Polish", sv: "Swedish", el: "Greek", he: "Hebrew", uk: "Ukrainian", ro: "Romanian" };

// the 2-letter code the files' tracks get (like the panel and the engine): "spa" and "es" are one language
const THREE = { fre: "fr", fra: "fr", eng: "en", spa: "es", ita: "it", ger: "de", deu: "de", por: "pt", ara: "ar", kor: "ko", jpn: "ja", chi: "zh", zho: "zh",
  rus: "ru", dut: "nl", nld: "nl", hin: "hi", tur: "tr", pol: "pl", swe: "sv", gre: "el", ell: "el", heb: "he", ukr: "uk", rum: "ro", ron: "ro" };

// a language's full English name: "te" -> "Telugu"; "" when unknown
const dn = typeof Intl !== "undefined" && Intl.DisplayNames ? new Intl.DisplayNames(["en"], { type: "language" }) : null;
const langName = (c) => { if (NAMES[c]) return NAMES[c]; try { const n = dn?.of(c); return n && n.toLowerCase() !== c ? n : ""; } catch { return ""; } };
const codeOf = (raw) => { const c = (raw || "").toLowerCase().replace(/[^a-z]/g, ""); return THREE[c] || c; };
const n0 = (x) => Number(x || 0).toLocaleString("en-US");
const nn = (x, w) => `${n0(x)} ${Number(x) === 1 ? w : w.endsWith("y") ? `${w.slice(0, -1)}ies` : `${w}s`}`;
const andList = (a) => (a.length < 2 ? a.join("") : `${a.slice(0, -1).join(", ")} and ${a[a.length - 1]}`);

// the languages the files have, one per language ("fra", "'FRA'", "fr" alike), most movies first
function foundLangs(st, langs) {
  const m = {};
  (st?.found || []).forEach((f) => { const c = codeOf(f.code); if (!/^[a-z]{2,3}$/.test(c)) return; const x = (m[c] = m[c] || { code: c, movies: 0, episodes: 0 }); x.movies += f.movies || 0; x.episodes += f.episodes || 0; });
  langs.forEach((l) => { m[l.code] = m[l.code] || { code: l.code, movies: 0, episodes: 0 }; });
  return Object.values(m).sort((a, b) => b.movies + b.episodes - (a.movies + a.episodes));
}

function Progress({ job }) {
  if (!job || job.state === "idle") return null;
  const pct = job.total ? Math.round((100 * (job.done || 0)) / job.total) : 0;
  const r = job.result || {};
  return (
    <div className="space-y-1 rounded-md border border-white/10 px-3 py-2" data-testid="vod-audio-job">
      <p className="text-xs text-slate-300" data-testid="vod-audio-job-state">
        {job.state === "scanning" ? `Reading the files: ${n0(job.done)} / ${n0(job.total)}` : job.state === "applying" ? "Putting the movies in their language categories…" : job.state === "failed" ? `Failed: ${job.error || ""}` :
          r.read !== undefined ? `Files read: ${n0(r.read)}. Nothing is changed until you press Apply.` : `Done. ${n0(r.updated)} updated, ${n0(r.added)} language entries added, ${n0(r.removed)} removed.`}
      </p>
      {job.state === "scanning" && <div className="h-1.5 rounded bg-white/10 overflow-hidden"><div className="h-full bg-blue-500 transition-[width] duration-500" style={{ width: `${pct}%` }} /></div>}
    </div>
  );
}

const STEPS = ["Languages", "Your categories", "Check and apply"];

function Steps({ step, setStep }) {
  return (
    <div className="flex gap-1.5" data-testid="vod-audio-steps">
      {STEPS.map((t, i) => (
        <button key={t} type="button" onClick={() => setStep(i)} data-testid={`vod-audio-step-${i + 1}`}
          className={cx("flex-1 rounded-md px-2 py-1.5 text-left text-[11px] transition-colors", i === step ? "bg-blue-600/25 text-blue-100 border border-blue-500/50" : "border border-white/10 text-slate-400 hover:bg-white/5")}>
          <span className="font-mono">{i + 1}.</span> {t}
        </button>
      ))}
    </div>
  );
}

function LangCard({ f, rule, set }) {
  const on = !!rule;
  const name = langName(f.code) || f.code.toUpperCase();
  return (
    <div className={cx("rounded-lg border px-3 py-2.5 transition-colors", on ? "border-blue-500/60 bg-blue-600/15" : "border-white/10 hover:bg-white/5")} data-testid={`vod-audio-lang-${f.code}`}>
      <button type="button" className="w-full flex items-center gap-3 text-left" onClick={() => set(on ? null : { code: f.code, label: name, tag: f.code.toUpperCase() })} data-testid={`vod-audio-lang-toggle-${f.code}`}>
        <span className={cx("w-5 h-5 shrink-0 rounded border flex items-center justify-center", on ? "bg-blue-500 border-blue-400" : "border-slate-500")}>{on && <Check className="w-3.5 h-3.5 text-white" />}</span>
        <span className="flex-1 min-w-0">
          <span className="block text-sm text-slate-100">{name}</span>
          <span className="block text-[11px] text-slate-400">{nn(f.movies, "movie")}{f.episodes ? ` · ${nn(f.episodes, "episode")}` : ""}</span>
        </span>
      </button>
      {on && (
        <label className="mt-2 pl-8 flex items-center gap-2 text-[11px] text-slate-400">Tag
          <span className="w-16 shrink-0"><Input value={rule.tag || ""} onChange={(e) => set({ ...rule, tag: e.target.value.toUpperCase().slice(0, 8) })} data-testid={`vod-audio-tag-${f.code}`} /></span>
          <span className="text-slate-500 truncate">→ Action [{rule.tag || f.code.toUpperCase()}]</span>
        </label>
      )}
    </div>
  );
}

function StepLangs({ found, langs, setLang, more, setMore }) {
  const common = found.filter((f) => langName(f.code) && (f.movies + f.episodes > 0 || langs.some((l) => l.code === f.code)));
  const other = found.filter((f) => !common.includes(f));
  const addable = Object.keys(NAMES).filter((c) => !found.some((f) => f.code === c));
  return (
    <div className="space-y-3">
      <p className="text-sm text-slate-300">Tick the languages that get their own categories. A movie with French and English goes into "Action [FR]" and "Action [EN]": one entry per language, each starting in its language.</p>
      {!found.length && <p className="text-xs text-amber-300" data-testid="vod-audio-none">No file read yet: use "Read the files" below, then come back.</p>}
      <div className="grid sm:grid-cols-2 gap-2" data-testid="vod-audio-langs">
        {common.map((f) => <LangCard key={f.code} f={f} rule={langs.find((l) => l.code === f.code)} set={(v) => setLang(f.code, v)} />)}
      </div>
      {other.length > 0 && (
        <div>
          <button type="button" className="text-[11px] text-slate-400 underline" onClick={() => setMore(!more)} data-testid="vod-audio-more">{more ? "Hide" : "Show"} {other.length} other code(s) found in the files</button>
          {more && <div className="mt-2 grid sm:grid-cols-2 gap-2">{other.map((f) => <LangCard key={f.code} f={f} rule={langs.find((l) => l.code === f.code)} set={(v) => setLang(f.code, v)} />)}</div>}
        </div>
      )}
      <label className="flex items-center gap-2 text-xs text-slate-300">Another language (no file has it yet)
        <select value="" onChange={(e) => e.target.value && setLang(e.target.value, { code: e.target.value, label: NAMES[e.target.value], tag: e.target.value.toUpperCase() })}
          className="bg-slate-900 border border-slate-700 rounded px-2 py-1 text-xs" data-testid="vod-audio-add">
          <option value="">Choose…</option>
          {addable.map((c) => <option key={c} value={c}>{NAMES[c]}</option>)}
        </select>
      </label>
    </div>
  );
}

function Choice({ on, onClick, title, sub, testid }) {
  return (
    <button type="button" onClick={onClick} data-testid={testid}
      className={cx("w-full rounded-lg border px-3 py-2.5 text-left transition-colors", on ? "border-blue-500/60 bg-blue-600/15" : "border-white/10 hover:bg-white/5")}>
      <span className="flex items-center gap-2 text-sm text-slate-100"><span className={cx("w-4 h-4 rounded-full border", on ? "border-4 border-blue-400" : "border-slate-500")} />{title}</span>
      {sub && <span className="block pl-6 text-[11px] text-slate-400">{sub}</span>}
    </button>
  );
}

function StepCats({ rules, set, langs, m }) {
  const tag = (c) => langs.find((l) => l.code === c)?.tag || c.toUpperCase();
  const others = (c) => langs.filter((l) => l.code !== c).map((l) => `"Action [${l.tag}]"`).join(", ");
  return (
    <div className="space-y-5">
      <div className="space-y-2" data-testid="vod-audio-map">
        <p className="text-sm text-slate-300">Map your categories to a language: any category can be given one (a language found in its name, like "Action FR"
          or "EN | Action", is already chosen). Those of the same name are linked ("Action [FR]", "Action [EN]"); their movies stay as they are, in that language.
          A category already linked can be given another language.</p>
        <LangCatsMap m={m} />
      </div>
      <p className="text-sm text-slate-300">Your other categories (no language in the name: Action, Comedy…): in which language are their movies now?</p>
      <div className="space-y-2" data-testid="vod-audio-base">
        {langs.map((l) => (
          <Choice key={l.code} on={rules.base === l.code} onClick={() => set({ ...rules, base: l.code, untagged: rules.untagged || l.code, keep: rules.keep || l.code })} testid={`vod-audio-base-${l.code}`}
            title={l.label} sub={`"Action" becomes "Action [${tag(l.code)}]"${others(l.code) ? `, ${others(l.code)} is made next to it` : ""}`} />
        ))}
        <Choice on={!rules.base} onClick={() => set({ ...rules, base: "" })} testid="vod-audio-base-none" title="Several languages mixed"
          sub={`"Action" stays, and ${langs.map((l) => `"Action [${l.tag}]"`).join(", ") || "a category per language"} is made next to it`} />
      </div>
      {!langs.length && <p className="text-xs text-amber-300">Tick at least one language first (step 1).</p>}
    </div>
  );
}

function Opt({ title, sub, children }) {
  return (
    <div className="rounded-lg border border-white/10 px-3 py-2.5 space-y-1">
      <div className="flex items-center justify-between gap-3"><span className="text-sm text-slate-100">{title}</span>{children}</div>
      <p className="text-[11px] text-slate-400">{sub}</p>
    </div>
  );
}

const Sel = ({ value, onChange, langs, none, testid }) => (
  <select value={value || ""} onChange={(e) => onChange(e.target.value)} className="bg-slate-900 border border-slate-700 rounded px-2 py-1 text-xs max-w-[11rem]" data-testid={testid}>
    {none && <option value="">{none}</option>}
    {langs.map((l) => <option key={l.code} value={l.code}>{l.label}</option>)}
  </select>
);

function StepApply({ rules, set, langs, c, run, running, busy, linking }) {
  const names = andList(langs.map((l) => l.label)) || "No language";
  const unread = Math.max(0, (c.movies_files || 0) - (c.movies_read || 0));
  return (
    <div className="space-y-3">
      <p className="text-sm text-slate-200" data-testid="vod-audio-summary">
        {names} chosen. {rules.base ? `Your categories are in ${langs.find((l) => l.code === rules.base)?.label}.` : "Your categories keep their names."}{" "}
        {linking ? `${nn(linking, "existing category")} linked by language. ` : ""}{n0(c.movies_read)} of {n0(c.movies_files)} movies read{unread ? ` (${n0(unread)} not read yet: they are done once read)` : ""}.
        {rules.series !== false && <span data-testid="vod-audio-episodes-read"> {n0(c.episodes_read)} of {n0(c.episodes_files)} episodes read.</span>}
      </p>
      <div className="grid sm:grid-cols-2 gap-2 text-[11px] text-slate-400" data-testid="vod-audio-counts">
        <span>Movies with several languages: <b className="text-slate-100">{n0(c.movies_multi)}</b></span>
        <span>Language entries now: <b className="text-slate-100">{n0((c.movie_copies || 0) + (c.series_copies || 0))}</b> · categories <b className="text-slate-100">{n0(c.categories)}</b></span>
      </div>
      <div className="flex flex-wrap gap-2">
        <Button icon={RotateCw} onClick={() => run("scan", { rescan: true })} disabled={running} data-testid="vod-audio-rescan">Read every file again</Button>
        <Button onClick={() => run(null)} loading={busy} data-testid="vod-audio-save">Save without applying</Button>
      </div>
      <Opt title="Movies with one language too" sub={rules.single !== false ? 'On: a movie with French only goes into "Action [FR]".' : "Off: a movie with only one language stays where it is."}>
        <Toggle checked={rules.single !== false} onChange={(x) => set({ ...rules, single: x })} testid="vod-audio-single" />
      </Opt>
      <Opt title="Series too" sub={rules.series !== false ? "On: series are split by language like movies (one series per language)." : "Off: series are not changed."}>
        <Toggle checked={rules.series !== false} onChange={(x) => set({ ...rules, series: x })} testid="vod-audio-series" />
      </Opt>
      {rules.series !== false && (
        <Opt title="Complete series only" sub={rules.series_full ? 'On: a series gets "Friends [EN]" only when every episode has English. Once made it stays: a new episode without English is only in the other version.' : "Off: a series gets a version for each language at least one episode has, even with episodes missing."}>
          <Toggle checked={!!rules.series_full} onChange={(x) => set({ ...rules, series_full: x })} testid="vod-audio-series-full" />
        </Opt>
      )}
      <Opt title="New movies too" sub={rules.auto !== false ? "On: a movie added by a watch folder is split as soon as it is added (others every 6 hours)." : "Off: only when you press Apply."}>
        <Toggle checked={rules.auto !== false} onChange={(x) => set({ ...rules, auto: x })} testid="vod-audio-auto" />
      </Opt>
      <Opt title="Files that do not say their language" sub="Some files have audio tracks with no language written in them. They count as this language (a watch folder can set its own).">
        <Sel value={rules.untagged} onChange={(v) => set({ ...rules, untagged: v })} langs={langs} none="No language (left out)" testid="vod-audio-untagged" />
      </Opt>
      <Opt title="Favourites and watch history stay on" sub="A movie in several languages: the entry the users already have (favourites, resume) becomes this language's.">
        <Sel value={rules.keep} onChange={(v) => set({ ...rules, keep: v })} langs={langs} none="The file's main track" testid="vod-audio-keep" />
      </Opt>
    </div>
  );
}

export function VodAudioButton({ onDone }) {
  const toast = useToast();
  const [open, setOpen] = useState(false);
  const [st, setSt] = useState(null);
  const [rules, setRules] = useState(null);
  const [busy, setBusy] = useState(false);
  const [wasBusy, setWasBusy] = useState(false);
  const [step, setStep] = useState(0);
  const [more, setMore] = useState(false);
  const m = useLangCats(open);
  const [ask, setAsk] = useState(false);
  usePoll(async () => {
    if (!open) return;
    const r = await api("/admin/vod_audio").catch(() => null);
    if (!r) return;
    setSt(r);
    setRules((x) => x || r.rules);
    const running = ["scanning", "applying"].includes(r.job?.state);
    if (wasBusy && !running) onDone?.();
    setWasBusy(running);
  }, 3000, [open, wasBusy]);
  const langs = rules?.langs || [];
  const found = foundLangs(st, langs);
  const setLang = (code, v) => setRules({ ...rules, langs: v ? (langs.some((l) => l.code === code) ? langs.map((l) => (l.code === code ? v : l)) : [...langs, v]) : langs.filter((l) => l.code !== code) });
  const run = async (what, body) => {
    setBusy(true);
    try {
      // reading the files changes nothing: the choices are saved by Apply or Save without applying only
      if (what !== "scan") await api("/admin/vod_audio", { method: "PUT", body: rules });
      if (what === "apply") { const r = await m.submit(); if (r) toast(`${nn(r.categories + r.merged, "category")} linked by language`); }
      if (what) await api(`/admin/vod_audio/${what}`, { method: "POST", body: body || {} });
      toast(what === "scan" ? "Reading the files…" : what === "apply" ? "Applying…" : "Saved");
      setWasBusy(!!what);
    } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const running = ["scanning", "applying"].includes(st?.job?.state);
  const c = st?.counts || {};
  const unread = (c.movies_files || 0) - (c.movies_read || 0);
  return (
    <>
      <Button icon={AudioLines} onClick={() => { setRules(null); setStep(0); setOpen(true); }} data-testid="vod-audio-btn">Audio languages</Button>
      <Modal open={open} onClose={() => setOpen(false)} title="Audio languages" wide testid="vod-audio-modal"
        footer={<>
          {step > 0 && <Button icon={ChevronLeft} onClick={() => setStep(step - 1)} data-testid="vod-audio-back">Back</Button>}
          {step === 0 && <Button icon={ScanSearch} onClick={() => run("scan")} disabled={running} data-testid="vod-audio-scan">{unread > 0 ? `Read the files (${n0(unread)} new)` : "Read new files"}</Button>}
          {step < 2 ? <Button variant="primary" icon={ChevronRight} onClick={() => setStep(step + 1)} disabled={!rules || (step === 0 && !langs.length)} data-testid="vod-audio-next">Next</Button>
            : <Button variant="primary" onClick={() => setAsk(true)} loading={busy} disabled={running || !langs.length} data-testid="vod-audio-apply">Apply</Button>}
        </>}>
        <div className="space-y-4">
          <Steps step={step} setStep={setStep} />
          <Progress job={st?.job} />
          {rules && step === 0 && <StepLangs found={found} langs={langs} setLang={setLang} more={more} setMore={setMore} />}
          {rules && step === 1 && <StepCats rules={rules} set={setRules} langs={langs} m={m} />}
          {rules && step === 2 && <StepApply rules={rules} set={setRules} langs={langs} c={c} run={run} running={running} busy={busy} linking={m.picked.length} />}
          {!rules && <p className="text-xs text-slate-500">Loading…</p>}
        </div>
      </Modal>
      <Confirm open={ask} danger={false} title="Apply the audio languages?"
        message={`${andList(langs.map((l) => l.label))}: the movies${rules?.series !== false ? " and series" : ""} go into the categories of their languages${m.picked.length ? `, ${nn(m.picked.length, "category")} linked` : ""}. Nothing is changed before you confirm.`}
        onCancel={() => setAsk(false)} onConfirm={() => { setAsk(false); run("apply"); }} />
    </>
  );
}

// who watches now (like XC VM): kind movies | series | episodes
export function useVodViewers() {
  const [v, setV] = useState({});
  usePoll(async () => { const r = await api("/admin/vod_viewers").catch(() => null); if (r) setV(r); }, 10000, []);
  return v;
}

export const viewersCol = (v, kind, prefix) => ({
  key: "viewers", label: "Viewers", render: (r) => {
    const n = v?.[kind]?.[r.id] || 0;
    return <ViewersCount n={n} kind={{ movies: "movie", episodes: "episode" }[kind] || kind} id={r.id} title={r.name || r.title || `#${r.id}`} testid={`${prefix}-viewers-${r.id}`} />;
  },
});

export const audioCol = (prefix) => ({
  key: "audio", label: "Audio", sortKey: "audio_lang", render: (r) => (
    <span className="flex flex-wrap items-center gap-1" data-testid={`${prefix}-audio-${r.id}`}>
      {r.audio_lang ? <span className={cx("px-1.5 rounded text-[10px] font-mono uppercase", r.audio_of ? "bg-purple-500/20 text-purple-200" : "bg-blue-500/20 text-blue-200")}
        title={r.audio_of ? `Language entry of #${r.audio_of}: follows it` : "Starts with this language"}>{r.audio_lang}{r.audio_of ? " · copy" : ""}</span> : null}
      {(r.audio_langs || []).length > 1 && !r.audio_of ? <span className="text-[10px] font-mono text-slate-500">{r.audio_langs.map((l) => l || "?").join(" ")}</span> : null}
    </span>
  ),
});
