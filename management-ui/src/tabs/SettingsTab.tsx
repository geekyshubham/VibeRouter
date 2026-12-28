/* ============================================================================
   SettingsTab — everything that can be set from a browser:
     Routing           how accounts take turns, retries               /config
     Limits and usage  how often limits are checked, what is recorded,
                       where prices come from                /console-settings
     5-hour limit      whether Codex's starts by itself      /console-settings
     Network           outgoing HTTP(S) or SOCKS proxy                /config
     Privacy and look  this browser only
     Diagnostics       file logging, request log, debug               /config
     About             version, computer, help
   Each control saves by itself and says so. The two backends load apart, so
   one that fails leaves the other panels working.
   ========================================================================== */
import { useEffect, useRef, useState, type ReactNode } from 'react';
import { Link } from 'react-router-dom';
import { useQueryClient } from '@tanstack/react-query';
import { useManagementQuery } from '../lib/useManagementQuery';
import apiClient from '../lib/apiClient';
import type { BackendConfig, ConsoleSettings, Pricing } from '../lib/types';
import { absolute, bytes, moment, num, plural } from '../lib/format';
import { failed } from '../lib/errors';
import { HELP_URL, ISSUES_URL, RELEASES_URL } from '../lib/links';
import { priceSource } from '../lib/models';
import { useHideEmail } from '../lib/privacy';
import { useBusy } from '../lib/useBusy';
import { useAccounts, useClientInfo, useConsoleSettings, usePricing, useRouting } from '../lib/useConsoleData';
import { useOptimisticWrite } from '../lib/useOptimisticWrite';
import Icon from '../lib/icons';
import CopyButton from '../components/CopyButton';
import PageHeader from '../components/PageHeader';
import Panel from '../components/Panel';
import Skeleton from '../components/Skeleton';
import QueryError, { StaleNotice } from '../components/QueryError';
import Segmented from '../components/Segmented';
import Switch from '../components/Switch';
import { ThemeSwitch } from '../components/layout/Sidebar';
import { useConfirm } from '../context/ConfirmContext';
import { useToast } from '../context/ToastContext';

const ROTATION = [
  { id: 'round-robin', label: 'Spread evenly' },
  { id: 'fill-first', label: 'One at a time' },
] as const;

function Setting({ title, desc, children }: { title: string; desc?: ReactNode; children: ReactNode }) {
  return (
    <div className="setting">
      <div className="setting-text">
        <div className="setting-title">{title}</div>
        {desc && <div className="setting-desc">{desc}</div>}
      </div>
      <div className="setting-ctl">{children}</div>
    </div>
  );
}

/** A panel of settings while its backend loads, or after it failed. */
function Unsettled({ id, title, what, query, rows }: { id: string; title: string; what: string; query: Parameters<typeof QueryError>[0]['query'] & { isLoading: boolean }; rows: number }) {
  return (
    <Panel id={id} title={title}>
      {query.isLoading ? <Skeleton shape="table" rows={rows} height={64} /> : <QueryError what={what} query={query} />}
    </Panel>
  );
}

/** One choice out of a few, with the current value among them even when it is another one. */
function Choice({ label, value, options, format, busy, onChange }: { label: string; value: number; options: number[]; format: (n: number) => string; busy: boolean; onChange: (n: number) => void }) {
  const all = [...new Set([...options, value])].sort((a, b) => a - b);
  return (
    <select className="inp" aria-label={label} value={value} aria-disabled={busy || undefined} onChange={(e) => !busy && onChange(Number(e.target.value))}>
      {all.map((n) => (
        <option key={n} value={n}>
          {format(n)}
        </option>
      ))}
    </select>
  );
}

type Field = 'request-retry' | 'logging-to-file' | 'request-log' | 'debug';

