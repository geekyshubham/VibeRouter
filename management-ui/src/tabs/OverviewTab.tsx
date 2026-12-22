/* ============================================================================
   OverviewTab — the home screen, arranged by what an operator asks first:
     1. Is it working, and where do I point my tools?   (hero + endpoints)
     2. What's the headline?                           (KPI tiles → deep links)
     3. What's left to set up?                         (setup checklist, hides when done)
     4. Is traffic flowing?                            (recent request activity)
     5. What did it cost?                              (usage by day)
   ========================================================================== */
import { Link, useNavigate } from 'react-router-dom';
import { useQueryClient } from '@tanstack/react-query';
import { useUsageDaily } from '../lib/useUsageDaily';
import { useAccessKeys, useAuthFiles, useClientInfo, useRouting } from '../lib/useConsoleData';
import { hasFailed } from '../lib/useManagementQuery';
import { accountState } from '../lib/health';
import { num, plural, todayKey, tokens, usd } from '../lib/format';
import { useOnline } from '../context/OnlineContext';
import { useUsageDay } from '../context/UsageDayContext';
import Icon from '../lib/icons';
import SectionHeader from '../components/SectionHeader';
import LoadingBlock from '../components/LoadingBlock';
import CopyButton from '../components/CopyButton';
import QueryError, { StaleNotice } from '../components/QueryError';
import ActivityChart from '../components/ActivityChart';
import UsageByDatePanel from '../components/UsageByDatePanel';

function EndpointRow({ name, url, failed }: { name: string; url: string; failed: boolean }) {
  return (
    <div className="endpoint-row">
      <span className="lbl">{name}</span>
      <code title={url}>{url || (failed ? 'could not be loaded' : '…')}</code>
      {url && <CopyButton value={url} label={`Copy ${name} base URL`} toastText="Base URL copied" />}
    </div>
  );
}

function Kpi({
  to,
  Glyph,
  label,
  value,
  sub,
  tone,
  onClick,
}: {
  to: string;
  Glyph: typeof Icon.Users;
  label: string;
  value: string;
  sub: string;
  tone?: 'ok' | 'warn';
  onClick?: () => void;
}) {
  return (
    <Link to={to} className="kpi glass" onClick={onClick}>
      <div className="kpi-lbl">
        <Glyph />
        <span>{label}</span>
        <Icon.ArrowRight className="go" />
      </div>
      <div className="kpi-val">{value}</div>
      <div className={`kpi-sub ${tone ?? ''}`}>
        {tone === 'warn' && <Icon.Alert />}
        {tone === 'ok' && <Icon.Check />}
        <span>{sub}</span>
      </div>
    </Link>
  );
}

