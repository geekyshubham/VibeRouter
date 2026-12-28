/* The component gallery: every shared piece of the console with made-up data,
   and the shortest way to use it. Read it next to src/components. */
import { useState } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import '../../src/styles/app.css';
import { ThemeProvider } from '../../src/lib/theme';
import { OnlineProvider } from '../../src/context/OnlineContext';
import { ToastProvider, useToast } from '../../src/context/ToastContext';
import { ConfirmProvider, useConfirm } from '../../src/context/ConfirmContext';
import Icon, { type IconType } from '../../src/lib/icons';
import { num, tokens, usd } from '../../src/lib/format';
import { STATE_LABEL, STATES } from '../../src/lib/health';
import { providerMeta } from '../../src/lib/providers';
import type { ForecastPool, QuotaWindow } from '../../src/lib/types';
import CopyButton from '../../src/components/CopyButton';
import DataTable from '../../src/components/DataTable';
import EmptyState from '../../src/components/EmptyState';
import Filters from '../../src/components/Filters';
import ForecastChart from '../../src/components/ForecastChart';
import Menu from '../../src/components/Menu';
import Meter, { LimitMeter } from '../../src/components/Meter';
import Notice from '../../src/components/Notice';
import PageHeader from '../../src/components/PageHeader';
import Panel from '../../src/components/Panel';
import ProviderTile from '../../src/components/ProviderTile';
import Segmented from '../../src/components/Segmented';
import Sheet from '../../src/components/Sheet';
import Skeleton from '../../src/components/Skeleton';
import Sparkline from '../../src/components/Sparkline';
import StackedColumns from '../../src/components/StackedColumns';
import Stop from '../../src/components/Stop';
import Switch from '../../src/components/Switch';
import TooltipLayer from '../../src/components/Tooltip';

const HOUR = 3600_000;
const inTime = (ms: number) => new Date(Date.now() + ms).toISOString();
const PROVIDERS = ['claude', 'codex', 'kiro', 'antigravity', 'gemini-cli', 'cursor', 'copilot', 'xai', 'qwen', 'zai', 'openrouter', 'opencode-go', 'kimi', 'vertex'];

const DAYS = ['Dec 22', '23', '24', '25', '26', '27', 'Today'].map((tick, i) => {
  const v = [48, 62, 20, 0, 77, 95, 83][i];
  return {
    key: tick,
    title: tick === 'Today' ? 'Today' : `Dec ${22 + i}`,
    tick,
    values: { claude: v * 0.44, codex: v * 0.2, kiro: v * 0.12, antigravity: v * 0.09, 'gemini-cli': v * 0.06, xai: v * 0.05, qwen: v * 0.02 },
    failed: i === 1 || i === 5 ? i : 0,
  };
});

const window5h: QuotaWindow = {
  id: 'five_hour', label: '5-hour', unit: 'percent', used_percent: 91.2, used: null, total: null, period_minutes: 300, resets_at: inTime(72 * 60_000), runs_out_at: inTime(35 * 60_000), optional: false, note: '',
};
const credits: QuotaWindow = { ...window5h, id: 'credits', label: 'Credits', unit: 'credits', used_percent: 38.8, used: 3880, total: 10_000, resets_at: inTime(9 * 24 * HOUR), runs_out_at: null };

const pool: ForecastPool = {
  title: 'Weekly',
  left_percent: 46,
  next_reset: { at: inTime(30 * HOUR), left_after: 70 },
  pace_percent_per_hour: 1.4,
  empty_at: inTime((46 / 1.4) * HOUR),
  history: Array.from({ length: 25 }, (_, i) => [inTime((i - 24) * 2 * HOUR), 46 + (24 - i) * 2 * 0.95 + Math.sin(i) * 1.5] as [string, number]),
  projection: [
    [inTime(0), 46],
    [inTime((46 / 1.4) * HOUR), 0],
    [inTime(48 * HOUR), 0],
  ],
};

interface Row {
  model: string;
  provider: string;
  requests: number;
  input: number;
  spend: number | null;
}
const ROWS: Row[] = [
  { model: 'claude-opus-5-6', provider: 'claude', requests: 96, input: 1_200_000, spend: 8.94 },
  { model: 'claude-sonnet-5-6', provider: 'claude', requests: 41, input: 620_000, spend: 2.51 },
  { model: 'gpt-6-sol', provider: 'codex', requests: 17, input: 240_000, spend: 1.08 },
  { model: 'gemini-3.8-flash-high', provider: 'gemini-cli', requests: 12, input: 190_000, spend: 0.12 },
  { model: 'grok-4-6', provider: 'xai', requests: 6, input: 88_000, spend: null },
];