export default function SettingsTab() {
  const { toast } = useToast();
  const cfg = useManagementQuery<BackendConfig>('/config');
  const { busy, run } = useBusy();
  const write = useOptimisticWrite<BackendConfig>('/config');
  const c = cfg.data;

  async function save(path: string, value: unknown, apply: (d: BackendConfig) => BackendConfig, revert: (d: BackendConfig) => BackendConfig, note: string) {
    try {
      await run(path, () => write(apply, revert, () => apiClient.patch(path, { value })));
      toast(note, 'ok');
    } catch (err) {
      toast(failed("Couldn't save that setting", err), 'bad');
    }
  }
  const saveField = (field: Field, value: unknown, note: string) => {
    const before = c?.[field];
    return save(`/${field}`, value, (d) => ({ ...d, [field]: value }), (d) => ({ ...d, [field]: before }), note);
  };
  const toggle = (field: Field, label: string) => (
    <Switch checked={Boolean(c?.[field])} label={label} busy={busy.has(`/${field}`)} onChange={(on) => void saveField(field, on, `${label} ${on ? 'on' : 'off'}`)} />
  );

  const strategy = c?.routing?.strategy === 'fill-first' ? 'fill-first' : 'round-robin';
  const setStrategy = (s: string) => (d: BackendConfig) => ({ ...d, routing: { ...d.routing, strategy: s } });

  return (
    <section className="view" aria-labelledby="page-title">
      <PageHeader title="Settings" sub="Changes are saved at once and apply to every connected tool." />
      <StaleNotice what="settings" query={cfg} />

      <div className="settings-page">
        <SectionNav />
        <div className="settings-list">
          {c ? (
            <Panel id="routing-title" title="Routing" flush className="settings">
              <Setting
                title="When several accounts can answer"
                desc={strategy === 'round-robin' ? 'Requests are spread across every matching account, so they run down together.' : 'One account is used until it runs out, then the next one.'}
              >
                <Segmented
                  label="When several accounts can answer"
                  value={strategy}
                  options={ROTATION}
                  onChange={(s) => void save('/routing/strategy', s, setStrategy(s), setStrategy(strategy), 'Account rotation saved')}
                />
              </Setting>
              <Setting title="Retries" desc="How many times a failed request is tried again before your tool sees the error. 0 to 10.">
                <NumberField value={c['request-retry'] ?? 0} onSave={(n) => void saveField('request-retry', n, 'Retries saved')} />
              </Setting>
            </Panel>
          ) : (
            <Unsettled id="routing-title" title="Routing" what="settings" query={cfg} rows={2} />
          )}

          <AutoStart />
          <LimitsAndUsage />

          {c && (
            <Panel id="network-title" title="Network" flush className="settings">
              <Setting title="Outgoing proxy" desc="Sends provider traffic through an HTTP, HTTPS or SOCKS5 proxy. Leave it empty to connect directly.">
                <ProxyField value={c['proxy-url'] ?? ''} />
              </Setting>
            </Panel>
          )}

          <PrivacyAndLook />

          {c && (
            <Panel id="diag-title" title="Diagnostics" flush className="settings">
              <Setting title="File logging" desc="Keeps the proxy log on disk, so you can read it on the Logs page.">
                {toggle('logging-to-file', 'File logging')}
              </Setting>
              <Setting title="Request log" desc="Saves every request and reply, including your prompts. Turn it on only while you look into a problem.">
                {toggle('request-log', 'Request log')}
              </Setting>
              <Setting title="Debug output" desc="Adds detail to the proxy log, and prompts and replies to the logs of failed requests. Turn it on only while you look into a problem.">
                {toggle('debug', 'Debug output')}
              </Setting>
            </Panel>
          )}

          <About />
        </div>
      </div>
    </section>
  );
}

/* --------------------------------------------------------------- SECTIONS */

