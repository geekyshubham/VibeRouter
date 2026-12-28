/* ============================================================================
   PlaygroundTab — chat with any model that is on, as a real conversation
   (history is sent each turn). It uses the address and a key that tools use and
   reports time, tokens and list price, so it doubles as a check of the whole
   path. The conversation itself lives in lib/playground.
   /playground?model=<id> starts with that model.
   ========================================================================== */
import { useEffect, useMemo, useRef, useState } from 'react';
import { Link, useSearchParams } from 'react-router-dom';
import { duration, num, usd } from '../lib/format';
import { byFamily, defaultModel, listCost, providersOf } from '../lib/models';
import { playground, usePlayground, type Turn } from '../lib/playground';
import { useAccessKeys, useClientInfo, usePricing, useRouting } from '../lib/useConsoleData';
import { hasFailed } from '../lib/useManagementQuery';
import { useMediaQuery } from '../lib/useMediaQuery';
import type { ModelPrice } from '../lib/types';
import Icon from '../lib/icons';
import PageHeader from '../components/PageHeader';
import Panel from '../components/Panel';
import CopyButton from '../components/CopyButton';
import ModelPicker, { providerNames } from '../components/ModelPicker';
import ProviderTile from '../components/ProviderTile';
import QueryError from '../components/QueryError';
import Sheet from '../components/Sheet';

const MODEL_KEY = 'vr_pg_model';
const SUGGESTIONS = ['Say hello in five words.', 'Which model are you?', 'Write a haiku about routers.'];

function savedModel(): string {
  try {
    return localStorage.getItem(MODEL_KEY) ?? '';
  } catch {
    return '';
  }
}

/** "1.2 s", "9 tokens in, 6 out", "about $0.04". Only what is known. */
function facts(t: Turn, price: ModelPrice | undefined): string[] {
  const cost = t.tokens ? listCost(price, t.tokens) : null;
  return [
    t.ms !== undefined && duration(t.ms),
    t.tokens && `${num(t.tokens.input)} tokens in, ${num(t.tokens.output)} out`,
    cost !== null && (cost === 0 ? 'free' : cost < 0.01 ? 'under $0.01' : `about ${usd(cost)}`),
  ].filter((x): x is string => Boolean(x));
}

