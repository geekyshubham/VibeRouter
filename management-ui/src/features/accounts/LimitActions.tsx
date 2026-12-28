/* ============================================================================
   LimitActions — what can be done about an account's limits: start the 5-hour
   limit before it is needed, and use a saved reset. Both act at the provider in
   the owner's name, so the backend decides when they are possible and says what
   came of them. A reset is asked about first, because it can be used only once.
   Endpoints: POST /quota/start · POST /quota/use-reset
   ========================================================================== */
import type { ReactNode } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { useConfirm } from '../../context/ConfirmContext';
import { useToast } from '../../context/ToastContext';
import apiClient from '../../lib/apiClient';
import { reason } from '../../lib/errors';
import { absolute, ago, moment, plural } from '../../lib/format';
import { percent } from '../../lib/quota';
import type { AccountQuota } from '../../lib/types';
import { useBusy } from '../../lib/useBusy';
import type { Account } from '../../lib/useConsoleData';
import { useNow } from '../../lib/useNow';
import { limitName } from './words';

export default function LimitActions({ account: a }: { account: Account }) {
  const now = useNow();
  const qc = useQueryClient();
  const confirm = useConfirm();
  const { toast } = useToast();
  const { busy, run } = useBusy();
  const { quota } = a;
  if (!quota) return null;
  const { start, saved_resets: saved } = quota;

  async function act(what: 'start' | 'use-reset') {
    try {
      const { message } = await run(what, () => apiClient.post<{ message: string }>(`/quota/${what}`, { auth_index: quota!.auth_index }));
      toast(message, 'ok');
    } catch (err) {
      toast(reason(err), 'bad');
    } finally {
      // Either way the backend knows more now, and it is already checking the limits again.
      void qc.invalidateQueries({ queryKey: ['mgmt', '/quota'] });
    }
  }

  async function reset(count: number) {
    const used = a.headline?.used_percent;
    const ok = await confirm({
      title: 'Use a saved reset?',
      body: (
        <>
          {a.headline && used != null && `The ${limitName(a.headline)} of ${a.name} is ${percent(used)} used. `}
          {saved!.usable_now === false
            ? 'Claude only accepts this reset once you reach a limit. If it says no, the reset stays saved.'
            : `This uses ${count === 1 ? 'your only saved reset' : `1 of ${count} saved resets`} and cannot be undone.`}
        </>
      ),
      confirmLabel: 'Use reset',
    });
    if (ok) await act('use-reset');
  }

  const canStart = start?.can_start === true;
  const startText = start && startWords(start, now);
  return (
    <div className="limit-actions">
      {start && (canStart || startText) && (
        <Action
          text={startText || 'The 5-hour limit starts to count with the first request. Start it now, and it resets sooner.'}
          title={absolute(start.last?.at)}
          button={canStart && 'Start the 5-hour limit'}
          busy={busy.has('start')}
          onClick={() => void act('start')}
        />
      )}
      {saved && saved.available > 0 && (
        <Action
          text={
            <>
              {plural(saved.available, 'saved reset')}.{saved.next_expires_at && ` ${saved.available === 1 ? 'It' : 'The first one'} expires ${moment(saved.next_expires_at, now)}.`}
              {saved.usable_now === false && ' Claude accepts it once you reach a limit.'}
            </>
          }
          button={saved.usable_now !== undefined && 'Use a saved reset'}
          busy={busy.has('use-reset')}
          onClick={() => void reset(saved.available)}
        />
      )}
    </div>
  );
}

function Action({ text, title, button, busy, onClick }: { text: ReactNode; title?: string; button: string | false; busy: boolean; onClick: () => void }) {
  return (
    <div className="limit-action">
      <p className="hint" title={title}>
        {text}
      </p>
      {button && (
        <button className={`btn btn-glass btn-sm ${busy ? 'is-busy' : ''}`} aria-disabled={busy || undefined} onClick={() => !busy && onClick()}>
          {button}
        </button>
      )}
    </div>
  );
}

/** What happened to the 5-hour limit last, and when it starts by itself. '' when there is neither. */
function startWords({ can_start, auto_at, last }: NonNullable<AccountQuota['start']>, now: number): string {
  const parts: string[] = [];
  if (last && !last.ok) parts.push(`Not started ${ago(last.at, now)}. ${last.message}`);
  else if (last && !can_start) parts.push(`Started ${last.auto ? 'by itself ' : ''}${ago(last.at, now)}.`);
  if (auto_at) {
    const soon = new Date(auto_at).getTime() - now < 60_000;
    parts.push(soon ? 'The 5-hour limit starts by itself in a moment.' : `The 5-hour limit starts again by itself about ${moment(auto_at, now)}.`);
  }
  return parts.join(' ');
}
