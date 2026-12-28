/* ============================================================================
   RouteMap — VibeRouter as a line diagram: every provider is a line with its
   accounts as stops, and the lines join at the router. A line is as wide as its
   share of recent requests, and one with no ready account ends before the
   junction. On the right, what went through today and where tools connect.
   When a refresh shows new answers from a provider, a dot travels its line once.
   ========================================================================== */
import { Fragment, useEffect, useRef, useState, type CSSProperties } from 'react';
import { Link } from 'react-router-dom';
import CopyButton from '../../components/CopyButton';
import ProviderTile from '../../components/ProviderTile';
import Stop from '../../components/Stop';
import { absolute, num, plural, shiftDay, todayKey, tokens, until, usd } from '../../lib/format';
import { retryAt, STATE_LABEL, STATES } from '../../lib/health';
import Icon from '../../lib/icons';
import { accountsPath, addAccountPath } from '../../lib/links';
import { ADD_PROVIDERS, providerColor, providerMeta, type ProviderMeta } from '../../lib/providers';
import { hasReset, percent, toneOf } from '../../lib/quota';
import { closestToLimit, useClientInfo, useUsageSummary, useUsageToday, type Account } from '../../lib/useConsoleData';
import { hasFailed } from '../../lib/useManagementQuery';
import { useMediaQuery } from '../../lib/useMediaQuery';
import { useNow } from '../../lib/useNow';
import { recentTraffic } from '../accounts/AccountRow';
import { limitName } from '../accounts/words';

const MOST_ROWS = 8;
const MOST_STOPS = 10;
const ROW = 56;
/** The right side is about this tall, so few rows share its height. */
const RIGHT = 240;

interface Line {
  provider: ProviderMeta;
  accounts: Account[];
  ready: boolean;
  recent: number;
  today: number;
}

function linesOf(accounts: Account[], today: Map<string, number>): Line[] {
  const lines = new Map<string, Line>();
  for (const a of accounts) {
    const line = lines.get(a.provider.key) ?? { provider: a.provider, accounts: [], ready: false, recent: 0, today: today.get(a.provider.key) ?? 0 };
    line.accounts.push(a);
    line.ready ||= a.state === 'ready';
    line.recent += recentTraffic(a).answered;
    lines.set(a.provider.key, line);
  }
  const off = (l: Line) => Number(l.accounts.every((a) => a.state === 'off'));
  for (const l of lines.values()) l.accounts.sort((a, b) => STOP_ORDER.indexOf(a.state) - STOP_ORDER.indexOf(b.state));
  return [...lines.values()].sort((a, b) => off(a) - off(b) || b.today - a.today || b.recent - a.recent || a.provider.label.localeCompare(b.provider.label));
}
/** Good first, so every line reads the same way. */
const STOP_ORDER = ['ready', 'paused', 'limited', 'sign_in', 'failing', 'off'];

const PERIOD: Record<string, string> = { daily: 'today', weekly: 'this week', monthly: 'this month' };

