/* ============================================================================
   errors — turns failures into sentences a person can act on. Raw JSON and
   provider codes stop here; nothing below this layer is shown as it came.
   ========================================================================== */
import { namesLimit } from './health';
import type { FailureReason } from './types';
import { ApiError, AuthError, NetworkError, errorMessageOf } from './apiClient';

/** The human part of a provider or proxy error: the message inside a JSON body, or the text itself. */
function messageIn(raw: unknown): string {
  let value = raw;
  if (typeof raw === 'string') {
    const text = raw.trim();
    if (!/^[[{<]/.test(text)) return text;
    try {
      value = JSON.parse(text);
    } catch {
      return '';
    }
  }
  if (!value || typeof value !== 'object') return '';
  const o = value as Record<string, unknown>;
  const nested = o.error && typeof o.error === 'object' ? (o.error as Record<string, unknown>).message : undefined;
  const found = [nested, o.error_description, o.message, o.error].find((v) => typeof v === 'string' && v.trim());
  return found ? messageIn(found) : '';
}

/** Capital letter first, full stop last; '' for codes such as "invalid_grant". */
function sentence(text: string): string {
  const t = text.trim();
  if (!t || !/\s/.test(t)) return '';
  return `${t[0].toUpperCase()}${t.slice(1)}${/[.!?…]$/.test(t) ? '' : '.'}`;
}

/** Why a management call failed, ready to show. */
export function reason(err: unknown): string {
  if (err instanceof NetworkError) return 'The proxy is not running. Start VibeRouter, then try again.';
  if (err instanceof AuthError) return sentence(errorMessageOf(err.body) ?? '') || 'Your session has ended. Open the console again.';
  if (err instanceof ApiError) return sentence(messageIn(errorMessageOf(err.body) ?? err.body)) || 'The proxy could not do that. Try again.';
  return 'Something went wrong. Try again.';
}

/** "Couldn't add the key. The settings file is read-only." */
export function failed(what: string, err: unknown): string {
  return `${what}. ${reason(err)}`;
}

/** Why a model request failed, for the Playground and the failed-request list. */
export function explainFailure(status: number, body: unknown): string {
  const raw = (typeof body === 'string' ? body : JSON.stringify(body ?? '')).toLowerCase();
  if (/(invalid|missing) api key/.test(raw)) return 'VibeRouter refused the access key. Check it on the API keys page.';
  if (/auth_unavailable|no auth available/.test(raw)) return 'No signed-in account can answer for this model right now. Check the Accounts page.';
  if (/model_cooldown|cooling down/.test(raw)) {
    const again = /try again in ((?:\d+h)?(?:\d+m)?)\d*s?/.exec(raw)?.[1].replace(/(\d+[hm])(?=\d)/g, '$1 ').replace(/ 0m$/, '');
    return `Every account for this model is out right now. Try again in ${again || 'a minute'}, or pick another model.`;
  }
  if (namesLimit(raw)) return 'Every account for this model has reached its limit. Pick another model, or wait for the limit to reset.';
  if (status === 429 || /rate.?limit|exhausted|too many requests/.test(raw)) return 'The provider refused the request for now (429). Try again in a few minutes, or pick another model.';
  if (status === 401) return 'The provider rejected the account. Sign in to it again on the Accounts page.';
  if (status === 404 || /unknown provider|unknown model|model_not_found/.test(raw)) return 'No account offers this model. Pick another one.';
  const text = sentence(messageIn(body));
  if (text) return text;
  return status >= 500 ? 'The provider had a temporary problem. Try again in a minute.' : 'The provider refused the request and gave no reason.';
}

/** The same for a request in GET /usage/requests, where the backend already sorted out the cause. */
export function explainReason(why: FailureReason | undefined, status = 0, provider = 'The provider'): string {
  switch (why) {
    case 'rate_limited':
      return `${provider} refused the request for now (429).`;
    case 'limit':
      return 'This account has reached its limit.';
    case 'sign_in':
      return 'The provider rejected the account. Sign in to it again.';
    case 'not_found':
      return 'This account does not offer the model.';
    case 'provider_down':
      return 'The provider had a temporary problem.';
    case 'refused':
      return 'The provider refused the request.';
    default:
      return explainFailure(status, '');
  }
}
