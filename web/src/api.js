const TOKEN = "np_token";

export const auth = {
  get token() { return localStorage.getItem(TOKEN); },
  set(t) { t ? localStorage.setItem(TOKEN, t) : localStorage.removeItem(TOKEN); },
};

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// back from another app: wait until the page is shown again (the phone wakes its connection meanwhile)
const shown = () => document.visibilityState !== "hidden" ? Promise.resolve() : new Promise((r) => {
  const f = () => { if (document.visibilityState !== "hidden") { document.removeEventListener("visibilitychange", f); r(); } };
  document.addEventListener("visibilitychange", f);
});

// a dropped connection (app switched, phone asleep, network waking up): reads are retried quietly, changes are never sent twice
async function send(url, opts) {
  for (let i = 0; ; i++) {
    try { return await fetch(url, opts); } catch {
      if (opts.method !== "GET" || i >= 3) {
        const e = new Error(navigator.onLine === false ? "You are offline: check your connection" : "The panel could not be reached: check your connection and try again");
        e.network = true;
        throw e;
      }
      await shown();
      await sleep([700, 2000, 4000][i]);
    }
  }
}

// raw: a file / text sent as it is (a list of hundreds of MB, no JSON around it)
export async function api(path, { method = "GET", body, query, raw } = {}) {
  let url = "/api" + path;
  if (query) {
    const q = new URLSearchParams(Object.entries(query).filter(([, v]) => v !== "" && v !== undefined && v !== null));
    if ([...q].length) url += "?" + q;
  }
  const res = await send(url, {
    method,
    headers: { "Content-Type": raw !== undefined ? "text/plain" : "application/json", ...(auth.token ? { Authorization: "Bearer " + auth.token } : {}) },
    body: raw !== undefined ? raw : body !== undefined ? JSON.stringify(body) : undefined,
  });
  let data = null;
  try { data = await res.json(); } catch { /* empty */ }
  if (res.status === 401 && path !== "/auth/login") {
    auth.set(null);
    window.dispatchEvent(new Event("np-logout"));
  }
  if (!res.ok) { const e = new Error((data && data.error) || `Request failed (${res.status})`); e.data = data; throw e; }
  return data;
}

export const fmt = {
  date(v) { if (!v) return "—"; const d = new Date(v); return d.toLocaleDateString(undefined, { year: "numeric", month: "short", day: "2-digit" }); },
  // line expiry: the day and the hour it ends (like XC VM / XUI), in the browser's time
  expiry(v) { if (!v) return "—"; const d = new Date(v), p = (n) => String(n).padStart(2, "0"); return `${fmt.date(v)} ${p(d.getHours())}:${p(d.getMinutes())}`; },
  dateTime(v) { if (!v) return "—"; return new Date(v).toLocaleString(undefined, { month: "short", day: "2-digit", hour: "2-digit", minute: "2-digit" }); },
  dur(s) { s = Math.max(0, Math.floor(s || 0)); const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60); return h ? `${h}h ${m}m` : m ? `${m}m ${s % 60}s` : `${s}s`; },
  bytes(b) { if (!b) return "0 B"; const u = ["B", "KB", "MB", "GB", "TB"]; const i = Math.min(4, Math.floor(Math.log(b) / Math.log(1024))); return (b / 1024 ** i).toFixed(i > 1 ? 1 : 0) + " " + u[i]; },
  mbps(v) { return (Number(v) || 0) >= 1000 ? ((v / 1000).toFixed(2) + " Gb/s") : ((Number(v) || 0).toFixed(1) + " Mb/s"); },
  kbps(bps) { const k = (bps || 0) / 1000; return k >= 1000 ? (k / 1000).toFixed(1) + " Mb/s" : Math.round(k) + " kb/s"; },
  credits(v) { return Number(v || 0).toLocaleString(undefined, { maximumFractionDigits: 2 }); },
  // a package's length: "1 month", "3 months", "30 days" (a trial in hours)
  pkgDur(p) {
    if (p.is_trial) return `${p.trial_hours} h`;
    const m = p.duration_months || 0, d = p.duration_days || 0, s = (n, w) => `${n} ${w}${n === 1 ? "" : "s"}`;
    return m && d ? `${s(m, "month")} + ${s(d, "day")}` : m ? s(m, "month") : s(d, "day");
  },
};

// n calendar months later, in UTC like the server (np_add_months): the same day, the last day of a month stays the last day
export const addMonths = (t, n) => {
  if (!n) return t;
  const d = new Date(t), y = d.getUTCFullYear(), mo = d.getUTCMonth(), last = (m) => new Date(Date.UTC(y, m + 1, 0)).getUTCDate();
  const day = d.getUTCDate() === last(mo) ? last(mo + n) : Math.min(d.getUTCDate(), last(mo + n));
  return Date.UTC(y, mo + n, day, d.getUTCHours(), d.getUTCMinutes(), d.getUTCSeconds(), d.getUTCMilliseconds());
};

export function lineStatus(l) {
  if (!l.enabled) return "disabled";
  if (l.expires_at && new Date(l.expires_at) < new Date()) return "expired";
  if (l.is_trial) return "trial";
  return "active";
}

// a GitHub module: owner/name, or owner/name/folder (a module in a folder of a repository)
export const ghUrl = (repo) => {
  const [o, r, ...p] = String(repo || "").split("/");
  return p.length ? `https://github.com/${o}/${r}/tree/HEAD/${p.join("/")}` : `https://github.com/${repo}`;
};
