import { useState } from "react";
import { AlertTriangle } from "lucide-react";
import { useAuth } from "../App";
import ResourcePage, { useLookups } from "../Resource";
import { CopyBtn, Input, PageHead, Status, Toggle, cx } from "../ui";
import { ADMIN_PAGES, RESELLER_PERMS, can } from "../perms";
import { AccountTabs } from "./RenewalCard";
import { PasswordCard } from "./Settings";
import { TwoStepCard, TwoStepReset } from "./TwoStep";
import { CodeInput, CodeSwitch, genCode } from "./codes";

const clean = (keys) => (f) => { const b = { ...f }; keys.forEach((k) => delete b[k]); if (b.password === "") delete b.password; return b; };
const groupOpts = (admin) => (l) => (l.groups || []).filter((g) => !!g.is_admin === admin).map((g) => ({ value: g.id, label: g.name }));

function Check({ on, set, label, hint, testid }) {
  return (
    <label className={cx("flex items-start gap-2 rounded-md border px-2.5 py-2 cursor-pointer transition-colors", on ? "border-blue-500/40 bg-blue-600/10" : "border-white/10 hover:border-white/20")}>
      <input type="checkbox" className="accent-blue-500 mt-0.5" checked={on} onChange={() => set(!on)} data-testid={testid} />
      <span><span className="block text-xs text-slate-200">{label}</span>{hint && <span className="block text-[10px] text-slate-500">{hint}</span>}</span>
    </label>
  );
}

function PermGrid({ v, set }) {
  const p = v.permissions || [];
  const flip = (k, on) => set("permissions", on ? [...p.filter((x) => x !== k), k] : p.filter((x) => x !== k));
  if (v.id === 1) return <p className="text-[11px] text-slate-400" data-testid="perm-full-access">This group always has full access.</p>;
  if (v.is_admin) {
    const all = p.includes("*");
    return (
      <div className="space-y-2" data-testid="perm-grid-admin">
        <Toggle testid="perm-all-toggle" checked={all} onChange={(x) => set("permissions", x ? ["*"] : [])} label="Full access (every page, including future ones)" />
        {!all && <div className="grid sm:grid-cols-3 gap-1.5">
          {ADMIN_PAGES.filter((pg) => !pg.hidden && !pg.noPerm).map((pg) => <Check key={pg.key} on={p.includes(pg.key)} set={(x) => flip(pg.key, x)} label={pg.label} testid={`perm-${pg.key}`} />)}
        </div>}
        <p className="text-[10px] text-slate-500">Groups, Administrators and Access Codes give control over every admin: keep them for trusted people.</p>
      </div>
    );
  }
  return (
    <div className="grid sm:grid-cols-2 gap-1.5" data-testid="perm-grid-reseller">
      {RESELLER_PERMS.map(([k, l, h]) => <Check key={k} on={p.includes(k)} set={(x) => flip(k, x)} label={l} hint={h} testid={`perm-${k}`} />)}
    </div>
  );
}

