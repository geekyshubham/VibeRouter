/* ============================================================================
   SettingsTab — backend configuration in plain-language groups:
     Routing       how accounts take turns, retries
     Network       outgoing HTTP(S) or SOCKS proxy
     Diagnostics   file logging, request log, debug
     Providers     OpenAI-compatible providers (read-only, from config.yaml)
     Appearance    theme
     About         version, help, releases
   Each control writes its own endpoint with {"value": …} and confirms inline.
   ========================================================================== */
import { useEffect, useState, type ReactNode } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { hasFailed, useManagementQuery } from '../lib/useManagementQuery';
import apiClient, { asArray, pluckArray } from '../lib/apiClient';
import type { BackendConfig, CompatProvider } from '../lib/types';
import { plural } from '../lib/format';
import { failed } from '../lib/errors';
import { HELP_URL, ISSUES_URL, RELEASES_URL } from '../lib/links';
import { providerMeta } from '../lib/providers';
import { useBusy } from '../lib/useBusy';
import { useClientInfo } from '../lib/useConsoleData';
import { useOptimisticWrite } from '../lib/useOptimisticWrite';
import Icon from '../lib/icons';
import PageHeader from '../components/PageHeader';
import SectionHeader from '../components/SectionHeader';
import EmptyState from '../components/EmptyState';
import LoadingBlock from '../components/LoadingBlock';
import QueryError, { StaleNotice } from '../components/QueryError';
import ProviderLogo from '../components/ProviderLogo';
import Segmented from '../components/Segmented';
import Switch from '../components/Switch';
import { ThemeSwitch } from '../components/layout/Sidebar';
import { useToast } from '../context/ToastContext';

const CFG = ['mgmt', '/config'];
const ROTATION = [
  { id: 'round-robin', label: 'Spread evenly' },
  { id: 'fill-first', label: 'One at a time' },
] as const;

function Setting({ title, desc, children }: { title: string; desc: string; children: ReactNode }) {
  return (
    <div className="setting">
      <div className="setting-text">
        <div className="setting-title">{title}</div>
        <div className="setting-desc">{desc}</div>
      </div>
      <div className="setting-ctl">{children}</div>
    </div>
  );
}

type Field = 'request-retry' | 'logging-to-file' | 'request-log' | 'debug';