/** Links to the panels that are on the page now, with the one being read marked. */
function SectionNav() {
  const nav = useRef<HTMLElement>(null);
  const [sections, setSections] = useState<{ id: string; title: string }[]>([]);
  const [current, setCurrent] = useState('');
  useEffect(() => {
    const list = nav.current?.nextElementSibling;
    if (!list) return;
    const titles = () => [...list.querySelectorAll<HTMLElement>('.panel-title')];
    const read = () => setSections(titles().map((t) => ({ id: t.id, title: t.textContent ?? '' })));
    const mark = () => {
      const all = titles();
      const atEnd = window.innerHeight + window.scrollY >= document.documentElement.scrollHeight - 2;
      const passed = all.filter((t) => t.getBoundingClientRect().top < window.innerHeight * 0.3);
      setCurrent((atEnd && window.scrollY > 0 ? all[all.length - 1] : (passed[passed.length - 1] ?? all[0]))?.id ?? '');
    };
    const update = () => {
      read();
      mark();
    };
    update();
    // Panels come and go as their settings load.
    const watch = new MutationObserver(update);
    watch.observe(list, { childList: true });
    window.addEventListener('scroll', mark, { passive: true });
    return () => {
      watch.disconnect();
      window.removeEventListener('scroll', mark);
    };
  }, []);
  return (
    <nav className="settings-nav" aria-label="Settings sections" ref={nav}>
      {sections.map((s) => (
        <Link key={s.id} to={`/settings#${s.id}`} aria-current={s.id === current ? 'true' : undefined}>
          {s.title}
        </Link>
      ))}
    </nav>
  );
}

/* ----------------------------------------------------------- 5-HOUR LIMIT */

const waits = (n: number) => (n === 0 ? 'No wait' : `${n} minutes`);

/** Not on a Mac, where the app does this with a setting of its own. */
function AutoStart() {
  const { toast } = useToast();
  const { busy, run } = useBusy();
  const { data: s } = useConsoleSettings();
  const { data: client } = useClientInfo();
  const { accounts } = useAccounts();
  const write = useOptimisticWrite<ConsoleSettings>('/console-settings');
  const count = accounts.filter((a) => a.provider.key === 'codex').length;
  if (!s || s.auto_start_wait_minutes === undefined || !client || client.platform === 'darwin' || count === 0) return null;

  async function save(patch: Partial<ConsoleSettings>, note: string) {
    const key = Object.keys(patch)[0] as keyof ConsoleSettings;
    const before = { [key]: s![key] };
    try {
      await run(key, () => write((d) => ({ ...d, ...patch }), (d) => ({ ...d, ...before }), () => apiClient.patch('/console-settings', patch)));
      toast(note, 'ok');
    } catch (err) {
      toast(failed("Couldn't save that setting", err), 'bad');
    }
  }

  return (
    <Panel
      id="auto-start-title"
      title="5-hour limit of Codex"
      sub="The 5 hours start to count with your first request. Started early, they also reset early. Only Codex allows this: Claude refuses such a request, and Antigravity does not count it."
      flush
      className="settings"
    >
      <Setting title="Start again after a reset" desc={`Sends one very short request with ${count === 1 ? 'your account' : `each of your ${count} accounts`}. Accounts that are off or at a longer limit are left alone.`}>
        <Switch
          checked={Boolean(s.auto_start_codex)}
          label="Start again after a reset"
          busy={busy.has('auto_start_codex')}
          onChange={(on) => void save({ auto_start_codex: on }, on ? 'Codex limits start again by themselves' : 'Codex limits wait for your first request')}
        />
      </Setting>
      <Setting title="Wait after the reset" desc="How long after a reset the request is sent.">
        <Choice
          label="Wait after the reset"
          value={s.auto_start_wait_minutes}
          options={[0, 3, 10, 30, 60]}
          format={waits}
          busy={busy.has('auto_start_wait_minutes')}
          onChange={(n) => void save({ auto_start_wait_minutes: n }, 'Wait after the reset saved')}
        />
      </Setting>
    </Panel>
  );
}

/* -------------------------------------------------------- LIMITS AND USAGE */

