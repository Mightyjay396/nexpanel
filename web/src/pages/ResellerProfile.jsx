import { useEffect, useState } from "react";
import { Globe, KeyRound, RefreshCw, Save, ShieldCheck } from "lucide-react";
import { api } from "../api";
import { useAuth } from "../App";
import { Button, Card, Confirm, CopyBtn, Field, Input, PageHead, Textarea, cx, useToast } from "../ui";
import { CheckBadge } from "./Domains";
import { PasswordCard } from "./Settings";
import { AccountTabs } from "./RenewalCard";

// My account (reseller): the API key of the Trial / Line API (seen, copied, replaced), the IPs allowed to use it, the password
export default function ResellerAccount() {
  const { user } = useAuth();
  return (
    <div className="space-y-4 rise" data-testid="reseller-account-page">
      <PageHead title="My account" sub={`Signed in as ${user.username}${user.group_name ? ` · ${user.group_name}` : ""}`} />
      <AccountTabs base="/reseller/renewal_card">
        <ApiKeyCard />
        <DomainCard />
        <PasswordCard />
      </AccountTabs>
    </div>
  );
}

const state = (k) => (!k.api_on ? ["off", "Reseller API turned off by the administrator"] : !k.api_enabled ? ["off", "Turned off for your account by the administrator"] : ["on", "Active"]);

