/* ============================================================================
   AccountRow — one account as a stop on its provider's line: name and plan, how
   much of its limits is used, its recent requests, and its switch. The name
   opens the account sheet; so does a click anywhere that is not a control.
   ========================================================================== */
import { Link } from 'react-router-dom';
import Menu, { type MenuItem } from '../../components/Menu';
import { LimitMeter } from '../../components/Meter';
import Stop from '../../components/Stop';
import Switch from '../../components/Switch';
import { num, plural } from '../../lib/format';
import { requestBuckets, STATE_LABEL } from '../../lib/health';
import Icon from '../../lib/icons';
import { PROVIDER_KEYS_PATH } from '../../lib/links';
import { allWindows, rowWindows } from '../../lib/quota';
import type { AccountActions } from '../../lib/useAccountActions';
import { useCopy } from '../../lib/useCopy';
import type { Account } from '../../lib/useConsoleData';
import { useNow } from '../../lib/useNow';
import MiddleName from './MiddleName';
import { accountReason, hasNumbers, noLimitsText, signInAgainPath } from './words';

interface Props {
  account: Account;
  actions: AccountActions;
  /** False on a backend that knows no limits, or when they could not be loaded. */
  limits: boolean;
  phone: boolean;
  onOpen: () => void;
  onRename: () => void;
  onSignIn: (path: string) => void;
}

export default function AccountRow({ account: a, actions, limits, phone, onOpen, onRename, onSignIn }: Props) {
  const now = useNow();
  const { file, name, state } = a;
  const reason = accountReason(a, now);
  const busy = actions.busy.has(file.name);
  const isOff = state === 'off';
  // Keys are told apart by their last characters; a plan with the provider's own name says nothing.
  const about = a.isKey ? [a.plan?.label === a.provider.label ? '' : a.plan?.label, a.maskedKey].filter(Boolean).join(', ') : a.plan?.label;

  return (
    <li
      className={`acct-row ${state}`}
      onClick={(e) => {
        // A convenience for the mouse; the keyboard has the name.
        if (!(e.target as Element).closest('button, a') && !window.getSelection()?.toString()) onOpen();
      }}
    >
      <span className="acct-stop">
        <Stop state={state} provider={a.provider.key} ring />
      </span>
      <div className="acct-who">
        <button type="button" className="acct-name" onClick={onOpen} aria-label={a.isKey ? `${a.provider.label}, ${name}` : undefined}>
          <MiddleName>{name}</MiddleName>
        </button>
        {(about || reason || isOff) && (
          <p className="acct-line">
            {about ? `${about}${reason ? '. ' : ''}` : isOff ? STATE_LABEL.off : ''}
            {reason && <span className={`tone-${reason.tone}`}>{reason.text}</span>}
          </p>
        )}
      </div>
      <Limits account={a} limits={limits} phone={phone} />
      {a.isKey && !a.counted ? <span className="acct-reqs" /> : <Requests account={a} />}
      {a.isKey ? (
        // A key has no switch of its own: the provider has one, and keys are added and removed on their page.
        <Link className="icon-btn" to={PROVIDER_KEYS_PATH} aria-label={`Manage ${a.provider.label}, ${name}`} data-tip="Manage keys">
          <Icon.Key />
        </Link>
      ) : (
        <>
          <AccountMenu account={a} actions={actions} onRename={onRename} onSignIn={onSignIn} />
          <Switch checked={!file.disabled} onChange={(on) => void actions.setDisabled(file, !on)} label={`Use ${name}`} busy={busy} disabled={a.providerOff} />
        </>
      )}
    </li>
  );
}

function Limits({ account: a, limits, phone }: Pick<Props, 'account' | 'limits' | 'phone'>) {
  const signIn = a.state === 'sign_in' ? signInAgainPath(a) : undefined;
  const button = signIn && (
    <Link className="btn btn-glass btn-sm" to={signIn} aria-label={`Sign in again to ${a.name}`}>
      Sign in again
    </Link>
  );
  const elsewhere = a.state === 'sign_in' && !signIn && <p className="acct-none">The console cannot sign in to {a.provider.label}. Do it where you added the account.</p>;
  if (!limits) return button || elsewhere ? <div className="acct-limits wide">{button || elsewhere}</div> : null;
  if (!hasNumbers(a)) return <div className="acct-limits wide">{button || elsewhere || <p className="acct-none">{noLimitsText(a)}</p>}</div>;

  const { short, long, more } = rowWindows(a.quota);
  const all = allWindows(a.quota).length;
  // On a phone, and beside a button, only the one that matters most.
  const list = phone || button ? [a.headline ?? short ?? long].filter((w) => w !== undefined) : [short, long].filter((w) => w !== undefined);
  const rest = phone || button ? all - list.length : more;
  return (
    <>
      {list.map((w, i) => (
        <div key={w.id} className={`acct-limits ${rest > 0 && i === list.length - 1 ? 'has-more' : ''}`}>
          <LimitMeter window={w} />
          {rest > 0 && i === list.length - 1 && <span className="acct-more">{phone ? plural(rest, 'more limit') : `and ${rest} more`}</span>}
        </div>
      ))}
      {button && <div className="acct-limits">{button}</div>}
      {!phone && !button && list.length === 1 && <div />}
    </>
  );
}

/** The recent windows of one account, added up. */
export function recentTraffic(a: Account) {
  return requestBuckets(a.file.recent_requests).reduce((sum, b) => ({ answered: sum.answered + b.success, failed: sum.failed + b.failed }), { answered: 0, failed: 0 });
}

function Requests({ account }: { account: Account }) {
  const { answered, failed } = recentTraffic(account);
  return (
    <div className="acct-reqs" title={`Last 3 hours: ${plural(answered, 'request')}${failed ? `, ${plural(failed, 'failed attempt')}` : ''}`}>
      <span>
        {num(answered)}
        <span className="sr-only"> requests in the last 3 hours</span>
      </span>
      {failed > 0 ? <span className="acct-failed">{num(failed)} failed</span> : <span aria-hidden>{answered === 1 ? 'request' : 'requests'}</span>}
    </div>
  );
}

/** Renew when VibeRouter can do it alone, else sign in again. Both also in the sheet. */
function AccountMenu({ account: a, actions, onRename, onSignIn }: Pick<Props, 'account' | 'actions' | 'onRename' | 'onSignIn'>) {
  const copy = useCopy();
  const { file, name } = a;
  const signIn = signInAgainPath(a);
  const items: (MenuItem | false | undefined)[] = [
    { label: 'Rename', icon: Icon.Pencil, onSelect: onRename },
    file.can_refresh && a.state !== 'sign_in'
      ? { label: 'Renew sign-in now', icon: Icon.Refresh, onSelect: () => void actions.renew(file) }
      : signIn !== undefined && { label: 'Sign in again', icon: Icon.Key, onSelect: () => onSignIn(signIn) },
    { label: 'Copy file name', icon: Icon.Copy, onSelect: () => void copy(file.name, 'File name copied') },
    file.disabled
      ? { label: 'Turn on', icon: Icon.Check, onSelect: () => void actions.setDisabled(file, false) }
      : { label: 'Turn off', icon: Icon.X, onSelect: () => void actions.setDisabled(file, true) },
    { label: 'Remove', icon: Icon.Trash, danger: true, onSelect: () => void actions.remove(file) },
  ];
  return <Menu label={`More for ${name}`} items={items.filter((i): i is MenuItem => Boolean(i))} disabled={actions.busy.has(file.name)} />;
}
