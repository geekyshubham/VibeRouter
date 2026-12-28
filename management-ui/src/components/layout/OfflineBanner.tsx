/* OfflineBanner — shown when the backend stops answering. It keeps asking, and
   the first answer takes it away. */
import { useEffect } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import Icon from '../../lib/icons';
import Notice from '../Notice';

export default function OfflineBanner() {
  const qc = useQueryClient();
  useEffect(() => {
    const timer = setInterval(() => void qc.invalidateQueries(), 5000);
    return () => clearInterval(timer);
  }, [qc]);
  return (
    <Notice
      tone="warn"
      icon={Icon.WifiOff}
      role="alert"
      className="banner"
      action={
        <button className="btn btn-glass btn-sm" onClick={() => qc.invalidateQueries()}>
          Retry
        </button>
      }
    >
      The proxy is not running, so this page may be out of date and changes will not save. Start VibeRouter; the page reconnects by itself.
    </Notice>
  );
}
