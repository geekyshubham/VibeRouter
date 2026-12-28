/* ============================================================================
   UsageTab — spend, tokens and requests over a range of days: the total, how
   it moved, and where it went. One GET /usage/summary answers the whole page.
   Two histories may exist: what went through VibeRouter, and on a Mac what all
   its tools used. They overlap, so the page shows one or the other.
   ========================================================================== */
import { useEffect, useState } from 'react';
import { Link, useSearchParams } from 'react-router-dom';
import { useQueryClient } from '@tanstack/react-query';
import apiClient from '../lib/apiClient';
import { failed } from '../lib/errors';
import { shiftDay, todayKey } from '../lib/format';
import type { UsageSource } from '../lib/types';
import { exportUsage, readRange, shortDay, type Metric, type Period } from '../lib/usage';
import { useUsageSummary } from '../lib/useConsoleData';
import { hasFailed } from '../lib/useManagementQuery';
import { useNow } from '../lib/useNow';
import Icon from '../lib/icons';
import EmptyState from '../components/EmptyState';
import Notice from '../components/Notice';
import PageHeader from '../components/PageHeader';
import Panel from '../components/Panel';
import QueryError, { StaleNotice } from '../components/QueryError';
import Skeleton from '../components/Skeleton';
import { useToast } from '../context/ToastContext';
import UsageBreakdown, { type GroupBy } from '../features/usage/UsageBreakdown';
import UsageFilters from '../features/usage/UsageFilters';
import UsageTotals from '../features/usage/UsageTotals';

const SUB: Record<UsageSource, string> = {
  router: 'Requests that went through VibeRouter, at public API list prices. This is not a bill.',
  device: 'What the tools on this Mac used, at public API list prices. This is not a bill.',
};
const pick = <T extends string>(value: string | null, options: readonly T[], otherwise: T) => (options.includes(value as T) ? (value as T) : otherwise);

export default function UsageTab() {
  useNow(); // moves on to the new day at midnight
  const qc = useQueryClient();
  const { toast } = useToast();
  const [params, setParams] = useSearchParams();
  const [exporting, setExporting] = useState(false);
  const [turningOn, setTurningOn] = useState(false);
  // Until something goes through VibeRouter, a Mac still has its own history to show.
  const [onlyDevice, setOnlyDevice] = useState(false);

  const range = readRange(params);
  const asked = params.get('source');
  const source: UsageSource = asked === 'device' || (asked !== 'router' && onlyDevice) ? 'device' : 'router';
  const metric = pick<Metric>(params.get('show'), ['spend', 'tokens', 'requests'], 'spend');
  const by = pick<GroupBy>(params.get('by'), ['provider', 'model', 'account'], 'model');

  const q = useUsageSummary({ from: range.from, to: range.to, source });
  const { data } = q;
  const has = (id: UsageSource) => data?.sources.some((s) => s.id === id) ?? false;
  const deviceAlone = has('device') && !has('router');
  useEffect(() => {
    if (data) setOnlyDevice(deviceAlone);
  }, [data, deviceAlone]);

  const busy = q.isPlaceholderData;
  const empty = !data || data.models.length + data.providers.length === 0;
  const loading = q.isLoading || (busy && empty) || (!asked && deviceAlone && source === 'router');
  const firstDay = data?.sources.find((s) => s.id === source)?.first_day;

  const change = (next: Record<string, string | null>) =>
    setParams(
      (now) => {
        const p = new URLSearchParams(now);
        for (const [key, value] of Object.entries(next)) {
          if (value === null) p.delete(key);
          else p.set(key, value);
        }
        return p;
      },
      { replace: true, flushSync: true },
    );
  const setPeriod = (period: Period) => {
    const today = todayKey();
    if (period === 'custom') change({ period: null, from: shiftDay(today, -13), to: today });
    else change({ period: period === '7' ? null : period, from: null, to: null });
  };

  async function save() {
    setExporting(true);
    try {
      await exportUsage(range.from, range.to, source);
    } catch (err) {
      toast(failed("Couldn't export the usage", err), 'bad');
    } finally {
      setExporting(false);
    }
  }

  async function turnOn() {
    setTurningOn(true);
    try {
      qc.setQueryData(['mgmt', '/console-settings'], await apiClient.patch('/console-settings', { usage_recording: true }));
      await qc.invalidateQueries({ predicate: (query) => String(query.queryKey[1]).startsWith('/usage/summary') });
      toast('Usage is being recorded', 'ok');
    } catch (err) {
      toast(failed("Couldn't turn on recording", err), 'bad');
    } finally {
      setTurningOn(false);
    }
  }

  // An earlier backend has no usage for the console.
  if (data === null) {
    return (
      <section className="view" aria-labelledby="page-title">
        <PageHeader title="Usage" sub={SUB.router} />
        <Panel label="Usage">
          <EmptyState Glyph={Icon.Chart} title="Usage is not available here">
            This version of VibeRouter does not record usage for the console. Update VibeRouter to see it.
          </EmptyState>
        </Panel>
      </section>
    );
  }

  return (
    <section className="view" aria-labelledby="page-title">
      <PageHeader
        title="Usage"
        sub={SUB[source]}
        actions={
          <button className={`btn btn-glass ${exporting ? 'is-busy' : ''}`} disabled={loading || busy || empty} aria-disabled={exporting || undefined} onClick={() => !exporting && void save()}>
            {exporting ? <Icon.Refresh /> : <Icon.Download />}
            Export CSV
          </button>
        }
      />
      <UsageFilters
        range={range}
        firstDay={firstDay}
        source={source}
        choice={has('router') && has('device')}
        onPeriod={setPeriod}
        onRange={({ from, to }) => change({ period: null, from, to })}
        onSource={(id) => change({ source: id === 'router' ? null : id })}
      />
      <StaleNotice what="usage" query={q} />
      {data && !data.recording && source === 'router' && (
        <Notice
          tone="warn"
          role="status"
          action={
            <button className="btn btn-glass btn-sm" aria-disabled={turningOn || undefined} onClick={() => !turningOn && void turnOn()}>
              Turn on
            </button>
          }
        >
          Usage is not being recorded. New requests do not appear here.
        </Notice>
      )}

      {loading ? (
        <>
          <Panel label="Totals">
            <Skeleton shape="text" rows={3} />
            <Skeleton shape="chart" height={200} />
          </Panel>
          <Panel label="Where it went">
            <Skeleton shape="table" rows={5} />
          </Panel>
        </>
      ) : hasFailed(q) || !data ? (
        <QueryError what="usage" query={q} />
      ) : empty ? (
        <Panel label="Usage">
          {firstDay ? (
            <EmptyState Glyph={Icon.Chart} title={range.from === range.to ? (range.from === todayKey() ? 'No usage yet today' : 'No usage on this day') : 'No usage in these days'}>
              Recorded history starts {shortDay(firstDay)}.
            </EmptyState>
          ) : (
            <EmptyState
              Glyph={Icon.Chart}
              title="Nothing recorded yet"
              action={
                <Link className="btn btn-glass" to="/tools">
                  Set up a tool
                </Link>
              }
            >
              The next request from one of your tools appears here with its tokens and list price. Earlier requests are not included.
            </EmptyState>
          )}
        </Panel>
      ) : (
        <>
          <UsageTotals data={data} metric={metric} onMetric={(m) => change({ show: m === 'spend' ? null : m })} busy={busy} />
          <UsageBreakdown data={data} by={by} onBy={(g) => change({ by: g === 'model' ? null : g })} busy={busy} />
        </>
      )}
    </section>
  );
}