/** The account of a line that is closest to a limit, in a few words. */
function limitText(accounts: Account[], reading: boolean, now: number): string {
  const on = accounts.filter((a) => a.state !== 'off');
  if (on.length === 0) return accounts.length === 1 || accounts[0].isKey ? 'Off' : 'All accounts off';
  const [limited, paused] = [on.filter((a) => a.state === 'limited'), on.filter((a) => a.state === 'paused')];
  const soonest = (times: (number | null)[]) => Math.min(...times.filter((t): t is number => t !== null && t > now));
  if (limited.length === on.length) {
    const next = soonest(limited.map((a) => (a.usedUp?.resets_at ? new Date(a.usedUp.resets_at).getTime() : null)));
    return Number.isFinite(next) ? `At a limit, resets ${until(next, now)}` : 'At a limit';
  }
  if (paused.length + limited.length === on.length) {
    const next = soonest(paused.map((a) => retryAt(a.file)));
    return Number.isFinite(next) ? `Paused, tried again ${until(next, now)}` : 'Paused';
  }
  if (limited.length) return `${plural(limited.length, on[0].isKey ? 'key' : 'account')} at a limit`;
  const w = closestToLimit(on)[0]?.headline;
  if (w) {
    if (hasReset(w, now)) return 'Reset since the last check';
    if (w.unit === 'credits' && w.total != null && w.used != null) return `${num(Math.max(0, Math.round(w.total - w.used)))} credits left`;
    if (w.unit === 'usd' && w.total != null && w.used != null) return `${usd(Math.max(0, w.total - w.used))} left`;
    const left = `${percent(100 - (w.used_percent ?? 0))} left`;
    return PERIOD[w.label.toLowerCase()] ? `${left} ${PERIOD[w.label.toLowerCase()]}` : `${left} on the ${limitName(w)}`;
  }
  if (reading || on.some((a) => a.quota?.state === 'checking')) return 'Reading limits';
  if (on.every((a) => a.state === 'sign_in')) return STATE_LABEL.sign_in;
  if (on.every((a) => a.state === 'failing')) return STATE_LABEL.failing;
  return 'No limit reported';
}

/** What the fullest account of a line has used. The words next to it say the same. */
function Left({ accounts, now }: { accounts: Account[]; now: number }) {
  const w = closestToLimit(accounts.filter((a) => a.state !== 'off'))[0]?.headline;
  if (w?.used_percent == null || hasReset(w, now)) return null;
  const used = Math.min(100, w.used_percent);
  return (
    <span className="meter-track" aria-hidden>
      <i data-tone={toneOf(used)} style={{ width: `${used}%` }} />
    </span>
  );
}

/** "3 ready, 1 at a limit" for a screen reader. */
const states = (accounts: Account[]) =>
  STATES.flatMap((s) => {
    const n = accounts.filter((a) => a.state === s).length;
    return n ? [`${n} ${STATE_LABEL[s].toLowerCase()}`] : [];
  }).join(', ');

interface Props {
  accounts: Account[];
  /** The limits are still being read for the first time. */
  reading: boolean;
  /** False on a backend that knows no limits. */
  limits: boolean;
}

export default function RouteMap({ accounts, reading, limits }: Props) {
  const now = useNow();
  const today = useUsageToday();
  const byProvider = new Map<string, number>();
  for (const p of today.data?.providers ?? []) {
    const { key } = providerMeta(p.provider);
    byProvider.set(key, (byProvider.get(key) ?? 0) + p.requests);
  }
  const all = linesOf(accounts, byProvider);
  const lines = all.slice(0, MOST_ROWS);
  const more = all.length - lines.length;
  const first = accounts.length === 0;
  const rows = first ? 5 : lines.length;
  const height = Math.max(ROW, Math.min(72, Math.ceil(RIGHT / rows)));

  return (
    <section className="glass map" aria-label="Where requests go" style={{ '--row': `${height}px` } as CSSProperties}>
      <ul className="map-lines">
        {first
          ? ADD_PROVIDERS.slice(0, rows).map((p) => (
              <li key={p.id}>
                <Link to={addAccountPath(p.id)} className="map-line invite">
                  <ProviderTile provider={p.id} size={32} />
                  <b>{p.label}</b>
                  <span className="map-limit">{p.line}</span>
                  <Icon.Plus />
                </Link>
              </li>
            ))
          : lines.map((l) => (
              <li key={l.provider.key}>
                <Link to={accountsPath({ provider: l.provider.key })} className="map-line">
                  <ProviderTile provider={l.provider.key} size={32} />
                  <b title={l.provider.label}>{l.provider.label}</b>
                  <span className="map-stops" aria-hidden>
                    {l.accounts.slice(0, MOST_STOPS).map((a) => (
                      <Stop key={a.file.name} state={a.state} provider={l.provider.key} size={10} decorative />
                    ))}
                    {l.accounts.length > MOST_STOPS && <span>+{l.accounts.length - MOST_STOPS}</span>}
                  </span>
                  <span className="sr-only">{states(l.accounts)}. </span>
                  {limits && (
                    <span className="map-limit">
                      <Left accounts={l.accounts} now={now} />
                      <span>{limitText(l.accounts, reading, now)}</span>
                    </span>
                  )}
                </Link>
              </li>
            ))}
        {more > 0 && (
          <li>
            <Link to="/accounts" className="map-line rest">
              {plural(more, 'more provider')}
            </Link>
          </li>
        )}
      </ul>
      <Tracks lines={lines} rows={rows} height={height} />
      <Exit today={today} />
    </section>
  );
}

