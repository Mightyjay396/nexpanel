import { useState } from "react";
import { Lock, User, ArrowRight, ShieldCheck } from "lucide-react";
import { api, auth } from "../api";
import { useAuth } from "../App";
import { Button, Input } from "../ui";

export default function Login() {
  const { setUser, info } = useAuth();
  const [f, setF] = useState({ username: "", password: "", otp: "" });
  const [otp, setOtp] = useState(false);
  const [err, setErr] = useState("");
  const [busy, setBusy] = useState(false);

  const submit = async (e) => {
    e.preventDefault();
    setBusy(true);
    setErr("");
    try {
      const r = await api("/auth/login", { method: "POST", body: { ...f, otp: otp ? f.otp : undefined, access_code: window.NP_CODE || undefined } });
      auth.set(r.token);
      setUser(r.user);
    } catch (x) {
      // two-step login: the password was right, the authenticator code is asked next
      if (x.data?.otp_required) { if (otp) setErr(x.message); setOtp(true); setF((v) => ({ ...v, otp: "" })); } else setErr(x.message);
    }
    setBusy(false);
  };

  return (
    <div className="min-h-full grid lg:grid-cols-[1.1fr_1fr]">
      <div className="hidden lg:flex relative overflow-hidden border-r border-white/10 bg-side flex-col justify-between p-12">
        <div className="absolute inset-0 opacity-[0.07]" style={{ backgroundImage: "linear-gradient(#94a3b8 1px, transparent 1px), linear-gradient(90deg, #94a3b8 1px, transparent 1px)", backgroundSize: "36px 36px" }} />
        <div className="absolute -left-24 top-1/3 w-[520px] h-[520px] rounded-full bg-blue-600/10 blur-3xl" />
        <div className="relative flex items-center gap-2.5"><img src="/favicon.svg" alt="" className="w-8 h-8" /><span className="font-mono font-bold text-slate-100">{info.service_name || "NexPanel"}</span></div>
        <div className="relative space-y-5 max-w-md">
          <h1 className="font-mono text-4xl xl:text-5xl font-bold tracking-tight text-slate-50 leading-[1.05]">Streaming<br />control center.</h1>
          <p className="text-sm text-slate-400 leading-relaxed">Live channels, VOD, series, lines and resellers — one console. Streams start on the first viewer and stop when the last one leaves.</p>
          <div className="grid grid-cols-3 gap-3 pt-4">
            {[["On-demand", "live hubs"], ["Xtream", "compatible"], ["Real-time", "limits"]].map(([a, b]) => (
              <div key={a} className="rounded-lg border border-white/10 bg-surface/60 p-3">
                <div className="font-mono text-xs font-semibold text-blue-300">{a}</div>
                <div className="text-[11px] text-slate-500">{b}</div>
              </div>
            ))}
          </div>
        </div>
        <div className="relative text-[11px] font-mono text-slate-600">Erlang/OTP · Go · PostgreSQL · Valkey</div>
      </div>
      <div className="flex flex-col items-center justify-center p-6">
        <form onSubmit={submit} className="rise w-full max-w-sm space-y-5" data-testid="login-form">
          <div className="lg:hidden flex items-center gap-2 mb-6"><img src="/favicon.svg" alt="" className="w-7 h-7" /><span className="font-mono font-bold">{info.service_name || "NexPanel"}</span></div>
          <div>
            <h2 className="font-mono text-2xl font-bold text-slate-100">Sign in</h2>
            <p className="text-xs text-slate-500 mt-1">Admin and reseller access</p>
          </div>
          <div className="space-y-3">
            <div className="relative">
              <User className="w-4 h-4 absolute left-3 top-2.5 text-slate-500" />
              <Input data-testid="login-username-input" autoFocus autoComplete="username" placeholder="Username" value={f.username} onChange={(e) => setF({ ...f, username: e.target.value })} className="pl-9 h-10 text-sm" />
            </div>
            <div className="relative">
              <Lock className="w-4 h-4 absolute left-3 top-2.5 text-slate-500" />
              <Input data-testid="login-password-input" type="password" autoComplete="current-password" placeholder="Password" value={f.password} onChange={(e) => setF({ ...f, password: e.target.value })} className="pl-9 h-10 text-sm" />
            </div>
            {otp && (
              <div className="relative" data-testid="login-otp-box">
                <ShieldCheck className="w-4 h-4 absolute left-3 top-2.5 text-emerald-400" />
                <Input data-testid="login-otp-input" autoFocus inputMode="numeric" autoComplete="one-time-code" maxLength={7} placeholder="6-digit code of your authenticator app"
                  value={f.otp} onChange={(e) => setF({ ...f, otp: e.target.value.replace(/[^0-9 ]/g, "") })} className="pl-9 h-10 text-sm font-mono tracking-widest" />
              </div>
            )}
          </div>
          {err && <div data-testid="login-error" className="text-xs text-rose-300 bg-rose-500/10 border border-rose-500/30 rounded-md px-3 py-2">{err}</div>}
          <Button type="submit" variant="primary" loading={busy} className="w-full h-10 text-sm" data-testid="login-submit-btn">Sign in <ArrowRight className="w-4 h-4" /></Button>
        </form>
        <div className="mt-6 text-center text-[10px] font-mono text-slate-600" data-testid="login-version">NexPanel v{info.version || "…"}</div>
      </div>
    </div>
  );
}
