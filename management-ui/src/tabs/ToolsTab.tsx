/* ============================================================================
   ToolsTab — how to point each coding tool at VibeRouter: the settings to copy,
   filled in with the address that works where the tool runs, a working key and
   a model of choice. The key is masked on screen and real in what is copied.
   ========================================================================== */
import { useMemo, useState } from 'react';
import { Link, useNavigate, useSearchParams } from 'react-router-dom';
import { byFamily, defaultModel } from '../lib/models';
import { maskKey } from '../lib/format';
import { TOOLS } from '../lib/toolSetup';
import { isRemote, useAccessKeys, useClientInfo, useRouting } from '../lib/useConsoleData';
import { hasFailed } from '../lib/useManagementQuery';
import Icon from '../lib/icons';
import PageHeader from '../components/PageHeader';
import Panel from '../components/Panel';
import CopyButton from '../components/CopyButton';
import EmptyState from '../components/EmptyState';
import Filters from '../components/Filters';
import ModelPicker from '../components/ModelPicker';
import Notice from '../components/Notice';
import ProviderTile from '../components/ProviderTile';
import QueryError from '../components/QueryError';
import Segmented from '../components/Segmented';
import Skeleton from '../components/Skeleton';

type Where = 'here' | 'away';

export default function ToolsTab() {
  const navigate = useNavigate();
  const routing = useRouting();
  const access = useAccessKeys();
  const client = useClientInfo();
  const [params, setParams] = useSearchParams();
  const tool = TOOLS.find((t) => t.id === params.get('tool')) ?? TOOLS[0];
  const [picked, setPicked] = useState('');
  const [where, setWhere] = useState<Where>(isRemote ? 'away' : 'here');
  const models = useMemo(() => (routing.data?.models ?? []).filter((m) => !m.disabled).sort((a, b) => byFamily(a.id, b.id)), [routing.data]);
  const model = models.find((m) => m.id === picked)?.id ?? defaultModel(models);
  const failedQuery = [
    { what: 'the address for your tools', query: client },
    { what: 'access keys', query: access.query },
    { what: 'models', query: routing },
  ].find((f) => hasFailed(f.query));

  const info = client.data;
  const app = info?.app ?? (info?.platform === 'darwin' ? 'mac' : info?.platform === 'windows' ? 'windows' : 'none');
  // Without an address for other devices there is nothing to choose: the one that works from this page is used.
  const choice = Boolean(client.public);
  const here = choice ? where === 'here' : !isRemote;
  const input = {
    root: choice ? (here ? client.local : client.public) : client.endpoints.anthropic,
    model,
    here,
    // Only this browser knows what another device runs.
    windows: here ? info?.platform === 'windows' : /Windows/.test(navigator.userAgent),
  };
  const real = tool.steps({ ...input, key: access.usable });
  const masked = tool.steps({ ...input, key: access.usable && maskKey(access.usable, 6) });
  const note = typeof tool.note === 'function' ? tool.note({ ...input, key: '' }) : tool.note;

  return (
    <section className="view" aria-labelledby="page-title">
      <PageHeader title="Tool setup" sub="Copy these settings into a coding tool and it answers through the accounts you signed in to here." />

      {app === 'mac' && (
        <Notice>
          VibeRouter can do this for you: click its menu bar icon, open <b>Settings</b>, and connect the tool there. Use this page for other tools or to do it by hand.
        </Notice>
      )}
      {info?.client_port_ok === false && (
        <Notice tone="warn" role="alert">
          Nothing from VibeRouter answers at <code>{client.local}</code>, so your tools cannot connect. {app === 'none' ? 'Restart VibeRouter on that computer.' : 'Quit VibeRouter and open it again.'}
        </Notice>
      )}

      {failedQuery ? (
        <QueryError what={failedQuery.what} query={failedQuery.query} />
      ) : routing.isLoading || client.isLoading || !access.loaded ? (
        <Panel label="Tool setup">
          <Skeleton shape="text" rows={6} />
        </Panel>
      ) : !model ? (
        <Panel label="Tool setup">
          <EmptyState
            Glyph={Icon.Layers}
            title="No models yet"
            action={
              <Link className="btn btn-primary" to="/accounts?add=1">
                <Icon.Plus />
                Add account
              </Link>
            }
          >
            Sign in to a provider first. Its models can then be used in your tools.
          </EmptyState>
        </Panel>
      ) : (
        <>
          <Filters label="Choose a tool" value={tool.id} options={TOOLS.map((t) => ({
              id: t.id,
              label: (
                <>
                  {t.id === 'other' ? <Icon.Plug /> : <ProviderTile provider={t.id} size={20} />}
                  {t.name}
                </>
              ),
            }))} onChange={(id) => setParams({ tool: id }, { replace: true, flushSync: true })} />
          <Panel
            id="tool-title"
            title={tool.name}
            sub={note}
            className="tool-panel"
            actions={
              <button className="btn btn-glass btn-sm" data-tip={`Sends a request to ${model} from this page`} onClick={() => navigate(`/playground?model=${encodeURIComponent(model)}`)}>
                <Icon.Message />
                Test it
              </button>
            }
          >
            <div className="tool-fields">
              <ModelPicker id="tool-model" label="Model" models={models} value={model} onChange={setPicked} />
              {choice && (
                <div className="field">
                  <span className="label">Where does the tool run?</span>
                  <Segmented
                    label="Where does the tool run?"
                    value={where}
                    options={[
                      { id: 'here', label: info?.hostname ? `On ${info.hostname}` : 'On the computer with VibeRouter' },
                      { id: 'away', label: 'On another device' },
                    ]}
                    onChange={setWhere}
                  />
                </div>
              )}
            </div>
            <div className="snippets">
              {real.map((step, i) => (
                <figure className="snippet" key={`${tool.id} ${step.where}`}>
                  <figcaption>
                    <span className={/[\\/]/.test(step.where) ? 'mono' : undefined}>{step.where}</span>
                    <CopyButton value={step.text} text="Copy" label={`Copy for ${step.where}`} toastText={access.usable && step.text.includes(access.usable) ? 'Copied, with your key' : 'Copied'} />
                  </figcaption>
                  <pre className="code" tabIndex={0}>
                    {masked[i].text}
                  </pre>
                </figure>
              ))}
            </div>
            <p className="hint">
              {access.usable ? 'The key is hidden here and included when you copy.' : 'No key is needed. Add one on the API keys page if other people can reach this address.'}
            </p>
          </Panel>
        </>
      )}
    </section>
  );
}