/* --------------------------------------------------------------- TRACKS */

interface Dot {
  id: string;
  path: string;
  color: string;
  delay: number;
}

function Tracks({ lines, rows, height }: { lines: Line[]; rows: number; height: number }) {
  const c = (rows * height) / 2;
  const total = lines.reduce((n, l) => n + (l.ready ? l.recent : 0), 0);
  const y = (i: number) => (i + 0.5) * height;
  const joining = lines.map((l, i) => ({ l, i })).filter((x) => x.l.ready);
  const path = (i: number) => {
    const at = c + (joining.findIndex((x) => x.i === i) - (joining.length - 1) / 2) * 3;
    return `M0 ${y(i)}H36C76 ${y(i)} 72 ${at} 112 ${at}H132`;
  };
  const dots = useDots(lines, path);

  return (
    <svg className="map-tracks" width="200" height={rows * height} viewBox={`0 0 200 ${rows * height}`} fill="none" aria-hidden>
      {Array.from({ length: rows }, (_, i) =>
        lines[i]?.ready ? null : <path key={i} className="track-off" d={`M1 ${y(i)}H24`} stroke="var(--ctl)" strokeWidth="2" strokeDasharray="2 5" strokeLinecap="round" />,
      )}
      {joining.map(({ l, i }) => (
        <path key={l.provider.key} className="track" data-provider={l.provider.key} d={path(i)} stroke={providerColor(l.provider.key)} strokeWidth={(2 + 6 * Math.sqrt(total ? l.recent / total : 0)).toFixed(1)} />
      ))}
      <path d={`M140 ${c}H200`} stroke={joining.length ? 'var(--ink)' : 'var(--ctl)'} strokeWidth={joining.length ? 8 : 2} />
      <circle cx="140" cy={c} r="13" fill="var(--surface)" />
      <circle cx="140" cy={c} r="11" fill={joining.length ? 'var(--ink)' : 'var(--surface)'} stroke={joining.length ? undefined : 'var(--ctl)'} strokeWidth="2" />
      {dots.map((d) => (
        <circle key={d.id} className="track-dot" r="4" fill={d.color} stroke="var(--surface)" strokeWidth="2" style={{ offsetPath: `path("${d.path}")`, animationDelay: `${d.delay}ms` }} />
      ))}
    </svg>
  );
}

/** One dot for every provider that answered something since the last refresh. */
function useDots(lines: Line[], path: (i: number) => string): Dot[] {
  const still = useMediaQuery('(prefers-reduced-motion: reduce)');
  const [dots, setDots] = useState<Dot[]>([]);
  const seen = useRef(new Map<string, number>());
  const answered = lines.map((l) => [l.provider.key, l.accounts.reduce((n, a) => n + (a.file.success ?? 0), 0)] as const);
  const key = answered.map((x) => x.join(' ')).join();
  useEffect(() => {
    const before = seen.current;
    seen.current = new Map(answered);
    if (still || document.hidden) return;
    const fresh = answered.flatMap(([provider, n], i) => (before.has(provider) && n > before.get(provider)! && lines[i].ready ? [{ provider, i, n }] : []));
    if (fresh.length === 0) return;
    setDots(fresh.map(({ provider, i, n }, order) => ({ id: `${provider} ${n}`, path: path(i), color: providerColor(provider), delay: order * 90 })));
    const timer = setTimeout(() => setDots([]), 800 + fresh.length * 90);
    return () => clearTimeout(timer);
    // eslint-disable-next-line react-hooks/exhaustive-deps -- the totals decide
  }, [key, still]);
  return dots;
}

