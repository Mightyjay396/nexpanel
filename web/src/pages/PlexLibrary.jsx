import { useState } from "react";
import { Library, LogIn } from "lucide-react";
import { api } from "../api";
import { Button, Input, useToast } from "../ui";

// Watch folder form: the Plex token (typed, or from a Plex account) and the library to import
export function PlexLibrary({ form, set }) {
  const toast = useToast();
  const [libs, setLibs] = useState(null);
  const [busy, setBusy] = useState(false);
  const [acct, setAcct] = useState(null);
  const load = async () => {
    setBusy(true);
    try {
      const r = await api("/admin/plex/sections", { method: "POST", body: { url: form.plex_url, token: form.plex_token || "", folder_id: form.id || 0 } });
      setLibs(r.sections);
      if (!r.sections.length) toast("No movie or TV show library on this Plex server", "err");
    } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const signIn = async () => {
    setBusy(true);
    try { const r = await api("/admin/plex/token", { method: "POST", body: acct }); set("plex_token", r.token); setAcct(null); toast("Token received from your Plex account"); } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const pick = (l) => {
    set("plex_section", l.key);
    set("kind", l.type === "show" ? "series" : "movie");
    if (!form.name) set("name", `Plex · ${l.title}`);
    if (form.plex_mode === "path" && !form.plex_from && l.locations[0]) { set("plex_from", l.locations[0]); set("plex_to", l.locations[0]); }
  };
  const cur = (libs || []).find((l) => l.key === form.plex_section);
  return (
    <div className="space-y-3" data-testid="plex-library">
      <div className="flex flex-wrap gap-2">
        <Button loading={busy} disabled={!form.plex_url} onClick={load} data-testid="plex-load-btn"><Library className="w-3.5 h-3.5" />Load the libraries</Button>
        {!acct && <Button variant="ghost" onClick={() => setAcct({ username: "", password: "" })} data-testid="plex-signin-open"><LogIn className="w-3.5 h-3.5" />Get the token with my Plex account</Button>}
      </div>
      {acct && (
        <div className="grid sm:grid-cols-[1fr_1fr_auto] gap-2 items-center" data-testid="plex-signin">
          <Input placeholder="Plex email or username" value={acct.username} onChange={(e) => setAcct({ ...acct, username: e.target.value })} data-testid="plex-signin-user" />
          <Input type="password" autoComplete="new-password" placeholder="Plex password (never kept)" value={acct.password} onChange={(e) => setAcct({ ...acct, password: e.target.value })} data-testid="plex-signin-pass" />
          <Button variant="primary" loading={busy} disabled={!acct.username || !acct.password} onClick={signIn} data-testid="plex-signin-btn">Get token</Button>
        </div>
      )}
      {libs && (
        <div className="flex flex-wrap gap-2" data-testid="plex-libraries">
          {libs.map((l) => (
            <button key={l.key} type="button" onClick={() => pick(l)} data-testid={`plex-lib-${l.key}`}
              className={`px-3 py-2 rounded-lg border text-left text-xs transition-colors ${form.plex_section === l.key ? "border-amber-400/60 bg-amber-400/10 text-amber-100" : "border-white/10 hover:border-white/25 text-slate-300"}`}>
              <div className="font-medium">{l.title}</div>
              <div className="text-[10px] text-slate-500">{l.type === "show" ? "TV shows" : "Movies"} · {l.locations.join(", ")}</div>
            </button>
          ))}
        </div>
      )}
      <div className="text-[11px] text-slate-500" data-testid="plex-section-state">
        {form.plex_section ? `Library #${form.plex_section}${cur ? ` · ${cur.title}` : ""} chosen (${form.kind === "series" ? "TV shows" : "movies"})` : "No library chosen yet"}
      </div>
    </div>
  );
}
