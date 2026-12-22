/* ============================================================================
   FailedRequests — the error logs the proxy saves for requests that failed
   (GET /request-error-logs). Opening one reads the file and says in plain words
   what went wrong; the full log can be shown or downloaded.
   ========================================================================== */
import { useMemo, useState } from 'react';
import { Link } from 'react-router-dom';
import { hasFailed, useManagementQuery } from '../lib/useManagementQuery';
import { pluckArray } from '../lib/apiClient';
import { explainFailure } from '../lib/errors';
import { bytes, num, timeAgo } from '../lib/format';
import { download } from '../lib/usage';
import type { BackendConfig, ErrorLogFile } from '../lib/types';
import Icon from '../lib/icons';
import EmptyState from './EmptyState';
import LoadingBlock from './LoadingBlock';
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

function Details({ file }: { file: ErrorLogFile }) {
  const q = useManagementQuery<unknown>(`/request-error-logs/${encodeURIComponent(file.name)}`);
  const text = typeof q.data === 'string' ? q.data : JSON.stringify(q.data ?? '');
  const parsed = useMemo(() => parseLog(text), [text]);
  const [full, setFull] = useState(false);

  if (q.isLoading) return <LoadingBlock rows={1} height={64} />;
  if (hasFailed(q)) return <QueryError what="this request" query={q} />;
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
        <dt>Time</dt>
        <dd>{new Date(file.modified * 1000).toLocaleString()}</dd>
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
      </div>
      <p className="hint">
        {parsed.hasBodies ? (
          'The full log contains your prompt. Check it before you share it.'
        ) : (
          <>
            Prompts and replies are left out. To record them, with the model and the exact error, turn on Debug output in{' '}
            <Link to="/settings">Settings</Link> and send the request again.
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

  return (
    <div className="glass panel">
      <StaleNotice what="failed requests" query={q} />
      {q.isLoading ? (
        <LoadingBlock rows={5} height={44} />
      ) : hasFailed(q) ? (
        <QueryError what="failed requests" query={q} />
      ) : files.length === 0 ? (
        cfg.data?.['request-log'] ? (
          <EmptyState Glyph={Icon.Doc} title="Not listed while Request log is on">
            Every request is being saved to the log folder, so failed ones are not listed separately. Turn off Request log in{' '}
            <Link to="/settings">Settings</Link> to list them here.
          </EmptyState>
        ) : (
          <EmptyState Glyph={Icon.Check} title="No failed requests">
            When a request from one of your tools fails, it appears here with the reason.
          </EmptyState>
        )
      ) : (
        <>
          <ul className="list">
            {files.slice(0, limit).map((f) => (
              <li key={f.name} className="failed">
                <button className="failed-head" aria-expanded={open === f.name} onClick={() => setOpen((o) => (o === f.name ? null : f.name))}>
                  <Icon.ChevronRight />
                  <span>{kindOf(f.name)}</span>
                  <span className="hint" title={new Date(f.modified * 1000).toLocaleString()}>
                    {timeAgo(new Date(f.modified * 1000).toISOString())} · {bytes(f.size)}
                  </span>
                </button>
                {open === f.name && <Details file={f} />}
              </li>
            ))}
          </ul>
          {files.length > limit && (
            <button className="btn btn-ghost btn-sm" style={{ marginTop: 'var(--s-3)' }} onClick={() => setLimit((n) => n + PAGE)}>
              Show more ({num(files.length - limit)} left)
            </button>
          )}
        </>
      )}
    </div>
  );
}
