/* ============================================================================
   types — shapes returned by the CLIProxyAPI /v0/management/* endpoints.
   Field names mirror the backend JSON exactly. All collection fields may arrive
   as null; consumers normalize via asArray()/pluckArray().
   ========================================================================== */

/** One 10-minute request window from an auth file's recent_requests. */
export interface RecentRequestBucket {
  /** "HH:MM-HH:MM", server local time. */
  time: string;
  success: number;
  failed: number;
}

/** One OAuth token / auth file under ~/.cli-proxy-api (GET /auth-files → files[]). */
export interface AuthFile {
  auth_index: string;
  created_at: string;
  disabled: boolean;
  failed: number;
  id: string;
  label: string;
  modtime: string;
  name: string;
  path: string;
  provider: string;
  /** Oldest → newest. Older backends sent bare counts. */
  recent_requests?: (RecentRequestBucket | number)[] | null;
  runtime_only: boolean;
  size: number;
  source: string;
  status: string;
  status_message: string;
  success: number;
  type: string;
  unavailable: boolean;
  updated_at: string;
  email?: string;
  /** The name the owner gave the account. Print accounts with accountName(), never with these fields. */
  nickname?: string;
  plan?: AccountPlan | null;
  /** False when another program renews this sign-in. */
  can_refresh?: boolean;
  /** The account is skipped until then. */
  next_retry_after?: string;
  /** Only while the account has an error. Missing on older backends. */
  last_failure?: {
    /** 0 when unknown. */
    status: number;
    at: string;
    retry_at: string | null;
    /** Another request was answered after it. */
    answered_since: boolean;
  };
}

export interface AccountPlan {
  type: string;
  /** "Max 20x" */
  label: string;
}

/** One entry in an OpenAI-compatible provider's api-key-entries. */
export interface CompatKeyEntry {
  'api-key': string;
  'auth-index'?: string;
}

/** One model alias mapping. */
export interface CompatModel {
  name: string;
  alias: string;
}

/** One OpenAI-compatible provider (GET /openai-compatibility → openai-compatibility[]). */
export interface CompatProvider {
  name: string;
  'display-name'?: string;
  disabled: boolean;
  'base-url': string;
  'api-key-entries': CompatKeyEntry[] | null;
  models: CompatModel[] | null;
}

/** Backend configuration object (GET /config) — partial; only fields we read. */
export interface BackendConfig {
  'proxy-url': string;
  debug: boolean;
  'request-log': boolean;
  'logging-to-file': boolean;
  'request-retry': number;
  'logs-max-total-size-mb'?: number;
  'api-keys': string[] | null;
  'gemini-api-key': string[] | null;
  'claude-api-key': string[] | null;
  'codex-api-key': string[] | null;
  'vertex-api-key': string[] | null;
  'openai-compatibility': CompatProvider[] | null;
  routing?: { strategy?: string };
  [key: string]: unknown;
}

/* --------------------------------------------------------- USAGE BY DATE */

/* GET /v0/management/usage-daily — see
   third_party/CLIProxyAPI/internal/api/handlers/management/usage_daily.go.
   The server reads the day history the macOS app writes to Application Support;
   totals are computed there so the mixed-unit rules (Kiro reports millicredits,
   everyone else tokens) live in one place per surface. */

/** Volume unit for a usage row. Only token-like units may be summed together. */
export type UsageVolumeUnit = 'tokens' | 'estimatedTokens' | 'credits';

/** One model's usage within a day. */
export interface UsageDailyModelRow {
  providerID: string;
  providerName: string;
  model: string;
  totalVolume: number;
  volumeUnit: UsageVolumeUnit;
  estimatedCostUSD: number;
  requestCount: number;
}

/** One provider's usage within a day, ranked by cost. */
export interface UsageDailyProviderRow {
  providerID: string;
  providerName: string;
  totalVolume: number;
  volumeUnit: UsageVolumeUnit;
  estimatedCostUSD: number;
  requestCount: number;
  /** 'exact' | 'dayTotalsOnly' | 'sessionApproximate'. */
  fidelity: string;
  /** Fraction of the day's spend (0..1). Absent when the day has no cost signal,
   *  so the UI must not render a misleading 0%. */
  costShare?: number;
}

/** A single day's usage report. */
export interface UsageDailyResponse {
  date: string;
  /** Measured tokens only, matching the app's DailyUsageSummary. */
  totalTokens: number;
  totalEstimatedTokens?: number;
  totalCostUSD: number;
  totalRequests: number;
  providers: UsageDailyProviderRow[] | null;
  models: UsageDailyModelRow[] | null;
  /** Human-readable notes for providers whose day attribution is approximate. */
  caveats: string[] | null;
  empty: boolean;
  availableDays: string[] | null;
  earliestDay?: string;
  latestDay?: string;
  updatedAt?: string;
}