/* ----------------------------------------------------------------- EXIT */

/** What went through today, and the addresses for tools. */
function Exit({ today }: { today: ReturnType<typeof useUsageToday> }) {
  const client = useClientInfo();
  const { anthropic, openai } = client.endpoints;
  return (
    <div className="endpoint-card">
      {today.data !== null && <Today query={today} />}
      {today.data && <Week />}
      <div className={`addresses ${openai.length > 26 ? 'long' : ''}`} role="group" aria-label="Addresses for your tools">
        {hasFailed(client) ? (
          <p className="hint">The address for tools could not be loaded.</p>
        ) : (
          <>
            <Address name="Anthropic" url={anthropic} />
            <Address name="OpenAI" url={openai} />
          </>
        )}
      </div>
    </div>
  );
}

function Today({ query }: { query: ReturnType<typeof useUsageToday> }) {
  const { data } = query;
  if (!data) {
    return (
      <div className="map-today">
        <p className="map-caption">Today</p>
        {query.isError ? (
          <p>
            Today's usage could not be loaded.{' '}
            <button className="link" onClick={() => void query.refetch()}>
              Retry
            </button>
          </p>
        ) : (
          <p className="figure">
            <span className="sr-only">Loading</span>
            <span aria-hidden>—</span>
          </p>
        )}
      </div>
    );
  }
  const { cost_usd: cost, tokens: t, requests, failed } = data.totals;
  if (requests + failed === 0) {
    return (
      <div className="map-today">
        <p className="map-caption">Today</p>
        <p className="figure-none">{data.recording ? 'Nothing recorded today' : 'Usage is not being recorded'}</p>
      </div>
    );
  }
  const priced = cost > 0;
  return (
    <Link to="/usage" className="map-today" title={absolute(query.dataUpdatedAt)}>
      <span className="map-caption">{priced ? 'Today, at list prices' : 'Today'}</span>
      <span className="figure">{priced ? usd(cost) : `${tokens(t.total)} tokens`}</span>
      <span className="map-caption">
        {priced ? `${tokens(t.total)} tokens in ${plural(requests, 'request')}` : plural(requests, 'request')}
        {failed > 0 && `, ${plural(failed, 'failed attempt')}`}
      </span>
    </Link>
  );
}

/** The last seven days as small columns, today last. Its numbers are on the Usage page. */
function Week() {
  const day = todayKey();
  const { data } = useUsageSummary({ from: shiftDay(day, -6), to: day });
  if (!data || data.bucket !== 'day') return null;
  const priced = data.totals.cost_usd > 0;
  const byDay = new Map(data.buckets.map((b) => [b.start, b.providers.reduce((n, p) => n + (priced ? p.cost_usd : p.total_tokens), 0)]));
  const amounts = Array.from({ length: 7 }, (_, i) => byDay.get(shiftDay(day, i - 6)) ?? 0);
  const most = Math.max(...amounts);
  if (most === 0) return null;
  return (
    <Link to="/usage" className="week">
      <span className="week-bars" aria-hidden>
        {amounts.map((n, i) => (
          <i key={i} style={{ height: n ? `${Math.max(8, (n / most) * 100)}%` : 2 }} />
        ))}
      </span>
      <span className="map-caption">
        <b>{priced ? usd(data.totals.cost_usd) : `${tokens(data.totals.tokens.total)} tokens`}</b> in the last 7 days
      </span>
    </Link>
  );
}

/** Never cut off: long addresses go under their names, and break after a dot or a slash. */
function Address({ name, url }: { name: string; url: string }) {
  return (
    <div className="address">
      <span>{name}</span>
      <code>
        {url
          ? url.split(/(?<=[./])(?=[^./])/).map((part, i) => (
              <Fragment key={i}>
                {i > 0 && <wbr />}
                {part}
              </Fragment>
            ))
          : '—'}
      </code>
      {url && <CopyButton value={url} label={`Copy ${name} address`} toastText="Address copied" />}
    </div>
  );
}
