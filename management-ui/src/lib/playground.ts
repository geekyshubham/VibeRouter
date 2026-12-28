/* ============================================================================
   playground — the Playground's conversation. It lives outside the page so that
   a chat, a half-written prompt and a reply still on its way survive a visit to
   another page. Locking the console clears it.
   ========================================================================== */
import { useSyncExternalStore } from 'react';
import { explainFailure } from './errors';

interface ChatResponse {
  choices?: { message?: { content?: string } }[];
  usage?: { prompt_tokens?: number; completion_tokens?: number; total_tokens?: number; prompt_tokens_details?: { cached_tokens?: number } };
}
export interface Turn {
  role: 'user' | 'assistant' | 'error';
  text: string;
  model?: string;
  /** How long the answer took. */
  ms?: number;
  /** `input` includes `cached`. */
  tokens?: { input: number; cached: number; output: number };
}
interface State {
  turns: Turn[];
  system: string;
  prompt: string;
  busy: boolean;
}

const EMPTY: State = { turns: [], system: '', prompt: '', busy: false };
let state = EMPTY;
let request: AbortController | null = null;
const listeners = new Set<() => void>();

function set(patch: Partial<State>) {
  state = { ...state, ...patch };
  listeners.forEach((l) => l());
}

export function usePlayground(): State {
  return useSyncExternalStore(
    (l) => {
      listeners.add(l);
      return () => listeners.delete(l);
    },
    () => state,
  );
}

export const playground = {
  set,
  stop: () => request?.abort(),
  newChat: () => set({ turns: [] }),
  reset() {
    request?.abort();
    request = null;
    set(EMPTY);
  },

  /** Asks `model` at the address tools use, so a reply here means that tools work too. */
  async send(text: string, { model, baseURL, key }: { model: string; baseURL: string; key: string }) {
    const question = text.trim();
    if (!question || !model || !baseURL || state.busy) return;
    const history = state.turns.filter((t) => t.role !== 'error');
    const controller = new AbortController();
    request = controller;
    set({ busy: true, prompt: '', turns: [...state.turns, { role: 'user', text: question }] });

    const started = performance.now();
    let turn: Turn;
    try {
      const response = await fetch(`${baseURL}/chat/completions`, {
        method: 'POST',
        // This address is another origin, and its CORS answer does not allow an Authorization header.
        headers: { 'Content-Type': 'application/json', ...(key && { 'x-api-key': key }) },
        signal: controller.signal,
        body: JSON.stringify({
          model,
          stream: false,
          messages: [
            ...(state.system.trim() ? [{ role: 'system', content: state.system.trim() }] : []),
            ...history.map((t) => ({ role: t.role, content: t.text })),
            { role: 'user', content: question },
          ],
        }),
      });
      const body = await response.text();
      const ms = performance.now() - started;
      if (!response.ok) {
        turn = { role: 'error', text: explainFailure(response.status, body), model, ms };
      } else {
        const data = JSON.parse(body) as ChatResponse;
        const u = data.usage;
        turn = {
          role: 'assistant',
          text: data.choices?.[0]?.message?.content || 'The model sent an empty reply.',
          model,
          ms,
          tokens: u?.total_tokens ? { input: u.prompt_tokens ?? 0, cached: u.prompt_tokens_details?.cached_tokens ?? 0, output: u.completion_tokens ?? 0 } : undefined,
        };
      }
    } catch (err) {
      const text = controller.signal.aborted
        ? 'Stopped.'
        : err instanceof SyntaxError
          ? 'The reply could not be read. Try again.'
          : `Nothing answered at ${baseURL}. Check that VibeRouter is running, then try again.`;
      turn = { role: 'error', text, model };
    }
    // A reset while waiting starts a new conversation; this reply is not part of it.
    if (request !== controller) return;
    request = null;
    set({ busy: false, turns: [...state.turns, turn] });
  },
};