const minutes = (n: number) => `${n} minutes`;
const keepFor = (n: number) => (n === 365 ? '1 year' : `${n} days`);

function LimitsAndUsage() {
  const qc = useQueryClient();
  const { toast } = useToast();
  const confirm = useConfirm();
  const { busy, run } = useBusy();
  const q = useConsoleSettings();
  const pricing = usePricing();
  const write = useOptimisticWrite<ConsoleSettings>('/console-settings');
  const s = q.data;

  // An earlier backend has none of these.
  if (s === null) return null;
  if (!s) return <Unsettled id="limits-title" title="Limits and usage" what="these settings" query={q} rows={5} />;

  async function save(patch: Partial<ConsoleSettings>, note: string) {
    const key = Object.keys(patch)[0] as keyof ConsoleSettings;
    const before = { [key]: s![key] };
    try {
      await run(key, () => write((d) => ({ ...d, ...patch }), (d) => ({ ...d, ...before }), () => apiClient.patch('/console-settings', patch)));
      toast(note, 'ok');
      if (key === 'prices_auto_update') void qc.invalidateQueries({ queryKey: ['mgmt', '/pricing'] });
      if (key.startsWith('usage')) void forgetUsage();
    } catch (err) {
      toast(failed("Couldn't save that setting", err), 'bad');
    }
  }
  const forgetUsage = () => qc.invalidateQueries({ predicate: (query) => String(query.queryKey[1]).startsWith('/usage') });

  async function keep(days: number) {
    // Shorter deletes at once, and nothing brings those days back.
    const ok =
      days >= s!.usage_keep_days ||
      (await confirm({ title: `Keep usage for ${keepFor(days)}?`, body: 'Recorded usage from before that is deleted now and cannot be brought back.', confirmLabel: 'Delete older usage', danger: true }));
    if (ok) await save({ usage_keep_days: days }, `Usage is kept for ${keepFor(days)}`);
  }

  async function removeUsage() {
    const ok = await confirm({
      title: 'Delete the usage history?',
      body: `All recorded requests, tokens and spend are deleted${s!.usage_bytes > 0 ? ` (${bytes(s!.usage_bytes)})` : ''}. This cannot be undone. The history of the Mac app is not touched.`,
      confirmLabel: 'Delete history',
      danger: true,
    });
    if (!ok) return;
    try {
      await run('delete', () => apiClient.del('/usage'));
      await Promise.all([forgetUsage(), q.refetch()]);
      toast('Usage history deleted', 'ok');
    } catch (err) {
      toast(failed("Couldn't delete the usage history", err), 'bad');
    }
  }

  async function updatePrices() {
    try {
      const next = await run('prices', () => apiClient.post<Pricing>('/pricing/refresh'));
      qc.setQueryData(['mgmt', '/pricing'], next);
      toast('Prices updated', 'ok');
    } catch (err) {
      toast(failed("Couldn't update the prices", err), 'bad');
    }
  }

  const p = pricing.data;
  return (
    <Panel id="limits-title" title="Limits and usage" flush className="settings">
      {q.isError && (
        <div className="rows-note">
          <StaleNotice what="these settings" query={q} />
        </div>
      )}
      <Setting title="Check limits every" desc="How often each provider is asked what is left. Claude is asked every 5 minutes at most.">
        <Choice
          label="Check limits every"
          value={s.limits_refresh_minutes}
          options={[2, 5, 10, 15, 30]}
          format={minutes}
          busy={busy.has('limits_refresh_minutes')}
          onChange={(n) => void save({ limits_refresh_minutes: n }, `Limits are checked every ${n} minutes`)}
        />
      </Setting>
      <Setting title="Check provider status every" desc="Whether Anthropic, OpenAI and the others report a problem with their service.">
        <Choice
          label="Check provider status every"
          value={s.status_refresh_minutes}
          options={[5, 10, 30, 60]}
          format={minutes}
          busy={busy.has('status_refresh_minutes')}
          onChange={(n) => void save({ status_refresh_minutes: n }, `Provider status is checked every ${n} minutes`)}
        />
      </Setting>
      <Setting title="Record usage" desc="Counts and token totals only. Prompts and replies are never saved.">
        <Switch checked={s.usage_recording} label="Record usage" busy={busy.has('usage_recording')} onChange={(on) => void save({ usage_recording: on }, on ? 'Usage is being recorded' : 'Usage is no longer recorded')} />
      </Setting>
      <Setting title="Keep usage for" desc="Older days are deleted.">
        <Choice label="Keep usage for" value={s.usage_keep_days} options={[90, 365, 400]} format={keepFor} busy={busy.has('usage_keep_days')} onChange={(n) => void keep(n)} />
      </Setting>
      <Setting title="Usage history" desc={s.usage_bytes > 0 ? `${bytes(s.usage_bytes)} on the computer that runs VibeRouter.` : 'Nothing is recorded yet.'}>
        <button className="btn btn-glass btn-sm setting-danger" disabled={s.usage_bytes === 0} aria-disabled={busy.has('delete') || undefined} onClick={() => !busy.has('delete') && void removeUsage()}>
          Delete usage history
        </button>
      </Setting>
      {p !== null && (
        <Setting
          title="Keep prices up to date"
          desc={
            !p ? (
              pricing.isError ? "The price list couldn't be loaded." : 'Reading the price list.'
            ) : (
              <>
                {priceSource(p)}. {plural(Object.keys(p.models).length, 'price')}
                {p.unpriced.length > 0 && `, ${num(p.unpriced.length)} of your models without one`}.{p.error && <span className="tone-warn"> {p.error}</span>}
              </>
            )
          }
        >
          <button className={`btn btn-glass btn-sm ${busy.has('prices') ? 'is-busy' : ''}`} aria-disabled={busy.has('prices') || undefined} onClick={() => !busy.has('prices') && void updatePrices()}>
            <Icon.Refresh />
            Update prices
          </button>
          <Switch
            checked={s.prices_auto_update}
            label="Keep prices up to date"
            busy={busy.has('prices_auto_update')}
            onChange={(on) => void save({ prices_auto_update: on }, on ? 'Prices are updated every day' : 'Prices stay as they are')}
          />
        </Setting>
      )}
    </Panel>
  );
}

