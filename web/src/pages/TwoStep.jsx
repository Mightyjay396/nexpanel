import { useEffect, useState } from "react";
import QRCode from "qrcode";
import { ShieldCheck, ShieldOff } from "lucide-react";
import { api } from "../api";
import { Button, Card, CopyBtn, Field, IconBtn, Input, useToast } from "../ui";

const digits = (v) => v.replace(/[^0-9]/g, "").slice(0, 6);

// My Account: two-step login with an authenticator app (Google Authenticator, Authy, 1Password, Aegis...)
export function TwoStepCard() {
  const toast = useToast();
  const [on, setOn] = useState(null);
  const [setup, setSetup] = useState(null);
  const [code, setCode] = useState("");
  const [busy, setBusy] = useState(false);
  useEffect(() => { api("/auth/2fa").then((r) => setOn(r.enabled)).catch(() => setOn(false)); }, []);
  const start = async () => {
    setBusy(true);
    try { const r = await api("/auth/2fa/setup", { method: "POST" }); setSetup({ ...r, qr: await QRCode.toDataURL(r.uri, { margin: 1, width: 180 }) }); setCode(""); } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const send = async (what) => {
    setBusy(true);
    try {
      const r = await api(`/auth/2fa/${what}`, { method: "POST", body: { code } });
      setOn(r.enabled); setSetup(null); setCode("");
      toast(r.enabled ? "Two-step login is on: the code is asked at each sign-in" : "Two-step login is off");
    } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  if (on === null) return null;
  return (
    <Card className="p-5 space-y-4" data-testid="two-step-card">
      <div className="flex items-center justify-between gap-3">
        <h2 className="font-mono text-sm font-semibold flex items-center gap-2"><ShieldCheck className="w-4 h-4 text-emerald-300" />Two-step login</h2>
        <span data-testid="two-step-state" className={on ? "text-xs text-emerald-300" : "text-xs text-slate-500"}>{on ? "On" : "Off"}</span>
      </div>
      <p className="text-xs text-slate-400">After your password, the panel asks the 6-digit code of an authenticator app on your phone. A stolen password alone no longer opens your account.</p>
      {!on && !setup && <Button variant="primary" loading={busy} onClick={start} data-testid="two-step-start-btn">Turn on</Button>}
      {setup && (
        <div className="grid sm:grid-cols-[auto_1fr] gap-5 items-start" data-testid="two-step-setup">
          <img src={setup.qr} alt="QR code to scan" className="w-[180px] h-[180px] rounded-md bg-white p-1" data-testid="two-step-qr" />
          <div className="space-y-3">
            <p className="text-xs text-slate-300">1. Scan this code with your authenticator app, or type this key in it:</p>
            <div className="flex items-center gap-2"><code className="font-mono text-xs text-amber-200 break-all" data-testid="two-step-secret">{setup.secret}</code><CopyBtn value={setup.secret} /></div>
            <div className="max-w-[16rem]"><Field label="2. Type the 6-digit code the app shows">
              <Input inputMode="numeric" autoComplete="one-time-code" value={code} onChange={(e) => setCode(digits(e.target.value))} className="font-mono tracking-widest" data-testid="two-step-code-input" />
            </Field></div>
            <div className="flex gap-2">
              <Button variant="primary" loading={busy} disabled={code.length !== 6} onClick={() => send("enable")} data-testid="two-step-enable-btn">Turn on</Button>
              <Button onClick={() => setSetup(null)} data-testid="two-step-cancel-btn">Cancel</Button>
            </div>
          </div>
        </div>
      )}
      {on && (
        <div className="flex flex-wrap items-end gap-2">
          <div className="w-[16rem]"><Field label="Code of your app, to turn it off">
            <Input inputMode="numeric" value={code} onChange={(e) => setCode(digits(e.target.value))} className="font-mono tracking-widest" data-testid="two-step-off-code-input" />
          </Field></div>
          <Button variant="danger" loading={busy} disabled={code.length !== 6} onClick={() => send("disable")} data-testid="two-step-disable-btn">Turn off</Button>
        </div>
      )}
    </Card>
  );
}

// Administrators: an admin who lost their phone (full admins only)
export function TwoStepReset({ r, done }) {
  const toast = useToast();
  const reset = async () => {
    if (!window.confirm(`Turn off two-step login for ${r.username}? They sign in with their password only until they turn it on again.`)) return;
    try { await api(`/admin/admins/${r.id}/2fa_reset`, { method: "POST" }); toast(`Two-step login turned off for ${r.username}`); done?.reload?.(); } catch (e) { toast(e.message, "err"); }
  };
  return <IconBtn icon={ShieldOff} title="Turn off two-step login (lost phone)" onClick={reset} data-testid={`admin-2fa-reset-${r.id}`} />;
}
