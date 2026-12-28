/* ============================================================================
   FailedRequests — the error logs the proxy saves for requests that failed
   (GET /request-error-logs). Each row says when, what kind, which model and in
   plain words why; the last two are read from the file itself, so a very large
   file waits until it is opened. The full log can be shown or downloaded.
   ========================================================================== */
import { useMemo, useState } from 'react';
import { Link } from 'react-router-dom';
import { hasFailed, useManagementQuery } from '../lib/useManagementQuery';
import { pluckArray } from '../lib/apiClient';
import { explainFailure } from '../lib/errors';
import { absolute, bytes, num, timeAgo } from '../lib/format';
import { download } from '../lib/usage';
import type { BackendConfig, ErrorLogFile } from '../lib/types';
import Icon from '../lib/icons';
import EmptyState from './EmptyState';
import Panel from './Panel';
import Skeleton from './Skeleton';
import QueryError, { StaleNotice } from './QueryError';

const PAGE = 25;
/** The shown part of a full log. The download always has everything. */
const MAX_TEXT = 200_000;

const KINDS: [RegExp, string][] = [
  [/^v1-chat-completions/, 'Chat'],
  [/^v1-messages-count/, 'Token count'],
  [/^v1-messages/, 'Messages'],
  [/^v1-responses/, 'Responses'],
  [/^v1beta-models/, 'Gemini'],
];

/** The API a file is about, from its name: error-v1-messages-2026-12-22T101500-ab12.log */
function kindOf(name: string): string {
  const path = name.replace(/^error-/, '');
  return KINDS.find(([re]) => re.test(path))?.[1] ?? 'Request';
}

/** Reads the sections written by request_logger.go. */
function parseLog(text: string) {
  const section = (title: string) => {
    const start = text.indexOf(`=== ${title} ===\n`);
    if (start < 0) return '';
    const from = start + title.length + 9;
    const end = text.slice(from).search(/^=== [A-Z ]+ ===$/m);
    return end < 0 ? text.slice(from) : text.slice(from, from + end);
  };
  const info = section('REQUEST INFO');
  const response = section('RESPONSE');
  const upstream = section('API ERROR RESPONSE');
  const request = section('REQUEST BODY').trim();
  const answer = response.split(/\r?\n\r?\n/).slice(1).join('\n\n').trim() || upstream.split('\n').slice(1).join('\n').trim();
  return {
    path: /^URL: (\S+)/m.exec(info)?.[1].split('?')[0] ?? '',
    model: /"model"\s*:\s*"([^"]+)"/.exec(request)?.[1] ?? '',
    status: Number(/^Status: (\d+)/m.exec(response)?.[1] ?? /^HTTP Status: (\d+)/m.exec(upstream)?.[1] ?? 0),
    answer,
    /** The backend leaves bodies out unless debug output is on. */
    hasBodies: Boolean(request || answer),
  };
}

/** Bigger files hold whole conversations. They are read only when asked for. */
const READ_AHEAD = 256 * 1024;

function useLog(file: ErrorLogFile, enabled: boolean) {
  const q = useManagementQuery<unknown>(`/request-error-logs/${encodeURIComponent(file.name)}`, { enabled });
  const text = q.data === undefined ? '' : typeof q.data === 'string' ? q.data : JSON.stringify(q.data);
  const parsed = useMemo(() => (text ? parseLog(text) : null), [text]);
  return { q, text, parsed };
}

function FailedRow({ file, open, onToggle }: { file: ErrorLogFile; open: boolean; onToggle: () => void }) {
  const { q, text, parsed } = useLog(file, open || file.size <= READ_AHEAD);
  const when = new Date(file.modified * 1000);
  const why = parsed ? explainFailure(parsed.status, parsed.answer) : q.isLoading ? '' : 'Open to see why';
  return (
    <li className="failed">
      <button type="button" className="failed-head" aria-expanded={open} onClick={onToggle}>
        <span className="failed-time" title={when.toLocaleString()}>
          {timeAgo(when.toISOString())}
        </span>
        <span className="failed-kind">{kindOf(file.name)}</span>
        <span className={`failed-model ${parsed?.model ? 'mono' : 'muted'}`} title={parsed?.model || undefined}>
          {parsed ? parsed.model || 'Not recorded' : ''}
        </span>
        <span className="failed-why">{!open && why}</span>
        <Icon.ChevronRight />
      </button>
      {open && <Details file={file} q={q} text={text} parsed={parsed} />}
    </li>
  );
}

