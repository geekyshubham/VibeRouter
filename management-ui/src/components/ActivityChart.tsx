/* ActivityChart — requests across all accounts in the recent 10-minute windows
   the backend reports, split into succeeded and failed. */
import { mergeBuckets } from '../lib/health';
import { num } from '../lib/format';
import type { AuthFile } from '../lib/types';
import ColumnChart from './ColumnChart';

export default function ActivityChart({ files }: { files: AuthFile[] }) {
  const buckets = mergeBuckets(files);
  if (buckets.length === 0) return null;

  const sum = buckets.reduce((a, b) => a + b.success + b.failed, 0);
  const failed = buckets.reduce((a, b) => a + b.failed, 0);
  const minutes = buckets.length * 10;

  return (
    <div className="activity">
      <div className="row" style={{ justifyContent: 'space-between' }}>
        <div>
          <div className="kpi-val" style={{ fontSize: 'var(--text-2xl)' }}>{num(sum)}</div>
          <div className="small">
            requests in the last {minutes >= 60 ? `${Math.floor(minutes / 60)}h${minutes % 60 ? ` ${minutes % 60}m` : ''}` : `${minutes} minutes`}
            {failed > 0 && ` · ${num(failed)} failed`}
          </div>
        </div>
        <div className="chart-legend" aria-hidden>
          <span>
            <i style={{ background: 'var(--chart-ok)' }} />
            Succeeded
          </span>
          <span>
            <i style={{ background: 'var(--chart-bad)' }} />
            Failed
          </span>
        </div>
      </div>
      <ColumnChart
        summary={`${num(sum)} requests over the last ${minutes} minutes, ${num(failed)} failed`}
        first={buckets[0].time.split('-')[0]}
        last={buckets[buckets.length - 1].time.split('-')[1]}
        columns={buckets.map((b, i) => ({
          key: String(i),
          title: b.time || `Window ${i + 1}`,
          parts: [
            { label: 'Succeeded', value: b.success, text: num(b.success), tone: 'ok' },
            { label: 'Failed', value: b.failed, text: num(b.failed), tone: 'bad' },
          ],
        }))}
      />
    </div>
  );
}
