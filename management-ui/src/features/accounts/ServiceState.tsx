/* ServiceState — whether the provider's own service works, from its status page
   or a probe. Quiet while it does. When it does not, a button opens what the
   provider says about it. Without a feed there is nothing to say. */
import { useRef, useState } from 'react';
import Popover from '../../components/Popover';
import { absolute, ago } from '../../lib/format';
import Icon from '../../lib/icons';
import type { ServiceStatus } from '../../lib/types';
import { useNow } from '../../lib/useNow';

const WORDS: Record<string, string> = {
  minor: 'having problems',
  major: 'partly down',
  critical: 'down',
  maintenance: 'under maintenance',
};
/** The service has a problem that the provider has announced, or that a probe has seen. */
export const isTroubled = (s: ServiceStatus | undefined): s is ServiceStatus => Boolean(s && WORDS[s.level]);
/** "Service is partly down" */
export function serviceText(s: ServiceStatus): string {
  if (s.method === 'probe') return isTroubled(s) ? 'Service cannot be reached' : 'Service can be reached';
  return `Service is ${WORDS[s.level] ?? 'working'}`;
}

export default function ServiceState({ service }: { service: ServiceStatus | undefined }) {
  const now = useNow();
  const [open, setOpen] = useState(false);
  const button = useRef<HTMLButtonElement>(null);
  if (!service || service.level === 'unknown') return null;
  if (!isTroubled(service)) return <span className="svc">{serviceText(service)}</span>;
  return (
    <>
      <button ref={button} type="button" className={`svc trouble ${service.level === 'critical' ? 'tone-bad' : 'tone-warn'}`} aria-haspopup="dialog" aria-expanded={open} onClick={() => setOpen((o) => !o)}>
        <Icon.Alert />
        {serviceText(service)}
      </button>
      <Popover open={open} onClose={() => setOpen(false)} anchor={button} label={`${service.name} status`} className="svc-box">
        <h3>{service.name}</h3>
        {service.summary && !service.incidents.some((i) => i.name === service.summary) && <p>{service.summary}</p>}
        {service.incidents.length > 0 && (
          <ul>
            {service.incidents.map((i) => (
              <li key={i.id}>
                {i.url ? (
                  <a className="link" href={i.url} target="_blank" rel="noopener noreferrer">
                    {i.name}
                  </a>
                ) : (
                  i.name
                )}
                <span title={absolute(i.updated_at)}>
                  {i.status}, {ago(i.updated_at, now)}
                </span>
              </li>
            ))}
          </ul>
        )}
        {service.page_url && (
          <a className="btn btn-glass btn-sm" href={service.page_url} target="_blank" rel="noopener noreferrer">
            <Icon.External />
            Open status page
          </a>
        )}
      </Popover>
    </>
  );
}
