/* ============================================================================
   LogsTab — two views:
     Proxy log        the log file, newest first, with level filters, search
                      highlighting, live follow and clear. When file logging is
                      off it offers to turn it on.
     Failed requests  requests that ended in an error (see FailedRequests).
   Line format (global_logger.go): [YYYY-MM-DD HH:MM:SS] [reqid] [level] [file:line] msg
   ========================================================================== */
import { memo, useMemo, useState, type ReactNode } from 'react';
import { useSearchParams } from 'react-router-dom';
import { useQueryClient } from '@tanstack/react-query';
import { hasFailed, useManagementQuery } from '../lib/useManagementQuery';
import apiClient, { asArray } from '../lib/apiClient';
import { failed } from '../lib/errors';
import type { BackendConfig } from '../lib/types';
import { dayLabel, num } from '../lib/format';
import Icon from '../lib/icons';
import PageHeader from '../components/PageHeader';
import EmptyState from '../components/EmptyState';
import FailedRequests from '../components/FailedRequests';
import LoadingBlock from '../components/LoadingBlock';
import QueryError, { StaleNotice } from '../components/QueryError';
import Segmented from '../components/Segmented';
import Switch from '../components/Switch';
import { useToast } from '../context/ToastContext';
import { useConfirm } from '../context/ConfirmContext';

interface ParsedLine {
  /** Stays the same while newer lines arrive, so a selection in the list survives a refresh. */
  key: string;
  raw: string;
  time: string;
  date: string;
  level: 'info' | 'warn' | 'error' | 'debug' | 'other';
  message: string;
}

const LINE = /^\[(\d{4}-\d{2}-\d{2}) (\d{2}:\d{2}:\d{2})\]\s+\[[^\]]*\]\s+\[\s*([a-z]+)\s*\]\s+(?:\[[^\]]+:\d+\]\s+)?(.*)$/i;
const LEVELS = [
  { id: 'all', label: 'All' },
  { id: 'error', label: 'Errors' },
  { id: 'warn', label: 'Warnings' },
  { id: 'info', label: 'Info' },
  { id: 'debug', label: 'Debug' },
] as const;
const LIMIT = 500;

const VIEWS = [
  { id: 'log', label: 'Proxy log' },
  { id: 'failed', label: 'Failed requests' },
] as const;

function parse(raw: string, key: string): ParsedLine {
  const m = LINE.exec(raw);
  if (!m) return { key, raw, time: '', date: '', level: 'other', message: raw };
  const lvl = m[3].toLowerCase();
  const level = lvl.startsWith('err') || lvl === 'fatal' || lvl === 'panic' ? 'error' : lvl.startsWith('warn') ? 'warn' : lvl === 'debug' || lvl === 'trace' ? 'debug' : 'info';
  return { key, raw, date: m[1], time: m[2], level, message: m[4] };
}

/** Newest first. Identical lines are told apart by counting from the oldest. */
function parseAll(lines: string[]): ParsedLine[] {
  const seen = new Map<string, number>();
  return lines
    .map((raw) => {
      const n = (seen.get(raw) ?? 0) + 1;
      seen.set(raw, n);
      return parse(raw, `${n} ${raw}`);
    })
    .reverse();
}

function linesOf(data: unknown): string[] {
  // GetLogs returns {lines: string[]}; tolerate a bare array or {logs:[...]}.
  const raw = Array.isArray(data)
    ? data
    : data && typeof data === 'object'
      ? ((data as Record<string, unknown>).lines ?? (data as Record<string, unknown>).logs)
      : undefined;
  return asArray<unknown>(raw).map((l) => (typeof l === 'string' ? l : JSON.stringify(l)));
}

function highlight(text: string, needle: string): ReactNode {
  if (!needle) return text;
  const i = text.toLowerCase().indexOf(needle);
  if (i < 0) return text;
  return (
    <>
      {text.slice(0, i)}
      <mark>{text.slice(i, i + needle.length)}</mark>
      {text.slice(i + needle.length)}
    </>
  );
}

/** Lines under their day. A line without a date belongs to the one above it. */
function byDay(lines: ParsedLine[]): [string, ParsedLine[]][] {
  const days = new Map<string, ParsedLine[]>();
  let date = lines.find((l) => l.date)?.date ?? '';
  for (const line of lines) {
    date = line.date || date;
    const day = days.get(date);
    if (day) day.push(line);
    else days.set(date, [line]);
  }
  return [...days];
}

const LogRow = memo(function LogRow({ line, needle }: { line: ParsedLine; needle: string }) {
  return (
    <div className="log-line">
      <span className="log-time">{line.time || '—'}</span>
      <span className={`log-lvl ${line.level}`}>{line.level === 'other' ? '' : line.level}</span>
      <span className="log-msg">{highlight(line.message, needle)}</span>
    </div>
  );
});

export default function LogsTab() {
  const [params, setParams] = useSearchParams();
  const view = params.get('view') === 'failed' ? 'failed' : 'log';
  const switcher = (
    <Segmented label="What to show" value={view} options={VIEWS} onChange={(v) => setParams(v === 'failed' ? { view: v } : {}, { replace: true })} />
  );
  return (
    <section className="view" aria-labelledby="page-title">
      {view === 'failed' ? (
        <>
          <PageHeader title="Logs" sub="Requests from your tools that ended in an error, newest first." actions={switcher} />
          <FailedRequests />
        </>
      ) : (
        <ProxyLog switcher={switcher} />
      )}
    </section>
  );
}

