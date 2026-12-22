/* OfflineBanner — shown when the backend stops answering. It keeps asking, and
   the first answer takes it away. */
import { useEffect } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import Icon from '../../lib/icons';

export default function OfflineBanner() {
  const qc = useQueryClient();
  useEffect(() => {
    const timer = setInterval(() => void qc.invalidateQueries(), 5000);
    return () => clearInterval(timer);
  }, [qc]);
  return (
    <div className="banner" role="alert">
      <Icon.WifiOff />
      <span>
        The proxy is not running, so this page may be out of date and changes will not save. Start VibeRouter; the page reconnects by itself.
      </span>
      <button className="btn btn-glass btn-sm" onClick={() => qc.invalidateQueries()}>
        <Icon.Refresh />
        Retry
      </button>
    </div>
  );
}