export function Groups() {
  const [lk, reloadLk] = useLookups();
  const reseller = (v) => !v.is_admin;
  return (
    <ResourcePage testid="groups-page" title="Groups" sub="Like XUI member groups: admin groups choose the pages, reseller groups choose actions, packages and sub-resellers" endpoint="/admin/groups"
      lookups={lk} createLabel="Add group" modalWide bulk={[]} onSaved={reloadLk} canDelete={(r) => r.id !== 1}
      defaults={{ is_admin: false, permissions: ["delete_lines", "view_connections", "change_passwords"], package_ids: [], subgroup_ids: [], trials_allowed: 5, trials_period: "day",
        min_trial_credits: 0, subreseller_price: 0, min_username_length: 6, min_password_length: 6, notice: "" }}
      toBody={clean(["members"])}
      fields={[
        { key: "name", label: "Name", required: true },
        { key: "is_admin", label: "Type", type: "custom", render: (v, set) => (
          <div className="h-9 flex items-center gap-1" data-testid="group-type">
            {[[true, "Admin group"], [false, "Reseller group"]].map(([x, l]) => (
              <button type="button" key={l} disabled={!!v.id && v.members > 0} data-testid={`group-type-${x ? "admin" : "reseller"}`}
                onClick={() => { set("is_admin", x); set("permissions", []); }}
                className={cx("px-3 h-8 rounded-md text-xs border disabled:opacity-60", !!v.is_admin === x ? "bg-blue-600/20 border-blue-500/50 text-blue-200" : "border-white/10 text-slate-400")}>{l}</button>
            ))}
          </div>) },
        { key: "permissions", label: "Permissions", type: "custom", render: (v, set) => <PermGrid v={v} set={set} /> },
        { key: "package_ids", label: "Packages they can sell", type: "multiselect", show: reseller, optionsFrom: (l) => (l.packages || []).map((p) => ({ value: p.id, label: p.name })) },
        { key: "subgroup_ids", label: "Groups they can give to sub-resellers", type: "multiselect", show: (v) => reseller(v) && (v.permissions || []).includes("create_subresellers"),
          optionsFrom: groupOpts(false) },
        { key: "subreseller_price", label: "Price of a new sub-reseller (credits)", type: "number", step: "0.01", show: (v) => reseller(v) && (v.permissions || []).includes("create_subresellers") },
        { key: "trials_allowed", label: "Trials allowed", type: "number", show: reseller },
        { key: "trials_period", label: "Per", type: "select", stringValue: true, noEmpty: true, show: reseller, options: [{ value: "day", label: "Day" }, { value: "week", label: "Week" }, { value: "month", label: "Month" }] },
        { key: "min_trial_credits", label: "Credits needed to make trials", type: "number", step: "0.01", show: reseller, hint: "Trials stay free; the reseller just needs this balance" },
        { key: "min_username_length", label: "Min. line username length", type: "number", show: reseller },
        { key: "min_password_length", label: "Min. line password length", type: "number", show: reseller },
        { key: "notice", label: "Message on their dashboard", type: "textarea", show: reseller },
      ]}
      columns={[
        { key: "name", label: "Name", render: (r) => <span className="font-medium">{r.name}</span> },
        { key: "is_admin", label: "Type", render: (r) => <Status value={r.is_admin ? "online" : "active"} label={r.is_admin ? "Admin" : "Reseller"} testid={`group-kind-${r.id}`} /> },
        { key: "permissions", label: "Permissions", render: (r) => <span className="font-mono text-slate-400">{(r.permissions || []).includes("*") ? "Full access" : (r.permissions || []).length}</span> },
        { key: "packages", label: "Packages", sortKey: "package_ids", render: (r) => <span className="font-mono text-slate-400">{r.is_admin ? "—" : (r.package_ids || []).length}</span> },
        { key: "members", label: "Members", render: (r) => <span className="font-mono" data-testid={`group-members-${r.id}`}>{r.members}</span> },
      ]}
    />
  );
}

export function Admins() {
  const [lk] = useLookups();
  const { user } = useAuth();
  return (
    <ResourcePage testid="admins-page" title="Administrators" sub="People who manage the panel; their group decides which pages they see" endpoint="/admin/admins" lookups={lk}
      createLabel="Add administrator" bulk={[]} defaults={{ enabled: true, group_id: 1 }} toForm={(r) => ({ ...r, password: "" })}
      toBody={clean(["group_name", "last_login", "credits", "role", "parent_id", "max_trials_per_day"])}
      filters={[{ key: "enabled", label: "Any state", options: [{ value: "true", label: "Enabled" }, { value: "false", label: "Disabled" }] }, { key: "group_id", label: "All groups", options: groupOpts(true) }]}
      fields={[
        { key: "username", label: "Username", required: true },
        { key: "password", label: "Password", type: "password", hint: "At least 8 characters. Leave empty to keep the current one." },
        { key: "email", label: "Email" },
        { key: "group_id", label: "Admin group", type: "select", placeholder: "Choose a group…", optionsFrom: groupOpts(true) },
        { key: "enabled", label: "Enabled", type: "toggle", toggleLabel: "Can sign in" },
        { key: "notes", label: "Notes", type: "textarea" },
      ]}
      columns={[
        { key: "username", label: "Username", render: (r) => <span className="font-mono text-blue-300">{r.username}{r.id === user.id && <span className="ml-1.5 text-[10px] text-slate-500">(you)</span>}</span> },
        { key: "group_name", label: "Group", render: (r) => <span data-testid={`admin-group-${r.id}`}>{r.group_name}</span> },
        { key: "enabled", label: "State", render: (r) => <Status value={r.enabled ? "enabled" : "disabled"} /> },
        { key: "two_step", label: "Two-step login", render: (r) => <span data-testid={`admin-2fa-${r.id}`} className={r.two_step ? "text-emerald-300" : "text-slate-500"}>{r.two_step ? "On" : "Off"}</span> },
        { key: "last_login", label: "Last login", render: (r) => <span className="font-mono text-slate-500">{r.last_login ? new Date(r.last_login).toLocaleString() : "—"}</span> },
      ]}
      rowActions={can(user, "*") ? (r, ctx) => r.two_step && r.id !== user.id && <TwoStepReset r={r} done={ctx} /> : undefined}
    />
  );
}