/** GET /client-info: where tools connect, and what is running. */
export interface ClientInfo {
  client_base_url: string;
  /** False when nothing answers for VibeRouter at client_base_url, so tools cannot connect. */
  client_port_ok: boolean;
  version: string;
  platform: 'darwin' | 'windows' | 'linux';
  /** How other devices reach this computer, or "". Pages use useToolBase() instead of reading this. */
  public_base_url?: string;
  hostname?: string;
  started_at?: string;
  app?: DesktopApp;
}

/** The desktop app that runs this server. 'none' on a server such as a Raspberry Pi. */
export type DesktopApp = 'mac' | 'windows' | 'none';

/** GET /auth-mode, which needs no sign-in. */
export interface AuthMode {
  local: boolean;
  /** Missing on older backends. */
  app?: DesktopApp;
}

/** One failed request saved on disk (GET /request-error-logs → files[]). */
export interface ErrorLogFile {
  name: string;
  size: number;
  /** Unix seconds. */
  modified: number;
}

/** One model in the routing catalog (GET /routing/models → models[]). */
export interface ModelCatalogEntry {
  id: string;
  display_name?: string;
  owned_by?: string;
  providers: string[] | null;
  available: number;
  disabled: boolean;
  priority: number;
  prioritized: boolean;
}

/** GET /routing/models → catalog + routing policy in one payload. */
export interface ModelRoutingResponse {
  models: ModelCatalogEntry[] | null;
  'model-priority': string[] | null;
  'disabled-models': string[] | null;
  'model-failover': boolean;
}

/* ================================================= CONSOLE API (console spec, section 5)
   A backend that does not have one of these answers 404. The hooks in
   useConsoleData.ts then return `data: null`, and the page leaves that part out. */

/* ------------------------------------------------------------------ USAGE */

/** 'router': requests through VibeRouter. 'device': the Mac app's history. They overlap, so never add them. */
export type UsageSource = 'router' | 'device';

export interface TokenCounts {
  /** New input, without anything read from or written to the cache. */
  input: number;
  cache_read: number;
  cache_write: number;
  output: number;
  total: number;
}

export interface UsageFigures {
  /** Answered attempts. */
  requests: number;
  /** Refused attempts: "failed attempts". Always 0 from the device source. */
  failed: number;
  tokens: TokenCounts;
  estimated_tokens: number;
  /** Kiro credits, in credits. */
  credits: number;
  cost_usd: number;
  /** Tokens of models without a list price. They are not in cost_usd. */
  unpriced_tokens: number;
}

export interface UsageBucketProvider {
  provider: string;
  requests: number;
  failed: number;
  total_tokens: number;
  cost_usd: number;
}

export interface UsageBucket {
  /** "2026-12-22" for a day, an RFC 3339 time for an hour. */
  start: string;
  providers: UsageBucketProvider[];
}

export interface UsageProviderRow extends UsageFigures {
  provider: string;
  label: string;
  fidelity: string;
}
export interface UsageModelRow extends UsageFigures {
  provider: string;
  model: string;
  /** USD per 1M tokens, or null when there is no list price. */
  price: { input: number; output: number } | null;
}
export interface UsageAccountRow extends UsageFigures {
  /** The file name, as in AuthFile.name. */
  account: string;
  provider: string;
  label: string;
  /** False when the account has since been removed. */
  present: boolean;
}

/** GET /usage/summary */
export interface UsageSummary {
  source: UsageSource;
  from: string;
  to: string;
  time_zone: string;
  bucket: 'hour' | 'day';
  recording: boolean;
  sources: { id: UsageSource; first_day: string; last_day: string; updated_at: string }[];
  totals: UsageFigures;
  previous: { from: string; to: string; complete: boolean; requests: number; total_tokens: number; cost_usd: number };
  /** Days or hours without usage are left out. */
  buckets: UsageBucket[];
  providers: UsageProviderRow[];
  models: UsageModelRow[];
  accounts: UsageAccountRow[];
  notes: string[];
}

/** GET /usage/rows */
export interface UsageRows {
  days: { date: string; models: UsageDailyModelRow[] }[];
}

/** 'rate_limited': a 429 that does not say that a usage limit is reached. */
export type FailureReason = 'limit' | 'rate_limited' | 'sign_in' | 'not_found' | 'refused' | 'provider_down' | 'other';

/** One entry of GET /usage/requests, newest first. */
export interface RequestEntry {
  id: number;
  at: string;
  provider: string;
  account: { name: string; label: string };
  model: string;
  requested_model: string;
  ok: boolean;
  status: number;
  latency_ms: number;
  ttft_ms: number;
  tokens: Omit<TokenCounts, 'total'>;
  /** null when the model has no list price. */
  cost_usd: number | null;
  /** Only when ok is false. explainReason() in errors.ts turns it into a sentence. */
  reason?: FailureReason;
}

/* ----------------------------------------------------------------- PRICES */