/* -------------------------------------------------------- PRIVACY AND LOOK */

function PrivacyAndLook() {
  const [hidden, setHidden] = useHideEmail();
  return (
    <Panel id="look-title" title="Privacy and look" sub="For this browser only." flush className="settings">
      <Setting title="Hide email addresses" desc="Shows sa•••@e••• instead, for a shared screen or a screenshot.">
        <Switch checked={hidden} label="Hide email addresses" onChange={setHidden} />
      </Setting>
      <Setting title="Theme" desc="Auto follows your system setting.">
        <ThemeSwitch />
      </Setting>
    </Panel>
  );
}

/* ------------------------------------------------------------------ ABOUT */

const PLATFORM: Record<string, string> = { darwin: 'macOS', windows: 'Windows', linux: 'Linux' };

function About() {
  const { data: info } = useClientInfo();
  const { accounts, counts } = useAccounts();
  const { data: routing } = useRouting();
  const system = info ? (PLATFORM[info.platform] ?? info.platform) : '';
  // Counts only: this is meant to be pasted into a public report.
  const diagnostics = [
    `VibeRouter ${info?.version ?? 'unknown'}`,
    `System: ${system || 'unknown'}${info?.app ? `, app: ${info.app}` : ''}`,
    `Tools can connect: ${info?.client_port_ok === false ? 'no' : 'yes'}`,
    `Accounts: ${accounts.length} (ready ${counts.ready}, at a limit ${counts.limited}, needs sign-in ${counts.sign_in}, not working ${counts.failing}, off ${counts.off})`,
    `Models: ${routing?.models?.length ?? 0} (${(routing?.models ?? []).filter((m) => !m.disabled).length} on)`,
    `Browser: ${navigator.userAgent}`,
  ].join('\n');
  const rows = [
    { label: 'Version', value: info?.version },
    { label: 'Computer', value: info && [info.hostname, system].filter(Boolean).join(', ') },
    { label: 'Running since', value: info?.started_at && moment(info.started_at).replace(/^./, (x) => x.toUpperCase()), title: absolute(info?.started_at) },
  ].filter((r) => r.value);

  return (
    <Panel id="about-title" title="About" flush className="settings">
      {rows.length > 0 && (
        <dl className="about">
          {rows.map((r) => (
            <div key={r.label}>
              <dt>{r.label}</dt>
              <dd title={r.title}>{r.value}</dd>
            </div>
          ))}
        </dl>
      )}
      <div className="about-links">
        <a className="btn btn-glass btn-sm" href={RELEASES_URL} target="_blank" rel="noreferrer">
          <Icon.External />
          See releases
        </a>
        <a className="btn btn-glass btn-sm" href={HELP_URL} target="_blank" rel="noreferrer">
          <Icon.Help />
          Help
        </a>
        <a className="btn btn-glass btn-sm" href={ISSUES_URL} target="_blank" rel="noreferrer">
          <Icon.Alert />
          Report a problem
        </a>
        <CopyButton value={diagnostics} text="Copy diagnostics" label="Copy diagnostics" toastText="Copied. It has no names, keys or addresses." />
      </div>
    </Panel>
  );
}