const KIND = { admin: "Administrators", reseller: "Resellers", mag: "MAG boxes (portal)" };

export function AccessCodes() {
  const [lk] = useLookups();
  const [rk, setRk] = useState(0);
  const { info } = useAuth();
  const [rows, setRows] = useState([]);
  const url = (c) => `${info.public_url}/${c}/`;
  const kinds = new Set(rows.filter((r) => r.enabled && r.kind !== "mag").map((r) => r.kind));
  return (
    <div className="space-y-4">
      {kinds.size > 0 && kinds.size < 2 && (
        <div className="rounded-lg p-3 border border-amber-500/30 bg-amber-500/5 text-xs text-amber-100 flex gap-2" data-testid="access-codes-warning">
          <AlertTriangle className="w-4 h-4 shrink-0 text-amber-300" />
          {kinds.has("admin") ? "Resellers cannot sign in: add a reseller access code." : "Administrators cannot sign in anymore: add an admin access code."}
        </div>
      )}
      <ResourcePage testid="access-codes-page" title="Access Codes" sub="Secret panel addresses like XUI. Once an admin or reseller code exists, the panel only opens at its address; the plain address shows 404. A MAG portal code gives the MAG boxes their portal at its address (/c/ keeps working)." endpoint="/admin/access_codes" reloadKey={rk}
        lookups={lk} createLabel="Add access code" bulk={[]} defaults={{ code: genCode(), kind: "admin", group_ids: [], whitelist: "", enabled: true }}
        onLoad={setRows}
        fields={[
          { key: "code", label: "Code", type: "custom", render: (v, set) => <CodeInput v={v} set={set} /> },
          { key: "kind", label: "Who signs in here", type: "select", stringValue: true, noEmpty: true, options: Object.entries(KIND).map(([value, label]) => ({ value, label })) },
          { key: "group_ids", label: "Only these groups", type: "multiselect", optionsFrom: (l, v) => groupOpts(v.kind === "admin")(l), hint: "None selected = every group of this type", show: (v) => v.kind !== "mag" },
          { key: "whitelist", label: "Allowed IPs", type: "textarea", placeholder: "Empty = any IP. One IP or range per line, e.g. 203.0.113.7 or 10.0.0.0/8" },
          { key: "enabled", label: "Enabled", type: "toggle", toggleLabel: "Code works" },
          { key: "notes", label: "Notes", type: "textarea" },
        ]}
        columns={[
          { key: "code", label: "Address", render: (r) => <span className="inline-flex items-center gap-1"><span className="font-mono text-blue-300" data-testid={`access-url-${r.id}`}>{url(r.code)}</span><CopyBtn text={url(r.code)} what="Address" testid={`copy-access-${r.id}`} /></span> },
          { key: "kind", label: "For", render: (r) => <span data-testid={`access-kind-${r.id}`}>{KIND[r.kind] || r.kind}</span> },
          { key: "groups", label: "Groups", sortKey: "group_ids", render: (r) => <span className="text-slate-400">{r.kind === "mag" ? "—" : (r.group_ids || []).length ? (r.group_ids || []).map((g) => (lk.groups || []).find((x) => x.id === g)?.name || g).join(", ") : "All"}</span> },
          { key: "whitelist", label: "IPs", render: (r) => <span className="font-mono text-slate-400">{r.whitelist ? r.whitelist.split(/[\s,;]+/).filter(Boolean).length : "Any"}</span> },
          { key: "enabled", label: "State", render: (r) => <CodeSwitch r={r} done={() => setRk((x) => x + 1)} /> },
        ]}
      />
    </div>
  );
}

export function MyAccount() {
  const { user } = useAuth();
  return (
    <div className="space-y-4 rise" data-testid="my-account-page">
      <PageHead title="My Account" sub={`Signed in as ${user.username} · ${user.group_name || user.role}`} />
      {can(user, "cards") ? <AccountTabs base="/admin/cards/renewal/mine" mine><PasswordCard /><TwoStepCard /></AccountTabs> : <><PasswordCard /><TwoStepCard /></>}
    </div>
  );
}
