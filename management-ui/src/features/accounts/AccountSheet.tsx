/* ============================================================================
   AccountSheet — everything about one account (/accounts?account=<file name>):
   its switch, what is wrong, every limit, its traffic, the models it serves and
   where it comes from. Renaming happens in the title.
   ========================================================================== */
import { useEffect, useRef, useState, type ReactNode } from 'react';
import { Link } from 'react-router-dom';
import CopyButton from '../../components/CopyButton';
import { LimitMeter } from '../../components/Meter';
import Notice from '../../components/Notice';
import ProviderTile from '../../components/ProviderTile';
import Sheet from '../../components/Sheet';
import Sparkline from '../../components/Sparkline';
import Stop from '../../components/Stop';
import Switch from '../../components/Switch';
import { useToast } from '../../context/ToastContext';
import { pluckArray } from '../../lib/apiClient';
import { failed as sayFailed } from '../../lib/errors';
import { absolute, ago, moment, num, plural, shiftDay, todayKey, tokens, usd } from '../../lib/format';
import { requestBuckets, STATE_LABEL } from '../../lib/health';
import Icon from '../../lib/icons';
import { modelPath, PROVIDER_KEYS_PATH } from '../../lib/links';
import { privateText } from '../../lib/privacy';
import type { AuthFile, QuotaWindow } from '../../lib/types';
import { NAME_LIMIT, type AccountActions } from '../../lib/useAccountActions';
import { useCheckLimits, useClientInfo, useUsageSummary, type Account } from '../../lib/useConsoleData';
import { useOptionalQuery } from '../../lib/useManagementQuery';
import { useNow } from '../../lib/useNow';
import { accountReason, hasNumbers, noLimitsText, signInAgainPath } from './words';

interface Props {
  /** undefined while the sheet is closed. */
  account: Account | undefined;
  actions: AccountActions;
  renaming: boolean;
  setRenaming: (on: boolean) => void;
  onClose: () => void;
}

export default function AccountSheet({ account: a, actions, renaming, setRenaming, onClose }: Props) {
  const pencil = useRef<HTMLButtonElement>(null);
  if (!a) return <Sheet open={false} onRequestClose={onClose} title="" children={null} />;
  const { file } = a;
  const endRename = () => {
    setRenaming(false);
    requestAnimationFrame(() => pencil.current?.focus());
  };
  return (
    <Sheet
      open
      onRequestClose={onClose}
      tile={<ProviderTile provider={a.provider.key} size={32} />}
      title={
        renaming ? (
          <RenameField
            file={file}
            onCancel={endRename}
            onSave={async (next) => {
              if (await actions.rename(file, next)) endRename();
            }}
          />
        ) : (
          <span title={a.name}>{a.isKey ? `${a.provider.label}, ${a.name}` : a.name}</span>
        )
      }
      actions={
        !renaming &&
        !a.isKey && (
          <button ref={pencil} className="icon-btn" aria-label={`Rename ${a.name}`} data-tip="Rename" onClick={() => setRenaming(true)}>
            <Icon.Pencil />
          </button>
        )
      }
      footer={
        a.isKey ? (
          <Link className="btn btn-glass" to={PROVIDER_KEYS_PATH}>
            <Icon.Key />
            Manage keys
          </Link>
        ) : (
        <>
          {file.can_refresh && a.state !== 'sign_in' ? (
            <button className={`btn btn-glass ${actions.busy.has(file.name) ? 'is-busy' : ''}`} aria-disabled={actions.busy.has(file.name) || undefined} onClick={() => !actions.busy.has(file.name) && void actions.renew(file)}>
              <Icon.Refresh />
              Renew sign-in now
            </button>
          ) : (
            a.state !== 'sign_in' && signInAgainPath(a) && (
              <Link className="btn btn-glass" to={signInAgainPath(a)!}>
                Sign in again
              </Link>
            )
          )}
          <span className="grow" />
          <button className="btn btn-ghost tone-bad" onClick={async () => (await actions.remove(file)) && onClose()}>
            <Icon.Trash />
            Remove
          </button>
        </>
        )
      }
    >
      <Status account={a} actions={actions} />
      <Limits account={a} />
      {(!a.isKey || a.counted) && <Traffic account={a} />}
      {!a.isKey && <Models key={file.name} file={file} />}
      <Details account={a} />
    </Sheet>
  );
}