export default function PlaygroundTab() {
  const routing = useRouting();
  const access = useAccessKeys();
  const client = useClientInfo();
  const pricing = usePricing().data;
  const narrow = useMediaQuery('(max-width: 900px)');
  const [params, setParams] = useSearchParams();
  const { turns, system, prompt, busy } = usePlayground();
  const models = useMemo(() => (routing.data?.models ?? []).filter((m) => !m.disabled).sort((a, b) => byFamily(a.id, b.id)), [routing.data]);
  const byId = useMemo(() => new Map((routing.data?.models ?? []).map((m) => [m.id, m])), [routing.data]);
  const [picked, setPicked] = useState(savedModel);
  const [settings, setSettings] = useState(false);
  const entry = models.find((m) => m.id === picked) ?? models.find((m) => m.id === defaultModel(models));
  const model = entry?.id ?? '';
  const baseURL = client.endpoints.openai;
  const ready = Boolean(model && baseURL && access.loaded);
  const noModels = routing.data !== undefined && models.length === 0;
  const logRef = useRef<HTMLDivElement>(null);
  const inputRef = useRef<HTMLTextAreaElement>(null);

  // A link that names a model picks it, once.
  const asked = params.get('model');
  useEffect(() => {
    if (!asked) return;
    pick(asked);
    setParams({}, { replace: true });
  }, [asked, setParams]);

  useEffect(() => {
    logRef.current?.scrollTo({ top: logRef.current.scrollHeight, behavior: 'smooth' });
  }, [turns, busy]);

  // Grow with the text, also when a draft is restored or cleared.
  useEffect(() => {
    const el = inputRef.current;
    if (!el) return;
    el.style.height = 'auto';
    el.style.height = `${Math.min(el.scrollHeight + 2, 200)}px`;
  }, [prompt]);

  function pick(id: string) {
    setPicked(id);
    try {
      localStorage.setItem(MODEL_KEY, id);
    } catch {
      /* storage unavailable: the choice lasts until the page closes */
    }
  }
  const send = (text: string) => void playground.send(text, { model, baseURL, key: access.usable });
  const blocked = [
    { what: 'models', query: routing },
    { what: 'the address tools use', query: client },
    { what: 'access keys', query: access.query },
  ].find((b) => hasFailed(b.query));

  const request = (
    <div className="pg-request">
      <div>
        <ModelPicker id="pg-model" label="Model" models={models} value={model} onChange={pick} />
        {entry && (
          <p className="hint">
            {providerNames(entry)}
            {entry.available === 0 && <span className="tone-warn">, no account is ready for it right now</span>}
          </p>
        )}
      </div>
      <div className="field">
        <label htmlFor="pg-system">System prompt</label>
        <textarea id="pg-system" className="inp" rows={5} placeholder="Optional" value={system} onChange={(e) => playground.set({ system: e.target.value })} />
      </div>
      {baseURL && (
        <p className="hint">
          Requests go to <span className="mono">{baseURL}</span>, like those from your tools.
        </p>
      )}
    </div>
  );

  return (
    <section className="view" aria-labelledby="page-title">
      <PageHeader
        title="Playground"
        sub="Send a real request to check a model. It counts toward your account's limits."
        actions={
          turns.length > 0 && (
            <button className="btn btn-glass" onClick={playground.newChat} disabled={busy}>
              <Icon.Plus />
              New chat
            </button>
          )
        }
      />
      {blocked && <QueryError what={blocked.what} query={blocked.query} />}

      <div className="pg">
        <div className="glass chat">
          <div className="chat-log" ref={logRef} aria-live="polite">
            {turns.length === 0 ? (
              <div className="chat-empty">
                <h3>{noModels ? 'No models are on' : 'Try a model'}</h3>
                {noModels ? (
                  <p>
                    <Link to="/accounts?add=1">Add an account</Link> or turn a model on under <Link to="/models">Models</Link>.
                  </p>
                ) : (
                  <>
                    <p>You see the reply, how long it took, the tokens used and what they cost at list price.</p>
                    <div className="suggestions">
                      {SUGGESTIONS.map((s) => (
                        <button key={s} className="chip" onClick={() => send(s)} disabled={!ready}>
                          {s}
                        </button>
                      ))}
                    </div>
                  </>
                )}
              </div>
            ) : (
              turns.map((t, i) => (
                <div className={`msg ${t.role}`} key={i}>
                  {t.role === 'user' ? (
                    <span className="sr-only">You</span>
                  ) : (
                    <div className="msg-meta">
                      <ProviderTile provider={providersOf(byId.get(t.model ?? ''))[0]} size={20} />
                      <span className="mono">{t.model}</span>
                      {facts(t, pricing?.models[t.model ?? '']).map((f) => (
                        <span key={f} className="msg-fact">
                          {f}
                        </span>
                      ))}
                      {t.role === 'assistant' && <CopyButton value={t.text} label="Copy reply" toastText="Reply copied" />}
                    </div>
                  )}
                  <div className="msg-body">
                    {t.role === 'error' && <Icon.Alert />}
                    <span>{t.text}</span>
                  </div>
                </div>
              ))
            )}
            {busy && (
              <div className="msg assistant pending" role="status" aria-label="Waiting for the reply">
                <div className="msg-body">
                  <i />
                  <i />
                  <i />
                </div>
              </div>
            )}
          </div>
          <form
            className="composer"
            onSubmit={(e) => {
              e.preventDefault();
              if (ready) send(prompt);
            }}
          >
            {narrow && entry && (
              <button type="button" className="composer-model" onClick={() => setSettings(true)} aria-label={`Model ${model}, change model and system prompt`}>
                <ProviderTile provider={providersOf(entry)[0]} size={20} />
                <span className="mono">{model}</span>
                <Icon.ChevronDown />
              </button>
            )}
            <div className="composer-line">
              <textarea
                ref={inputRef}
                className="inp"
                placeholder={model ? 'Write a message' : routing.isLoading ? 'Loading models…' : 'No models are on'}
                value={prompt}
                rows={1}
                onChange={(e) => playground.set({ prompt: e.target.value })}
                onKeyDown={(e) => {
                  if (e.key === 'Enter' && !e.shiftKey && !e.nativeEvent.isComposing) {
                    e.preventDefault();
                    if (ready) send(prompt);
                  }
                }}
                aria-label="Message"
                disabled={!model}
              />
              {busy ? (
                <button type="button" className="btn btn-glass" aria-label="Stop" onClick={playground.stop}>
                  <Icon.Stop />
                </button>
              ) : (
                <button type="submit" className="btn btn-primary" aria-label="Send" disabled={!prompt.trim() || !ready}>
                  <Icon.Send />
                </button>
              )}
            </div>
            {!narrow && <p className="composer-hint">Enter sends, Shift+Enter starts a new line.</p>}
          </form>
        </div>

        {narrow ? (
          <Sheet open={settings} onRequestClose={() => setSettings(false)} title="Request">
            {request}
          </Sheet>
        ) : (
          <Panel id="request-title" title="Request">
            {request}
          </Panel>
        )}
      </div>
    </section>
  );
}