function ApiKeyCard() {
  const toast = useToast();
  const { info } = useAuth();
  const [k, setK] = useState(null);
  const [ips, setIps] = useState("");
  const [shown, setShown] = useState(false);
  const [ask, setAsk] = useState(false);
  const [busy, setBusy] = useState(false);
  const put = (r) => { setK(r); setIps((r.api_ips || "").split(",").filter(Boolean).join("\n")); };
  useEffect(() => { api("/reseller/api_key").then(put).catch((e) => toast(e.message, "err")); }, [toast]);
  if (!k) return null;
  const [st, label] = state(k);
  const base = String(k.api_base || info.public_url || window.location.origin).replace(/\/+$/, "");
  const renew = async () => {
    setBusy(true);
    try { put(await api("/reseller/api_key/new", { method: "POST", body: {} })); setShown(true); toast("New API key ready: the old one no longer works"); } catch (e) { toast(e.message, "err"); }
    setBusy(false); setAsk(false);
  };
  const saveIps = async () => {
    setBusy(true);
    try { put(await api("/reseller/api_key", { method: "PUT", body: { api_ips: ips.split(/[\s,;]+/).filter(Boolean).join(",") } })); toast("Allowed IPs saved"); } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const ipsChanged = ips.split(/[\s,;]+/).filter(Boolean).sort().join(",") !== (k.api_ips || "").split(",").filter(Boolean).sort().join(",");
  return (
    <Card className="p-5 space-y-4" data-testid="reseller-api-card">
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div>
          <h2 className="font-mono text-sm font-semibold flex items-center gap-2"><KeyRound className="w-4 h-4 text-blue-300" />My API key</h2>
          <p className="text-xs text-slate-400 mt-1">For your website, shop or bot: the Trial API and the Line API (XC VM compatible) create and renew your lines with <span className="font-mono">api_key=</span>your key.</p>
        </div>
        <span className={cx("inline-flex items-center gap-1.5 px-2 py-1 rounded border text-[11px] font-medium", st === "on" ? "border-emerald-500/30 bg-emerald-500/10 text-emerald-300" : "border-rose-500/30 bg-rose-500/10 text-rose-300")}
          data-testid="reseller-api-state">{label}</span>
      </div>
      <div className="flex flex-wrap items-center gap-2">
        <span className="font-mono text-sm text-slate-200 flex-1 min-w-[260px] break-all tracking-wide rounded-md border border-white/10 bg-black/20 px-3 py-2" data-testid="reseller-api-key">
          {shown ? k.api_key : `${"•".repeat(16)}${k.api_key.slice(-4)}`}
        </span>
        <Button onClick={() => setShown(!shown)} data-testid="reseller-api-show-btn">{shown ? "Hide" : "Show"}</Button>
        <CopyBtn text={k.api_key} what="API key" testid="reseller-api-copy-btn" />
        <Button icon={RefreshCw} onClick={() => setAsk(true)} data-testid="reseller-api-new-btn">New key</Button>
      </div>
      <div className="rounded-md border border-slate-800 bg-black/20 p-3 space-y-1.5" data-testid="reseller-api-address">
        <div className="text-[10px] font-semibold uppercase tracking-[0.14em] text-slate-500">API address</div>
        {[["Trial API", "/trial_api"], ["Line API", "/line_api"]].map(([l, p]) => (
          <div key={p} className="flex flex-wrap items-center gap-2 text-xs">
            <span className="w-20 text-slate-500">{l}</span><span className="font-mono text-blue-300 break-all">{base}{p}</span><CopyBtn text={`${base}${p}`} what={l} testid={`reseller-api-copy${p.replace("/", "-")}`} />
          </div>
        ))}
      </div>
      <Field label="Allowed IPs (optional)" hint="Empty = your key works from any IP. To limit it, one IP or range (CIDR) per line, e.g. 203.0.113.10 or 198.51.100.0/24.">
        <Textarea rows={3} value={ips} onChange={(e) => setIps(e.target.value)} placeholder="Any IP" data-testid="reseller-api-ips" />
      </Field>
      <div className="flex items-center justify-between gap-3">
        <span className="text-[11px] text-slate-500 flex items-center gap-1.5"><ShieldCheck className="w-3.5 h-3.5" />Keep your key private: anyone who has it can create lines with your credits.</span>
        <Button variant="primary" icon={Save} loading={busy} disabled={!ipsChanged} onClick={saveIps} data-testid="reseller-api-ips-save-btn">Save IPs</Button>
      </div>
      <Confirm open={ask} danger busy={busy} title="Make a new API key?" onCancel={() => setAsk(false)} onConfirm={renew}
        message="Your current key stops working right away: put the new one in your website, shop or bot." />
    </Card>
  );
}

// My account > My domain: the reseller's own domain, written in the links and apps of his lines (same as Resellers > Edit)
function DomainCard() {
  const toast = useToast();
  const [cur, setCur] = useState(null);
  const [dns, setDns] = useState("");
  const [res, setRes] = useState(null);
  const [busy, setBusy] = useState(false);
  const put = (r) => { setCur(r); setDns(r.dns || ""); };
  useEffect(() => { api("/reseller/dns").then(put).catch((e) => toast(e.message, "err")); }, [toast]);
  if (!cur) return null;
  const save = async () => {
    setBusy(true);
    try { put(await api("/reseller/dns", { method: "PUT", body: { dns } })); setRes(null); toast(dns ? "Domain saved: your lines' links now use it" : "Domain removed: your lines use the panel's address"); } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const test = async () => {
    setBusy(true);
    try { setRes(await api("/reseller/dns/check", { method: "POST", body: { address: dns } })); } catch (e) { setRes(null); toast(e.message, "err"); }
    setBusy(false);
  };
  return (
    <Card className="p-5 space-y-4" data-testid="reseller-dns-card">
      <div>
        <h2 className="font-mono text-sm font-semibold flex items-center gap-2"><Globe className="w-4 h-4 text-blue-300" />My domain</h2>
        <p className="text-xs text-slate-400 mt-1">Written in the links and apps of the lines you create (not of your sub-resellers). Point it to the server, or put it behind Cloudflare or a reverse proxy. Empty = the panel's address.</p>
      </div>
      <div className="flex gap-2">
        <Input value={dns} onChange={(e) => { setDns(e.target.value); setRes(null); }} placeholder="tv.example.com or https://tv.example.com" data-testid="reseller-own-dns" />
        <Button icon={Globe} loading={busy} disabled={!dns} onClick={test} data-testid="reseller-own-dns-test-btn">Test</Button>
      </div>
      {res && <div className="flex items-center gap-2 text-[11px] text-slate-400" data-testid="reseller-own-dns-result"><CheckBadge status={res.status} detail={res.detail} testid="reseller-own-dns-check" /><span className="truncate">{res.detail}</span></div>}
      <div className="flex items-center justify-between gap-3">
        <span className="text-[11px] text-slate-500 break-all">Links now: <span className="font-mono text-blue-300">{cur.public_url}</span></span>
        <Button variant="primary" icon={Save} loading={busy} disabled={dns.trim() === (cur.dns || "")} onClick={save} data-testid="reseller-own-dns-save-btn">Save domain</Button>
      </div>
    </Card>
  );
}
