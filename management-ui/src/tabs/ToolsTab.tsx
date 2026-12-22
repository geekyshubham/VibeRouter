/* ============================================================================
   ToolsTab — how to point each coding tool at VibeRouter: the settings to copy,
   filled in with this install's address, a working key and a model of choice.
   The key is masked on screen and real in what is copied.
   ========================================================================== */
import { useMemo, useState } from 'react';
import { Link, useSearchParams } from 'react-router-dom';
import { defaultModel } from '../lib/models';
import { maskKey } from '../lib/format';
import { TOOLS } from '../lib/toolSetup';
import { useAccessKeys, useClientInfo, useRouting } from '../lib/useConsoleData';
import { hasFailed } from '../lib/useManagementQuery';
import Icon from '../lib/icons';
import PageHeader from '../components/PageHeader';
import SectionHeader from '../components/SectionHeader';
import CopyButton from '../components/CopyButton';
import EmptyState from '../components/EmptyState';
import LoadingBlock from '../components/LoadingBlock';
import ModelPicker from '../components/ModelPicker';
import QueryError from '../components/QueryError';

export default function ToolsTab() {
  const routing = useRouting();
  const access = useAccessKeys();
  const client = useClientInfo();
  const [params, setParams] = useSearchParams();
  const tool = TOOLS.find((t) => t.id === params.get('tool')) ?? TOOLS[0];
  const [picked, setPicked] = useState('');
  const models = useMemo(() => (routing.data?.models ?? []).filter((m) => !m.disabled).sort((a, b) => a.id.localeCompare(b.id)), [routing.data]);
  const model = models.find((m) => m.id === picked)?.id ?? defaultModel(models);
  const failedQuery = [
    { what: 'the address for your tools', query: client },
    { what: 'access keys', query: access.query },
    { what: 'models', query: routing },
  ].find((f) => hasFailed(f.query));
  const input = { root: client.endpoints.anthropic, model, windows: client.data?.platform === 'windows' };
  const real = tool.steps({ ...input, key: access.usable });
  const masked = tool.steps({ ...input, key: access.usable && maskKey(access.usable, 6) });

  return (
    <section className="view" aria-labelledby="page-title">
      <PageHeader title="Tool setup" sub="Copy these settings into a coding tool and it answers through the accounts you signed in to here." />

      {client.data?.platform === 'darwin' && (
        <div className="callout">
          <Icon.Plug />
          <div>
            VibeRouter can do this for you: click its menu bar icon, open <b>Settings</b>, and connect the tool there. Use this page for other tools or to do it by hand.
          </div>
        </div>
      )}
      {client.data?.client_port_ok === false && (
        <div className="callout warn" role="alert">
          <Icon.Alert />
          <div>
            Nothing from VibeRouter answers at <code>{input.root}</code>, so your tools cannot connect. Quit VibeRouter and open it again.
          </div>
        </div>
      )}

      {failedQuery ? (
        <QueryError what={failedQuery.what} query={failedQuery.query} />
      ) : routing.isLoading || client.isLoading || !access.loaded ? (
        <LoadingBlock rows={4} height={64} />
      ) : !model ? (
        <EmptyState
          Glyph={Icon.Boxes}
          title="No models yet"
          action={
            <Link className="btn btn-primary" to="/accounts?add=1">
              <Icon.Plus />
              Add an account
            </Link>
          }
        >
          Sign in to a provider first. Its models can then be used in your tools.
        </EmptyState>
      ) : (
        <section className="glass panel" aria-labelledby="tool-title">
          <div className="toolbar">
            <div className="chips" role="group" aria-label="Choose a tool">
              {TOOLS.map((t) => (
                <button key={t.id} className="chip" aria-pressed={t.id === tool.id} onClick={() => setParams({ tool: t.id }, { replace: true })}>
                  {t.name}
                </button>
              ))}
            </div>
          </div>
          <SectionHeader id="tool-title" Glyph={Icon.Terminal} title={tool.name} sub={tool.note} />
          <div className="tool-model">
            <ModelPicker id="tool-model" label="Model" models={models} value={model} onChange={setPicked} />
          </div>
          {real.map((step, i) => (
            <figure className="snippet" key={step.where}>
              <figcaption>
                <span className="mono">{step.where}</span>
                <CopyButton value={step.text} label={`Copy for ${step.where}`} toastText={access.usable && step.text.includes(access.usable) ? 'Copied, with your key' : 'Copied'} />
              </figcaption>
              <pre className="code" tabIndex={0}>
                {masked[i].text}
              </pre>
            </figure>
          ))}
          {access.usable && <p className="hint">The key is hidden here and included when you copy.</p>}
        </section>
      )}
    </section>
  );
}
