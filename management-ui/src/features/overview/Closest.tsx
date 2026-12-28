/* Closest — the accounts with the least left, most used first. */
import { Link } from 'react-router-dom';
import Panel from '../../components/Panel';
import ProviderTile from '../../components/ProviderTile';
import { absolute } from '../../lib/format';
import { accountPath } from '../../lib/links';
import { hasReset, toneOf, usedText, windowNote, windowTime } from '../../lib/quota';
import { closestToLimit, type Account } from '../../lib/useConsoleData';
import { useNow } from '../../lib/useNow';

export default function Closest({ accounts, reading }: { accounts: Account[]; reading: boolean }) {
  const now = useNow();
  // A limit that has reset since is no longer close to anything.
  const list = closestToLimit(accounts)
    .filter((a) => !hasReset(a.headline, now))
    .slice(0, 5);
  return (
    <Panel id="closest-title" title="Closest to a limit">
      {list.length === 0 ? (
        <p className="nothing">{reading ? 'Reading limits' : 'No account reports its limits yet.'}</p>
      ) : (
        <ul className="closest">
          {list.map((a) => {
            const w = a.headline;
            const used = Math.min(100, w.used_percent ?? 0);
            const note = windowNote(w, now);
            return (
              <li key={a.file.name}>
                <Link to={accountPath(a.file.name)}>
                  <ProviderTile provider={a.provider.key} size={20} />
                  <b title={a.name}>{a.isKey ? `${a.provider.label}, ${a.name}` : a.name}</b>
                  <span className="closest-used">{usedText(w)}</span>
                  <span className="meter-track" aria-hidden>
                    <i data-tone={toneOf(used)} style={{ width: `${used}%` }} />
                  </span>
                  <span className="closest-note" title={absolute(windowTime(w))}>
                    {w.label}
                    {note && `, ${note[0].toLowerCase()}${note.slice(1)}`}
                  </span>
                </Link>
              </li>
            );
          })}
        </ul>
      )}
    </Panel>
  );
}