export default function SettingsTab() {
  const { toast } = useToast();
  const cfg = useManagementQuery<BackendConfig>('/config');
  const compat = useManagementQuery<{ 'openai-compatibility': CompatProvider[] | null }>('/openai-compatibility');
  const providers = pluckArray<CompatProvider>(compat.data, 'openai-compatibility').filter((p) => p && p.name);
  const { data: client } = useClientInfo();
  const configPath = client?.platform === 'windows' ? '%USERPROFILE%\\.cli-proxy-api\\config.yaml' : '~/.cli-proxy-api/config.yaml';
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
      <PageHeader title="Settings" sub="How the proxy picks accounts, retries, and what it records. Changes apply at once." />
      <StaleNotice what="settings" query={cfg} />

      {cfg.isLoading ? (
        <LoadingBlock rows={6} height={64} />
      ) : hasFailed(cfg) || !c ? (
        <QueryError what="settings" query={cfg} />
      ) : (
        <>
          <section className="glass panel" aria-labelledby="routing-title">
            <SectionHeader id="routing-title" Glyph={Icon.Shuffle} title="Routing" />
            <Setting
              title="When several accounts can answer"
              desc={
                strategy === 'round-robin'
                  ? 'Requests are spread across every matching account, so they run down together.'
                  : 'One account is used until it runs out, then the next one.'
              }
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
          </section>

          <section className="glass panel" aria-labelledby="network-title">
            <SectionHeader id="network-title" Glyph={Icon.Globe} title="Network" />
            <Setting title="Outgoing proxy" desc="Sends provider traffic through an HTTP, HTTPS or SOCKS5 proxy. Leave it empty to connect directly.">
              <ProxyField value={c['proxy-url'] ?? ''} />
            </Setting>
          </section>

          <section className="glass panel" aria-labelledby="diag-title">
            <SectionHeader id="diag-title" Glyph={Icon.Activity} title="Diagnostics" />
            <Setting title="File logging" desc="Keeps the proxy log on disk, so you can read it on the Logs page.">
              {toggle('logging-to-file', 'File logging')}
            </Setting>
            <Setting title="Request log" desc="Saves every request and reply, including your prompts. Turn it on only while you look into a problem.">
              {toggle('request-log', 'Request log')}
            </Setting>
            <Setting title="Debug output" desc="Adds detail to the proxy log, and prompts and replies to the logs of failed requests. Turn it on only while you look into a problem.">
              {toggle('debug', 'Debug output')}
            </Setting>
          </section>
        </>
      )}

      <section className="glass panel" aria-labelledby="compat-title">
        <SectionHeader
          id="compat-title"
          Glyph={Icon.Server}
          title="OpenAI-compatible providers"
          sub={
            <>
              Set in <span className="mono">{configPath}</span>
            </>
          }
        />
        {compat.isLoading ? (
          <LoadingBlock rows={2} />
        ) : hasFailed(compat) ? (
          <QueryError what="providers" query={compat} />
        ) : providers.length === 0 ? (
          <EmptyState Glyph={Icon.Server} title="None configured">
            To use any other API that works like OpenAI's, add an <span className="mono">openai-compatibility</span> entry to that file.
          </EmptyState>
        ) : (
          <div className="list">
            {providers.map((p) => (
              <div className="list-row" key={p.name}>
                <div className="row-main">
                  <ProviderLogo provider={p.name} />
                  <div className="row-info">
                    <div className="row-title">
                      <span>{p['display-name'] || providerMeta(p.name).label}</span>
                    </div>
                    <div className="row-meta mono">{p['base-url']}</div>
                  </div>
                </div>
                <span className={`pill ${p.disabled ? '' : 'ok'}`}>{p.disabled ? 'Off' : plural(asArray(p.models).length, 'model')}</span>
              </div>
            ))}
          </div>
        )}
      </section>

      <section className="glass panel" aria-labelledby="look-title">
        <SectionHeader id="look-title" Glyph={Icon.Sun} title="Appearance" />
        <Setting title="Theme" desc="Auto follows your system setting.">
          <ThemeSwitch />
        </Setting>
      </section>

      <section className="glass panel" aria-labelledby="about-title">
        <SectionHeader id="about-title" Glyph={Icon.Info} title="About" sub={client?.version ? `VibeRouter ${client.version}` : 'VibeRouter'} />
        <div className="row">
          <a className="btn btn-glass btn-sm" href={HELP_URL} target="_blank" rel="noreferrer">
            <Icon.Help />
            Help
          </a>
          <a className="btn btn-glass btn-sm" href={RELEASES_URL} target="_blank" rel="noreferrer">
            <Icon.Download />
            Latest version
          </a>
          <a className="btn btn-glass btn-sm" href={ISSUES_URL} target="_blank" rel="noreferrer">
            <Icon.Alert />
            Report a problem
          </a>
        </div>
      </section>
    </section>
  );
}

function NumberField({ value, onSave }: { value: number; onSave: (n: number) => void }) {
  const [draft, setDraft] = useState(String(value));
  useEffect(() => setDraft(String(value)), [value]);
  const n = Number(draft);
  const valid = Number.isInteger(n) && n >= 0 && n <= 10;
  return (
    <input
      className="inp narrow mono"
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
      await qc.invalidateQueries({ queryKey: CFG });
      toast(draft.trim() ? 'Outgoing proxy saved' : 'Outgoing proxy removed', 'ok');
    } catch (err) {
      toast(failed("Couldn't save the outgoing proxy", err), 'bad');
    }
  }

  return (
    <form
      className="input-row"
      style={{ width: '100%' }}
      onSubmit={(e) => {
        e.preventDefault();
        if (valid && dirty) void save();
      }}
    >
      <input
        className="inp mono"
        placeholder="http://127.0.0.1:7890"
        value={draft}
        aria-label="Outgoing proxy address"
        aria-invalid={!valid}
        onChange={(e) => setDraft(e.target.value)}
        spellCheck={false}
      />
      {dirty && (
        <button type="submit" className="btn btn-primary" disabled={!valid}>
          Save
        </button>
      )}
    </form>
  );
}