function RenameField({ file, onSave, onCancel }: { file: AuthFile; onSave: (next: string) => Promise<void>; onCancel: () => void }) {
  const [value, setValue] = useState(file.nickname ?? '');
  const field = useRef<HTMLInputElement>(null);
  useEffect(() => {
    // After the sheet has taken focus for its title.
    const frame = requestAnimationFrame(() => field.current?.select());
    return () => cancelAnimationFrame(frame);
  }, []);
  return (
    <form
      className="rename"
      onSubmit={(e) => {
        e.preventDefault();
        void onSave(value);
      }}
    >
      <input
        ref={field}
        className="inp"
        aria-label="Name"
        value={value}
        maxLength={NAME_LIMIT}
        placeholder={privateText(file.email || file.label || file.name.replace(/\.json$/i, ''))}
        autoComplete="off"
        onChange={(e) => setValue(e.target.value)}
        onKeyDown={(e) => {
          if (e.key !== 'Escape') return;
          // Leaves the field, not the sheet.
          e.preventDefault();
          onCancel();
        }}
      />
      <button className="btn btn-primary">Save</button>
    </form>
  );
}

function Status({ account: a, actions }: { account: Account; actions: AccountActions }) {
  const now = useNow();
  const { toast } = useToast();
  const { check, busy } = useCheckLimits();
  const reason = accountReason(a, now);
  const signIn = a.state === 'sign_in' ? signInAgainPath(a) : undefined;
  return (
    <div className="stack sheet-status">
      <div className="acct-state">
        <Stop state={a.state} provider={a.provider.key} decorative />
        <p>
          <b>{STATE_LABEL[a.state]}</b>
          <span>{[...new Set([a.provider.label, a.plan?.label])].filter(Boolean).join(', ')}</span>
        </p>
        {!a.isKey && <Switch checked={!a.file.disabled} onChange={(on) => void actions.setDisabled(a.file, !on)} label={`Use ${a.name}`} busy={actions.busy.has(a.file.name)} disabled={a.providerOff} />}
      </div>
      {a.providerOff && <Notice>{a.provider.label} is off, so none of its {a.isKey ? 'keys' : 'accounts'} are used.</Notice>}
      {reason && (
        <Notice
          tone={reason.tone}
          action={
            signIn ? (
              <Link className="btn btn-glass btn-sm" to={signIn} aria-label={`Sign in again to ${a.name}`}>
                Sign in again
              </Link>
            ) : (
              a.quota?.state === 'stale' && (
                <button className="btn btn-glass btn-sm" aria-disabled={busy || undefined} onClick={() => !busy && check(a.quota?.auth_index).catch((err) => toast(sayFailed("Couldn't check the limits", err), 'bad'))}>
                  Check now
                </button>
              )
            )
          }
        >
          {reason.text}
          {a.quota?.state === 'stale' && a.quota.message && ` ${a.quota.message}`}
        </Notice>
      )}
    </div>
  );
}

/** A block with a small title. */
function Part({ title, aside, children }: { title: string; aside?: ReactNode; children: ReactNode }) {
  return (
    <section className="part" aria-label={title}>
      <header>
        <h3>{title}</h3>
        {aside && <span>{aside}</span>}
      </header>
      {children}
    </section>
  );
}

const Meters = ({ windows }: { windows: QuotaWindow[] }) => (
  <div className="part-meters">
    {windows.map((w) => (
      <LimitMeter key={w.id} window={w} />
    ))}
  </div>
);

function Limits({ account: a }: { account: Account }) {
  const now = useNow();
  const client = useClientInfo();
  const { quota } = a;
  if (!quota) return null;
  const groups = (quota.groups ?? []).filter((g) => g.windows?.length || g.message);
  const saved = quota.saved_resets;
  return (
    <Part title="Limits" aside={quota.checked_at && a.state !== 'off' && <span title={absolute(quota.checked_at)}>Checked {ago(quota.checked_at, now)}</span>}>
      {!hasNumbers(a) && <p className="hint">{noLimitsText(a)}</p>}
      {hasNumbers(a) && (
        <>
          {quota.windows?.length > 0 && <Meters windows={quota.windows} />}
          {groups.map((g) => (
            <div className="part-group" key={g.id}>
              <h4>{g.title}</h4>
              {g.subtitle && <p className="hint">{g.subtitle}</p>}
              {g.message && <p className="hint">{g.message}</p>}
              {g.windows?.length > 0 && <Meters windows={g.windows} />}
            </div>
          ))}
          {quota.state === 'ok' && quota.message && <p className="hint">{quota.message}</p>}
        </>
      )}
      {saved && saved.available > 0 && (
        <p className="hint">
          {plural(saved.available, 'saved reset')}.{' '}
          {saved.use_url ? (
            <>
              Use {saved.available === 1 ? 'it' : 'one'}
              {saved.next_expires_at && ` before ${moment(saved.next_expires_at, now)}`} on{' '}
              <a className="link" href={saved.use_url} target="_blank" rel="noopener noreferrer">
                {new URL(saved.use_url).hostname}
              </a>
              .
            </>
          ) : client.data?.app === 'mac' ? (
            `Use ${saved.available === 1 ? 'it' : 'one'}${saved.next_expires_at ? ` before ${moment(saved.next_expires_at, now)}` : ''} in the Mac app.`
          ) : (
            saved.next_expires_at && `${saved.available === 1 ? 'It' : 'The first one'} expires ${moment(saved.next_expires_at, now)}.`
          )}
        </p>
      )}
    </Part>
  );
}

