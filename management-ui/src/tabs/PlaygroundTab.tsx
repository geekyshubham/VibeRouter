/* ============================================================================
   PlaygroundTab — chat with any model that is on, as a real conversation
   (history is sent each turn). It uses the address and a key that tools use and
   reports time and tokens, so it doubles as a check of the whole path. The
   conversation itself lives in lib/playground.
   ========================================================================== */
import { useEffect, useMemo, useRef, useState } from 'react';
import { defaultModel } from '../lib/models';
import { playground, usePlayground } from '../lib/playground';
import { useAccessKeys, useClientInfo, useRouting } from '../lib/useConsoleData';
import { hasFailed } from '../lib/useManagementQuery';
import Icon from '../lib/icons';
import PageHeader from '../components/PageHeader';
import SectionHeader from '../components/SectionHeader';
import CopyButton from '../components/CopyButton';
import ModelPicker, { providerNames } from '../components/ModelPicker';
import QueryError from '../components/QueryError';

const MODEL_KEY = 'vr_pg_model';
const SUGGESTIONS = ['Say hello in five words.', 'Which model are you?', 'Write a haiku about routers.'];

function savedModel(): string {
  try {
    return localStorage.getItem(MODEL_KEY) ?? '';
  } catch {
    return '';
  }
}

export default function PlaygroundTab() {
  const routing = useRouting();
  const access = useAccessKeys();
  const client = useClientInfo();
  const { turns, system, prompt, busy } = usePlayground();
  const models = useMemo(() => (routing.data?.models ?? []).filter((m) => !m.disabled).sort((a, b) => a.id.localeCompare(b.id)), [routing.data]);
  const [picked, setPicked] = useState(savedModel);
  const entry = models.find((m) => m.id === picked) ?? models.find((m) => m.id === defaultModel(models));
  const model = entry?.id ?? '';
  const baseURL = client.endpoints.openai;
  const ready = Boolean(model && baseURL && access.loaded);
  const logRef = useRef<HTMLDivElement>(null);
  const inputRef = useRef<HTMLTextAreaElement>(null);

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

  return (
    <section className="view" aria-labelledby="page-title">
      <PageHeader
        title="Playground"
        sub="Send a real request to check a model. It counts toward your account's limits."
        actions={
          turns.length > 0 && (
            <button className="btn btn-glass" onClick={playground.newChat} disabled={busy}>
              <Icon.Refresh />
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
                <h3>Try a model</h3>
                <p>You'll see the reply, how long it took, and the tokens used.</p>
                <div className="suggestions">
                  {SUGGESTIONS.map((s) => (
                    <button key={s} className="chip" onClick={() => send(s)} disabled={!ready}>
                      {s}
                    </button>
                  ))}
                </div>
              </div>
            ) : (
              turns.map((t, i) => (
                <div className={`msg ${t.role}`} key={i}>
                  <div className="msg-meta">
                    {t.role === 'user' ? (
                      'You'
                    ) : (
                      <>
                        {t.role === 'error' ? <Icon.Alert /> : <Icon.Sparkles />}
                        <span className="mono">{t.model}</span>
                      </>
                    )}
                    {t.meta && <span>· {t.meta}</span>}
                    {t.role === 'assistant' && <CopyButton value={t.text} label="Copy reply" toastText="Reply copied" />}
                  </div>
                  <div className="msg-body">{t.text}</div>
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
            <textarea
              ref={inputRef}
              className="inp"
              placeholder={model ? `Message ${model}` : routing.isLoading ? 'Loading models…' : 'No models are on'}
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
          </form>
        </div>

        <aside className="glass panel stack" style={{ gap: 'var(--s-4)' }} aria-label="Request settings">
          <SectionHeader Glyph={Icon.Settings} title="Request" />
          <ModelPicker id="pg-model" label="Model" models={models} value={model} onChange={pick} />
          {entry && (
            <p className="hint">
              {providerNames(entry)}
              {entry.available === 0 && ' · no account is ready for it right now'}
            </p>
          )}
          <div className="field">
            <label htmlFor="pg-system">System prompt</label>
            <textarea id="pg-system" className="inp" rows={4} placeholder="Optional" value={system} onChange={(e) => playground.set({ system: e.target.value })} />
          </div>
          <p className="hint">
            Enter sends, Shift+Enter starts a new line.
            {baseURL && (
              <>
                {' '}
                Requests go to <span className="mono">{baseURL}</span>, like those from your tools.
              </>
            )}
          </p>
        </aside>
      </div>
    </section>
  );
}