function ProxyLog({ switcher }: { switcher: ReactNode }) {
  const qc = useQueryClient();
  const { toast } = useToast();
  const confirm = useConfirm();
  const cfg = useManagementQuery<BackendConfig>('/config');
  const loggingOn = Boolean(cfg.data?.['logging-to-file']);
  const [search, setSearch] = useState('');
  const [level, setLevel] = useState<(typeof LEVELS)[number]['id']>('all');
  const [follow, setFollow] = useState(true);

  const path = `/logs?limit=${LIMIT}`;
  const logsQ = useManagementQuery<unknown>(path, {
    enabled: loggingOn,
    refetchInterval: follow && loggingOn ? 4000 : undefined,
  });

  const parsed = useMemo(() => parseAll(linesOf(logsQ.data)), [logsQ.data]);
  const needle = search.trim().toLowerCase();
  const counts = useMemo(() => {
    const c = { all: parsed.length, error: 0, warn: 0, info: 0, debug: 0 } as Record<string, number>;
    parsed.forEach((l) => l.level in c && c[l.level]++);
    return c;
  }, [parsed]);
  const shown = parsed.filter((l) => (level === 'all' || l.level === level) && (!needle || l.raw.toLowerCase().includes(needle)));

  async function turnOn() {
    try {
      await apiClient.patch('/logging-to-file', { value: true });
      await qc.invalidateQueries({ queryKey: ['mgmt', '/config'] });
      toast('File logging on', 'ok');
    } catch (err) {
      toast(failed("Couldn't turn on file logging", err), 'bad');
    }
  }

  async function clear() {
    const ok = await confirm({ title: 'Clear all log files?', body: 'The current log is emptied and older logs are deleted.', confirmLabel: 'Clear logs', danger: true });
    if (!ok) return;
    try {
      await apiClient.del('/logs');
      await qc.invalidateQueries({ queryKey: ['mgmt', path] });
      toast('Logs cleared', 'ok');
    } catch (err) {
      toast(failed("Couldn't clear the logs", err), 'bad');
    }
  }

  return (
    <>
      <PageHeader
        title="Logs"
        sub="What the proxy has been doing, newest first."
        actions={
          <>
            {loggingOn && (
              <>
                <div className="row small">
                  <Switch checked={follow} onChange={setFollow} label="Follow new lines" />
                  <span aria-hidden>Follow</span>
                </div>
                <button className="btn btn-glass" onClick={() => void clear()}>
                  <Icon.Trash />
                  Clear
                </button>
              </>
            )}
            {switcher}
          </>
        }
      />

      <div className="glass panel">
        <StaleNotice what="the log" query={logsQ} />
        {cfg.isLoading ? (
          <LoadingBlock rows={6} height={28} />
        ) : hasFailed(cfg) ? (
          <QueryError what="the logging setting" query={cfg} />
        ) : !loggingOn ? (
          <EmptyState
            Glyph={Icon.Terminal}
            title="File logging is off"
            action={
              <button className="btn btn-primary" onClick={() => void turnOn()}>
                <Icon.Power />
                Turn on logging
              </button>
            }
          >
            Turn it on to keep a log of proxy activity on disk and read it here. You can switch it off again in Settings.
          </EmptyState>
        ) : logsQ.isLoading ? (
          <LoadingBlock rows={8} height={24} />
        ) : hasFailed(logsQ) ? (
          <QueryError what="the log" query={logsQ} />
        ) : (
          <>
            <div className="toolbar">
              <label className="search">
                <Icon.Search />
                <input className="inp" placeholder="Search logs" value={search} onChange={(e) => setSearch(e.target.value)} aria-label="Search logs" />
              </label>
              <div className="chips" role="group" aria-label="Filter by level">
                {LEVELS.map((l) => (
                  <button key={l.id} className="chip" aria-pressed={level === l.id} onClick={() => setLevel(l.id)}>
                    {l.label}
                    <span className="n">{num(counts[l.id] ?? 0)}</span>
                  </button>
                ))}
              </div>
            </div>
            {shown.length === 0 ? (
              <EmptyState Glyph={Icon.Terminal} title={parsed.length ? 'No matching lines' : 'Nothing logged yet'}>
                {parsed.length ? 'Try another level or search.' : 'Lines appear here as soon as the proxy handles a request.'}
              </EmptyState>
            ) : (
              <div className="log-list" role="log" aria-live="off" aria-label="Log lines" tabIndex={0}>
                {byDay(shown).map(([date, lines]) => (
                  <div key={date}>
                    {date && <div className="log-day">{dayLabel(date)}</div>}
                    {lines.map((l) => (
                      <LogRow key={l.key} line={l} needle={needle} />
                    ))}
                  </div>
                ))}
              </div>
            )}
            <p className="hint" style={{ marginTop: 'var(--s-2)' }}>
              Showing the latest {num(Math.min(parsed.length, LIMIT))} lines{follow ? ' · refreshing every 4 seconds' : ''}.
            </p>
          </>
        )}
      </div>
    </>
  );
}