function Traffic({ account: a }: { account: Account }) {
  const to = todayKey();
  const usage = useUsageSummary({ from: shiftDay(to, -6), to });
  const buckets = requestBuckets(a.file.recent_requests);
  const recent = buckets.reduce((n, b) => n + b.success + b.failed, 0);
  const row = usage.data?.accounts?.find((r) => r.account === a.file.name);
  const figures: [string, string][] = [
    ['Answered since start', num(a.file.success)],
    ['Failed attempts since start', num(a.file.failed)],
  ];
  if (usage.data && !a.isKey) {
    figures.push(
      ['Spend, last 7 days', row ? (row.cost_usd === 0 && row.unpriced_tokens > 0 ? 'No price' : usd(row.cost_usd)) : 'Nothing recorded'],
      ['Tokens, last 7 days', row ? (row.credits > 0 && row.tokens.total === 0 ? `${num(Math.round(row.credits))} credits` : tokens(row.tokens.total)) : 'Nothing recorded'],
    );
  }
  return (
    <Part title="Traffic" aside={recent ? `${plural(recent, 'request')} in the last 3 hours` : 'No requests in the last 3 hours'}>
      {recent > 0 && <Sparkline values={buckets} className="wide" />}
      <dl className="part-figures">
        {figures.map(([label, value]) => (
          <div key={label}>
            <dt>{label}</dt>
            <dd>{value}</dd>
          </div>
        ))}
      </dl>
    </Part>
  );
}

const FEW = 12;
function Models({ file }: { file: AuthFile }) {
  const q = useOptionalQuery<{ models: { id: string }[] | null }>(`/auth-files/models?name=${encodeURIComponent(file.name)}`);
  const [all, setAll] = useState(false);
  const ids = pluckArray<{ id: string }>(q.data, 'models').map((m) => m.id);
  if (q.data === undefined && !q.isError) return <Part title="Models">{<p className="hint">Reading the models</p>}</Part>;
  if (!q.data) return null;
  return (
    <Part title="Models" aside={ids.length > 0 && `${num(ids.length)} served`}>
      {ids.length === 0 ? (
        <p className="hint">This account serves no models right now.</p>
      ) : (
        <ul className="part-models">
          {(all ? ids : ids.slice(0, FEW)).map((id) => (
            <li key={id}>
              <Link to={modelPath(id)} title={id}>
                {id}
              </Link>
            </li>
          ))}
        </ul>
      )}
      {ids.length > FEW && (
        <button className="btn btn-ghost btn-sm part-more" onClick={() => setAll((v) => !v)}>
          {all ? 'Show fewer' : `Show all ${num(ids.length)}`}
        </button>
      )}
    </Part>
  );
}

function Details({ account: a }: { account: Account }) {
  // The backend also sends when it last renewed the sign-in.
  const file: AuthFile & { last_refresh?: string } = a.file;
  const day = (iso: string | undefined) => (iso ? <span title={absolute(iso)}>{ago(iso)}</span> : null);
  const rows: [string, ReactNode][] = [
    ['Provider', a.provider.label],
    ['Plan', a.plan?.label],
    ['Email', file.email && privateText(file.email)],
    ['Added', file.created_at && <span title={absolute(file.created_at)}>{new Date(file.created_at).toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric' })}</span>],
    ['Sign-in renewed', day(file.last_refresh || file.modtime)],
    ['Key', a.maskedKey && <span className="mono">{a.maskedKey}</span>],
    [
      'File',
      !a.isKey && <span className="part-file" key="file">
        <span className="mono">{privateText(file.name)}</span>
        <CopyButton value={file.name} label="Copy file name" toastText="File name copied" />
      </span>,
    ],
  ];
  return (
    <Part title="Details">
      <dl className="part-details">
        {rows
          .filter(([, value]) => value)
          .map(([label, value]) => (
            <div key={label}>
              <dt>{label}</dt>
              <dd>{value}</dd>
            </div>
          ))}
      </dl>
      {file.status_message && (
        <details className="disclosure">
          <summary>
            <Icon.ChevronRight />
            Show technical detail
          </summary>
          <pre className="code">{privateText(file.status_message)}</pre>
        </details>
      )}
    </Part>
  );
}