/** USD per 1M tokens. null: does not apply, or unknown. */
export interface PriceRates {
  input: number | null;
  output: number | null;
  cache_read: number | null;
  cache_write: number | null;
  cache_write_1h: number | null;
}
export interface ModelPrice extends PriceRates {
  from: 'feed' | 'builtin' | 'free';
  /** Pictures made by an image model, per 1M tokens. Missing or null for every other model. */
  image_output?: number | null;
  tiers?: (PriceRates & { above_prompt_tokens: number })[];
}
/** GET /pricing. Keys of `models` are the ids of /routing/models, exactly. */
export interface Pricing {
  currency: string;
  per_tokens: number;
  auto_update: boolean;
  updated_at: string;
  source: { name: string; url: string };
  builtin_checked_on: string;
  error: string;
  models: Record<string, ModelPrice>;
  unpriced: string[];
}

/* ----------------------------------------------------------------- LIMITS */

export type QuotaState = 'ok' | 'stale' | 'checking' | 'needs_sign_in' | 'error' | 'no_limits' | 'unsupported' | 'off';

export interface QuotaWindow {
  id: string;
  label: string;
  unit: 'percent' | 'credits' | 'usd';
  used_percent: number | null;
  used: number | null;
  total: number | null;
  period_minutes: number | null;
  resets_at: string | null;
  runs_out_at: string | null;
  optional: boolean;
  note: string;
}
export interface QuotaGroup {
  id: string;
  title: string;
  subtitle: string;
  message: string;
  windows: QuotaWindow[];
}
export interface AccountQuota {
  auth_index: string;
  /** The file name, as in AuthFile.name. */
  name: string;
  provider: string;
  state: QuotaState;
  message: string;
  checked_at: string | null;
  next_check_at: string | null;
  plan: AccountPlan | null;
  /** The window that matters most; group_id is "" for the account's own windows. */
  headline: { group_id: string; window_id: string } | null;
  windows: QuotaWindow[];
  groups: QuotaGroup[];
  /** usable_now is false when the provider keeps the reset until a limit is reached. An older backend leaves it out and cannot use one. */
  saved_resets: { available: number; usable_now?: boolean; next_expires_at: string | null; use_url: string } | null;
  /** null without a 5-hour limit that a request can start; undefined from an older backend. auto_at is null when it does not start by itself. */
  start?: { can_start: boolean; auto_at: string | null; last: { at: string; ok: boolean; auto: boolean; message: string } | null } | null;
}
/** GET /quota */
export interface QuotaResponse {
  generated_at: string;
  checking: boolean;
  interval_minutes: number;
  accounts: AccountQuota[];
}

/** [time, percent left] */
export type ForecastPoint = [string, number];
export interface ForecastPool {
  title: string;
  left_percent: number;
  next_reset: { at: string; left_after: number } | null;
  /** null with under 10 minutes of readings. */
  pace_percent_per_hour?: number | null;
  empty_at?: string | null;
  history?: ForecastPoint[];
  projection?: ForecastPoint[];
}
/** GET /quota/forecast */
export interface QuotaForecast {
  generated_at: string;
  horizon_days: number;
  providers: { provider: string; accounts: number; not_counted: Record<string, number>; short: ForecastPool | null; long: ForecastPool | null }[];
}

/* -------------------------------------------------------------- PROVIDERS */

/** One entry of GET /providers. */
export interface ProviderEntry {
  id: string;
  label: string;
  kind: 'account' | 'compatible';
  accounts: number;
  ready: number;
  disabled: boolean;
}

export type ServiceLevel = 'ok' | 'minor' | 'major' | 'critical' | 'maintenance' | 'unknown';
export interface ServiceIncident {
  id: string;
  name: string;
  status: string;
  url: string;
  updated_at: string;
}
/** One entry of GET /provider-status. */
export interface ServiceStatus {
  id: string;
  name: string;
  /** Provider ids this service answers for. */
  covers: string[];
  level: ServiceLevel;
  summary: string;
  method: 'status_page' | 'probe';
  page_url: string;
  incidents: ServiceIncident[];
}
export interface ProviderStatusResponse {
  checked_at: string;
  providers: ServiceStatus[];
}

/* ------------------------------------------------- SIGNING IN, SETTINGS */

/** POST /device-sign-in */
export interface DeviceSignInRequest {
  provider: 'codex' | 'kiro';
  method?: 'google' | 'github' | 'aws' | 'organization';
  start_url?: string;
  region?: string;
}
export interface DeviceSignIn {
  status: string;
  state: string;
  url: string;
  user_code: string;
  /** The address already carries the code, so the person only has to compare it. */
  url_has_code?: boolean;
  expires_at?: string;
}
/** GET /get-auth-status?state= */
export interface SignInProgress {
  status: 'wait' | 'ok' | 'error' | 'unknown' | string;
  expires_at?: string;
  account?: { name: string; provider: string; label: string };
  error?: string;
}

/** GET and PATCH /console-settings */
export interface ConsoleSettings {
  usage_recording: boolean;
  /** 7 to 400 */
  usage_keep_days: number;
  usage_bytes: number;
  /** 2 to 30 */
  limits_refresh_minutes: number;
  /** 2 to 60 */
  status_refresh_minutes: number;
  prices_auto_update: boolean;
  /** Start Codex's 5-hour limit again after it resets. Missing from an older backend. */
  auto_start_codex?: boolean;
  /** 0 to 60 */
  auto_start_wait_minutes?: number;
}
