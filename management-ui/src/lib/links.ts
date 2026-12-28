/* links — pages outside the console, and addresses inside it that open
   something. Build them here so every page and the ⌘K palette agree. */
import type { AccountState } from './health';

const REPO = 'https://github.com/Geekyshubham/VibeRouter';
export const HELP_URL = `${REPO}#readme`;
export const RELEASES_URL = `${REPO}/releases`;
export const ISSUES_URL = `${REPO}/issues`;

/** Opens the account sheet. Takes AuthFile.name. */
export const accountPath = (file: string) => `/accounts?account=${encodeURIComponent(file)}`;
/** Opens the add-account sheet, at one provider if given. */
export const addAccountPath = (provider?: string) => `/accounts?add=${encodeURIComponent(provider ?? '1')}`;
/** The accounts of one provider, or in one state ('issue' is every state that needs attention). */
export const accountsPath = (filter: { provider?: string; state?: AccountState | 'issue' }) => `/accounts?${new URLSearchParams(filter as Record<string, string>)}`;
/** Where the API keys of providers added by address are managed. */
export const PROVIDER_KEYS_PATH = '/keys#other-title';
/** Opens the model sheet. */
export const modelPath = (id: string) => `/models?model=${encodeURIComponent(id)}`;