function Gallery() {
  const { toast } = useToast();
  const confirm = useConfirm();
  const [sheet, setSheet] = useState(false);
  const [on, setOn] = useState(true);
  const [state, setState] = useState<string>('all');
  const [unit, setUnit] = useState('spend');
  return (
    <section className="view" aria-labelledby="page-title">
      <PageHeader
        title="Components"
        sub="Every shared piece of the console, with made-up data."
        actions={
          <>
            <button className="btn btn-glass" onClick={() => toast('Billing turned off', 'ok', { action: { label: 'Undo', run: () => undefined } })}>
              <Icon.Message />
              Show a toast
            </button>
            <button className="btn btn-primary" onClick={() => setSheet(true)}>
              <Icon.Plus />
              Open the sheet
            </button>
          </>
        }
      />

      <div className="toolbar">
        <label className="search">
          <Icon.Search />
          <input className="inp" placeholder="Search accounts" aria-label="Search accounts" />
        </label>
        <Filters
          label="Filter by state"
          value={state}
          onChange={setState}
          options={[{ id: 'all', label: 'All', count: 19 }, ...STATES.map((id, i) => ({ id: id as string, label: STATE_LABEL[id], count: [1, 1, 1, 16, 1][i] }))]}
        />
        <span className="grow" />
        <Segmented label="Unit" value={unit} onChange={setUnit} options={['Spend', 'Tokens', 'Requests'].map((label) => ({ id: label.toLowerCase(), label }))} />
      </div>

      <Panel id="tiles-title" title="Providers" sub="20 in tables, 24 in rows, 32 in headers.">
        {([20, 24, 32] as const).map((size) => (
          <div className="row" key={size} style={{ gap: 14, marginTop: 10 }}>
            {PROVIDERS.map((p) => (
              <span className="row small" key={p}>
                <ProviderTile provider={p} size={size} />
                {size === 24 && providerMeta(p).label}
              </span>
            ))}
          </div>
        ))}
        <div className="row" style={{ gap: 20, marginTop: 20 }}>
          {STATES.map((s) => (
            <span className="row small" key={s}>
              <Stop state={s} provider="claude" decorative />
              <Stop state={s} provider="codex" size={10} decorative />
              {STATE_LABEL[s]}
            </span>
          ))}
        </div>
        <div className="row" style={{ gap: 14, marginTop: 20 }}>
          {(Object.entries(Icon) as [string, IconType][]).map(([name, Glyph]) => (
            <span key={name} data-tip={name}>
              <Glyph />
            </span>
          ))}
        </div>
      </Panel>

      <div className="ov-grid">
        <Panel id="spend-title" title="Spend per day">
          <StackedColumns
            label="Spend per day by provider"
            first="Day"
            data={DAYS}
            format={usd}
            height={200}
            actions={<Segmented label="Show" value={unit} onChange={setUnit} options={['Spend', 'Tokens'].map((label) => ({ id: label.toLowerCase(), label }))} />}
          />
        </Panel>
        <Panel id="meters-title" title="Closest to a limit" actions={<Switch checked={on} onChange={setOn} label="Use Claude" />}>
          <div className="stack" style={{ gap: 20 }}>
            <LimitMeter window={window5h} />
            <Meter label="Weekly" used={34} note="Resets Fri 2:14 AM" />
            <Meter label="Weekly" used={100} note="Resets Fri 2:14 AM" />
            <LimitMeter window={credits} />
            <Meter label="Monthly" used={null} note="Reset since the last check" />
          </div>
        </Panel>
      </div>

      <Panel
        id="table-title"
        title="Where it went"
        flush
        actions={
          <Menu
            label="More for this table"
            items={[
              { label: 'Rename', icon: Icon.Pencil, onSelect: () => toast('Rename') },
              { label: 'Renew sign-in now', icon: Icon.Refresh, disabled: true, reason: 'Another program renews this sign-in.', onSelect: () => undefined },
              { label: 'Copy file name', icon: Icon.Copy, onSelect: () => toast('Copied', 'ok') },
              { label: 'Remove', icon: Icon.Trash, danger: true, onSelect: () => void confirm({ title: 'Remove Billing?', body: 'This deletes the saved sign-in from disk.', confirmLabel: 'Remove account', danger: true }) },
            ]}
          />
        }
      >
        <DataTable
          label="Usage by model"
          rows={ROWS}
          rowKey={(r) => r.model}
          defaultSort={{ id: 'spend', desc: true }}
          limit={4}
          detail={(r) => (r.spend === null ? 'This model has no list price, so its tokens are not in the total.' : null)}
          columns={[
            {
              id: 'model',
              head: 'Model',
              phone: 'main',
              value: (r) => r.model,
              cell: (r) => (
                <span className="cell-name">
                  <ProviderTile provider={r.provider} size={20} />
                  <span className="mono">{r.model}</span>
                </span>
              ),
            },
            { id: 'requests', head: 'Requests', align: 'right', value: (r) => r.requests, cell: (r) => num(r.requests), phoneLabel: 'Requests' },
            { id: 'input', head: 'New input', align: 'right', value: (r) => r.input, cell: (r) => tokens(r.input), phoneLabel: 'Input' },
            { id: 'spend', head: 'Spend', align: 'right', phone: 'figure', value: (r) => r.spend, cell: (r) => (r.spend === null ? 'No price' : usd(r.spend)) },
          ]}
        />
      </Panel>

      <div className="ov-grid">
        <Panel id="forecast-title" title="Claude" sub="4 accounts together">
          <ForecastChart provider="claude" label="Claude, weekly limits, percent left" pool={pool} />
        </Panel>
        <Panel id="notices-title" title="Notices">
          <div className="stack" style={{ gap: 12 }}>
            <Notice>These overlap, so they are never added together.</Notice>
            <Notice tone="warn" action={<button className="btn btn-glass btn-sm">Turn on</button>}>
              Usage is not being recorded.
            </Notice>
            <Notice tone="bad" action={<button className="btn btn-glass btn-sm">Retry</button>}>
              Couldn't load accounts. The accounts folder could not be read.
            </Notice>
            <div className="row">
              <button className="btn btn-primary btn-sm">Open</button>
              <CopyButton value="https://example.com" label="Copy sign-in link" text="Copy link" />
              <button className="btn btn-ghost btn-sm">Cancel</button>
              <button className="btn btn-danger btn-sm">Remove</button>
              <button className="btn btn-glass btn-sm" disabled>
                Off
              </button>
              <CopyButton value="https://example.com" label="Copy the address" />
              <Switch checked={!on} onChange={(v) => setOn(!v)} label="Use Codex" />
              <Switch checked disabled onChange={() => undefined} label="Use Kiro" />
            </div>
            <Sparkline values={[4, 8, 0, 6, 9, { time: '', success: 1, failed: 4 }, 12, 3, 5, 7, 7, 2]} />
          </div>
        </Panel>
      </div>

      <div className="ov-grid">
        <Panel label="Loading">
          <Skeleton />
        </Panel>
        <Panel label="Empty">
          <EmptyState Glyph={Icon.Users} title="No accounts yet" action={<button className="btn btn-primary">Add account</button>}>
            Sign in with a plan you already pay for. Your tools then use it through one address.
          </EmptyState>
        </Panel>
      </div>

      <Sheet
        open={sheet}
        onRequestClose={() => setSheet(false)}
        title="Add a Codex account"
        tile={<ProviderTile provider="codex" size={32} />}
        footer={
          <>
            <button className="btn btn-glass" onClick={() => setSheet(false)}>
              Cancel
            </button>
            <button className="btn btn-primary" onClick={() => setSheet(false)}>
              Done
            </button>
          </>
        }
      >
        <Segmented label="How to sign in" value={unit === 'spend' ? 'code' : 'link'} onChange={(v) => setUnit(v === 'code' ? 'spend' : 'tokens')} options={[{ id: 'code', label: 'Enter a code' }, { id: 'link', label: 'Sign-in link' }]} />
        <div className="field">
          <label htmlFor="g-name">Name</label>
          <input id="g-name" className="inp" placeholder="Billing" />
        </div>
        <Notice>Use any browser on any device. Sign in with the account you want to add.</Notice>
        <Menu label="More for Codex" items={[{ label: 'Rename', onSelect: () => undefined }, { label: 'Remove', danger: true, onSelect: () => void confirm({ title: 'Remove Codex?', danger: true, confirmLabel: 'Remove' }) }]}>
          More
        </Menu>
      </Sheet>
    </section>
  );
}

createRoot(document.getElementById('root')!).render(
  <ThemeProvider>
    <QueryClientProvider client={new QueryClient()}>
      <OnlineProvider>
        <ToastProvider>
          <ConfirmProvider>
            <MemoryRouter>
              <main className="main" id="main" tabIndex={-1}>
                <Gallery />
              </main>
              <TooltipLayer />
            </MemoryRouter>
          </ConfirmProvider>
        </ToastProvider>
      </OnlineProvider>
    </QueryClientProvider>
  </ThemeProvider>,
);