/* ----------------------------------------------------------------- FIELDS */

function NumberField({ value, onSave }: { value: number; onSave: (n: number) => void }) {
  const [draft, setDraft] = useState(String(value));
  useEffect(() => setDraft(String(value)), [value]);
  const n = Number(draft);
  const valid = draft.trim() !== '' && Number.isInteger(n) && n >= 0 && n <= 10;
  return (
    <input
      className="inp narrow"
      type="number"
      min={0}
      max={10}
      inputMode="numeric"
      value={draft}
      aria-label="Retries"
      aria-invalid={!valid}
      onChange={(e) => setDraft(e.target.value)}
      onBlur={() => (valid ? n !== value && onSave(n) : setDraft(String(value)))}
      onKeyDown={(e) => e.key === 'Enter' && (e.target as HTMLInputElement).blur()}
    />
  );
}

function ProxyField({ value }: { value: string }) {
  const qc = useQueryClient();
  const { toast } = useToast();
  const [draft, setDraft] = useState(value);
  useEffect(() => setDraft(value), [value]);
  const dirty = draft.trim() !== value;
  const valid = !draft.trim() || /^(https?|socks5h?):\/\/\S+$/i.test(draft.trim());

  async function save() {
    try {
      // String setter takes {"value": ...}; DELETE clears it.
      if (draft.trim()) await apiClient.patch('/proxy-url', { value: draft.trim() });
      else await apiClient.del('/proxy-url');
      await qc.invalidateQueries({ queryKey: ['mgmt', '/config'] });
      toast(draft.trim() ? 'Outgoing proxy saved' : 'Outgoing proxy removed', 'ok');
    } catch (err) {
      toast(failed("Couldn't save the outgoing proxy", err), 'bad');
    }
  }

  return (
    <form
      className="input-row"
      onSubmit={(e) => {
        e.preventDefault();
        if (valid && dirty) void save();
      }}
    >
      <input className="inp mono" placeholder="http://127.0.0.1:7890" value={draft} aria-label="Outgoing proxy address" aria-invalid={!valid} onChange={(e) => setDraft(e.target.value)} spellCheck={false} />
      {dirty && (
        <button type="submit" className="btn btn-primary" disabled={!valid}>
          Save
        </button>
      )}
    </form>
  );
}