function Details({ file, q, text, parsed }: { file: ErrorLogFile } & ReturnType<typeof useLog>) {
  const [full, setFull] = useState(false);
  if (hasFailed(q)) {
    return (
      <div className="failed-details">
        <QueryError what="this request" query={q} />
      </div>
    );
  }
  if (!parsed) {
    return (
      <div className="failed-details">
        <Skeleton shape="text" rows={2} />
      </div>
    );
  }
  return (
    <div className="failed-details">
      <p>{explainFailure(parsed.status, parsed.answer)}</p>
      <dl>
        {parsed.model && (
          <>
            <dt>Model</dt>
            <dd className="mono">{parsed.model}</dd>
          </>
        )}
        {parsed.path && (
          <>
            <dt>Address</dt>
            <dd className="mono">{parsed.path}</dd>
          </>
        )}
        {parsed.status > 0 && (
          <>
            <dt>Status</dt>
            <dd>{parsed.status}</dd>
          </>
        )}
        <dt>Time</dt>
        <dd>{absolute(file.modified * 1000)}</dd>
      </dl>
      <div className="row">
        <button className="btn btn-glass btn-sm" onClick={() => setFull((v) => !v)} aria-expanded={full}>
          <Icon.Doc />
          {full ? 'Hide full log' : 'Show full log'}
        </button>
        <button className="btn btn-glass btn-sm" onClick={() => download(file.name, text)}>
          <Icon.Download />
          Download
        </button>
        <span className="hint">{bytes(file.size)}</span>
      </div>
      <p className="hint">
        {parsed.hasBodies ? (
          'The full log contains your prompt. Check it before you share it.'
        ) : (
          <>
            Prompts and replies are left out. To record them, with the model and the exact error, turn on Debug output in <Link to="/settings#diag-title">Settings</Link> and send the request again.
          </>
        )}
      </p>
      {full && (
        <pre className="code" tabIndex={0}>
          {text.slice(0, MAX_TEXT)}
          {text.length > MAX_TEXT && '\n… Download the log to see the rest.'}
        </pre>
      )}
    </div>
  );
}

export default function FailedRequests() {
  const q = useManagementQuery<{ files: ErrorLogFile[] | null }>('/request-error-logs', { refetchInterval: 15_000 });
  const cfg = useManagementQuery<BackendConfig>('/config');
  const files = pluckArray<ErrorLogFile>(q.data, 'files');
  const [open, setOpen] = useState<string | null>(null);
  const [limit, setLimit] = useState(PAGE);
  const rest = files.length - limit;

  return (
    <>
      <StaleNotice what="failed requests" query={q} />
      <Panel label="Failed requests" flush={files.length > 0}>
        {q.isLoading ? (
          <Skeleton shape="table" rows={5} />
        ) : hasFailed(q) ? (
          <QueryError what="failed requests" query={q} />
        ) : files.length === 0 ? (
          cfg.data?.['request-log'] ? (
            <EmptyState Glyph={Icon.Doc} title="Not listed while Request log is on">
              Every request is being saved to the log folder, so failed ones are not listed separately. Turn off Request log in <Link to="/settings#diag-title">Settings</Link> to list them here.
            </EmptyState>
          ) : (
            <EmptyState Glyph={Icon.Check} title="No failed requests">
              When a request from one of your tools fails, it appears here with the reason.
            </EmptyState>
          )
        ) : (
          <>
            <div className="failed-cols" aria-hidden>
              <span>Time</span>
              <span>Request</span>
              <span>Model</span>
              <span>Reason</span>
            </div>
            <ul aria-label="Failed requests">
              {files.slice(0, limit).map((f) => (
                <FailedRow key={f.name} file={f} open={open === f.name} onToggle={() => setOpen((o) => (o === f.name ? null : f.name))} />
              ))}
            </ul>
            {rest > 0 && (
              <div className="dt-more">
                <button className="btn btn-ghost btn-sm" onClick={() => setLimit((n) => n + PAGE)}>
                  Show {num(Math.min(PAGE, rest))} more
                </button>
              </div>
            )}
          </>
        )}
      </Panel>
    </>
  );
}
