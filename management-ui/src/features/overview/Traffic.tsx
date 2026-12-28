/* Traffic — requests by provider in the 10-minute windows of the last 3 hours. */
import Panel from '../../components/Panel';
import StackedColumns from '../../components/StackedColumns';
import { num, plural } from '../../lib/format';
import { trafficColumns } from '../../lib/health';
import type { AuthFile } from '../../lib/types';

export default function Traffic({ files, onMac }: { files: AuthFile[]; onMac: boolean }) {
  const { columns, requests, failed } = trafficColumns(files);
  const none = requests + failed === 0;
  return (
    <Panel
      id="traffic-title"
      title="Traffic, last 3 hours"
      actions={
        !none && (
          <span className="panel-figure">
            {plural(requests, 'request')}
            {failed > 0 && `, ${plural(failed, 'failed attempt')}`}
          </span>
        )
      }
      className="traffic"
    >
      <p className="panel-sub">Requests your tools send through VibeRouter.{onMac && ' Kiro in Claude Code and tools with their own login are not counted.'}</p>
      {none ? <p className="nothing">No requests in the last 3 hours.</p> : <StackedColumns label="Requests in the last 3 hours by provider" data={columns} format={num} height={176} whole />}
    </Panel>
  );
}