export default function OverviewTab() {
  const qc = useQueryClient();
  const navigate = useNavigate();
  const { online } = useOnline();
  const { resetToToday } = useUsageDay();
  const auth = useAuthFiles();
  const { files } = auth;
  const routing = useRouting();
  const access = useAccessKeys();
  const today = useUsageDaily(todayKey());
  const client = useClientInfo();
  const ep = client.endpoints;

  const active = files.filter((f) => accountState(f) === 'active');
  const issues = files.filter((f) => accountState(f) === 'issue');
  const models = (routing.data?.models ?? []).filter((m) => !m.disabled);
  const providers = new Set(models.flatMap((m) => m.providers ?? []).filter(Boolean));

  const steps = [
    { done: files.length > 0, title: 'Sign in to a provider', desc: 'Add the plans you pay for, such as Claude, Codex or Antigravity.', to: '/accounts?add=1' },
    {
      done: models.length > 0,
      title: 'Check which models are served',
      desc: models.length ? `${plural(models.length, 'model')} available` : 'Models appear once an account is signed in.',
      to: '/models',
    },
  ];
  const known = auth.data !== undefined && routing.data !== undefined;
  const setupDone = !known || steps.every((s) => s.done);

  // Tools use their own address, so the console can work while they cannot connect.
  const portDown = client.data?.client_port_ok === false;
  const healthy = online && known && !portDown && issues.length === 0;
  const [state, headline] = !online
    ? ['Not running', 'The proxy is not answering']
    : portDown
      ? ['Tools cannot connect', `Nothing answers at ${ep.anthropic}`]
      : !known
        ? auth.isError || routing.isError
          ? ['Status unknown', 'Accounts and models could not be loaded']
          : ['Checking', 'Loading accounts and models…']
        : issues.length
          ? ['Running with issues', `${plural(issues.length, 'account')} need${issues.length === 1 ? 's' : ''} attention`]
          : files.length === 0
            ? ['Running', 'Add an account to start']
            : ['Everything works', `${plural(models.length, 'model')} from ${plural(providers.size, 'provider')}`];

  return (
    <section className="view" aria-labelledby="page-title">
      <h1 id="page-title" className="sr-only">
        Overview
      </h1>

      <div className="hero glass">
        <div>
          <div className={`hero-state ${healthy ? '' : 'warn'}`}>
            <span className={`dot ${healthy ? 'ok live' : 'warn'}`} aria-hidden />
            {state}
          </div>
          <h2 className="hero-title">{headline}</h2>
          <p className="hero-sub">
            {portDown
              ? 'Restart VibeRouter. If this stays, another program is using the port that your tools connect to.'
              : 'Point your coding tools at the address shown here. VibeRouter picks a signed-in account for every request.'}
          </p>
          <div className="hero-actions">
            <button className="btn btn-primary" onClick={() => navigate('/tools')}>
              <Icon.Plug />
              Set up a tool
            </button>
            <button className="btn btn-glass" onClick={() => navigate('/playground')}>
              <Icon.Send />
              Send a test request
            </button>
            {issues.length > 0 ? (
              <button className="btn btn-glass" onClick={() => navigate('/accounts?state=issue')}>
                <Icon.Alert />
                Review accounts
              </button>
            ) : (
              <button className="btn btn-glass" onClick={() => void qc.invalidateQueries()}>
                <Icon.Refresh />
                Refresh
              </button>
            )}
          </div>
        </div>

        <div className="endpoint-card" role="group" aria-label="Addresses for your tools">
          <div className="label">Point your tools here</div>
          <EndpointRow name="Anthropic" url={ep.anthropic} failed={hasFailed(client)} />
          <EndpointRow name="OpenAI" url={ep.openai} failed={hasFailed(client)} />
          <div className="endpoint-row">
            <span className="lbl">API key</span>
            <code>{!access.loaded ? '…' : access.required ? 'an access key' : 'any value works'}</code>
            <Link to="/keys" className="icon-btn" aria-label="Manage access keys" title="Manage access keys">
              <Icon.ChevronRight />
            </Link>
          </div>
        </div>
      </div>

      <StaleNotice what="accounts" query={auth} />
      <StaleNotice what="models" query={routing} />
      {hasFailed(auth) && <QueryError what="accounts" query={auth} />}
      {hasFailed(routing) && <QueryError what="models" query={routing} />}

      {auth.isLoading || routing.isLoading ? (
        <div className="grid g-kpi">
          {[0, 1, 2, 3].map((i) => (
            <div key={i} className="skel" style={{ height: 124, borderRadius: 'var(--r-card)' }} />
          ))}
        </div>
      ) : (
        <div className="grid g-kpi">
          <Kpi
            to="/accounts"
            Glyph={Icon.Users}
            label="Accounts"
            value={auth.data ? num(files.length) : '—'}
            sub={!auth.data ? 'Not loaded' : issues.length ? `${num(issues.length)} need attention` : files.length ? `${num(active.length)} active` : 'None signed in'}
            tone={issues.length ? 'warn' : active.length ? 'ok' : undefined}
          />
          <Kpi
            to="/models"
            Glyph={Icon.Boxes}
            label="Models served"
            value={routing.data ? num(models.length) : '—'}
            sub={routing.data ? plural(providers.size, 'provider') : 'Not loaded'}
          />
          <Kpi
            to="/overview#usage-title"
            onClick={resetToToday}
            Glyph={Icon.Activity}
            label="Estimated spend today"
            value={today.data ? usd(today.data.totalCostUSD) : '—'}
            sub={hasFailed(today) ? 'Usage history unavailable' : today.data ? `${tokens(today.data.totalTokens)} tokens${today.data.totalEstimatedTokens ? ` + ${tokens(today.data.totalEstimatedTokens)} estimated` : ''}` : 'Loading…'}
          />
          <Kpi
            to="/keys"
            Glyph={Icon.Shield}
            label="Access"
            value={!access.loaded ? '—' : access.required ? 'Key required' : 'Open'}
            sub={!access.loaded ? 'Not loaded' : access.keys.length ? plural(access.keys.length, 'access key') : access.required ? 'Tools VibeRouter set up have one' : 'Tools on this computer need no key'}
            tone={access.required ? 'ok' : undefined}
          />
        </div>
      )}

      <div className={`grid ${setupDone ? '' : 'g-2'}`}>
        <section className="glass panel" aria-labelledby="activity-title">
          <SectionHeader
            id="activity-title"
            Glyph={Icon.Zap}
            title="Recent traffic"
            sub="Since VibeRouter started · without Kiro in Claude Code and tools that use their own login"
            actions={
              <Link to="/accounts" className="btn btn-ghost btn-sm">
                By account
                <Icon.ArrowRight />
              </Link>
            }
          />
          {auth.isLoading ? (
            <LoadingBlock rows={1} height={150} />
          ) : files.length ? (
            <ActivityChart files={files} />
          ) : (
            <p className="small">Traffic shows up here once an account is signed in.</p>
          )}
        </section>

        {!setupDone && (
          <section className="glass panel" aria-labelledby="setup-title">
            <SectionHeader
              id="setup-title"
              Glyph={Icon.Wand}
              title="Get set up"
              sub={`${steps.filter((s) => s.done).length} of ${steps.length} done`}
            />
            <div className="checklist">
              {steps.map((s) => (
                <Link key={s.title} to={s.to} className={`check-item ${s.done ? 'done' : 'todo'}`}>
                  <span className="check-mark" aria-hidden>
                    {s.done ? <Icon.Check /> : <Icon.ArrowRight />}
                  </span>
                  <span className="check-text">
                    <span className="check-title">
                      {s.title}
                      <span className="sr-only">{s.done ? ' (done)' : ' (to do)'}</span>
                    </span>
                    <span className="check-desc" style={{ display: 'block' }}>
                      {s.desc}
                    </span>
                  </span>
                  <Icon.ChevronRight />
                </Link>
              ))}
            </div>
          </section>
        )}
      </div>

      <UsageByDatePanel />
    </section>
  );
}
