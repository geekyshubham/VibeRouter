/* ============================================================================
   toolSetup — what to put in each coding tool so that it uses VibeRouter. Kept
   to the settings a tool needs; the Mac app's Connect button sets up the same
   tools with full model lists.
   ========================================================================== */
export interface SetupInput {
  /** http://localhost:8317, without a path. */
  root: string;
  key: string;
  model: string;
  /** The computer the tool runs on uses Windows. */
  windows: boolean;
  /** The tool runs on the computer that runs VibeRouter. */
  here: boolean;
}
export interface Snippet {
  /** Where it goes: a file path, or "Terminal". */
  where: string;
  text: string;
}
export interface ToolSetup {
  id: string;
  name: string;
  steps: (input: SetupInput) => Snippet[];
  note?: string | ((input: SetupInput) => string);
}

const json = (value: unknown) => JSON.stringify(value, null, 2);
/** PowerShell on Windows, a POSIX shell elsewhere. */
const shell = (windows: boolean) => (windows ? 'PowerShell' : 'Terminal');
const env = (windows: boolean, vars: Record<string, string>) =>
  Object.entries(vars)
    .map(([name, value]) => (windows ? `$env:${name} = "${value}"` : `export ${name}="${value}"`))
    .join('\n');
const home = (windows: boolean, path: string) => (windows ? `%USERPROFILE%\\${path.split('/').join('\\')}` : `~/${path}`);

export const TOOLS: ToolSetup[] = [
  {
    id: 'claude',
    name: 'Claude Code',
    steps: ({ root, key, model, windows }) => [
      {
        where: shell(windows),
        text: `${env(windows, { ANTHROPIC_BASE_URL: root, ANTHROPIC_AUTH_TOKEN: key || 'unused', ANTHROPIC_MODEL: model })}\nclaude`,
      },
    ],
    note: 'This lasts until you close the window, so your own Claude sign-in stays as it is everywhere else.',
  },
  {
    id: 'codex',
    name: 'Codex',
    steps: ({ root, key, model, windows }) => [
      {
        where: home(windows, '.codex/viberouter.config.toml'),
        text: [
          `model = "${model}"`,
          'model_provider = "viberouter"',
          '',
          '[model_providers.viberouter]',
          'name = "VibeRouter"',
          `base_url = "${root}/v1"`,
          'wire_api = "responses"',
          `experimental_bearer_token = "${key || 'unused'}"`,
        ].join('\n'),
      },
      { where: shell(windows), text: 'codex --profile viberouter' },
    ],
    note: 'Codex without --profile keeps using your own sign-in.',
  },
  {
    id: 'opencode',
    name: 'OpenCode',
    steps: ({ root, key, model, windows }) => [
      {
        where: home(windows, '.config/opencode/opencode.json'),
        text: json({
          provider: {
            viberouter: {
              npm: '@ai-sdk/openai-compatible',
              name: 'VibeRouter',
              options: { baseURL: `${root}/v1`, apiKey: key || 'unused' },
              models: { [model]: { name: model } },
            },
          },
        }),
      },
    ],
    note: 'If the file already has a provider section, add the viberouter part to it. Add a line under models for each model you want.',
  },
  {
    id: 'factory',
    name: 'Factory Droid',
    steps: ({ root, key, model, windows }) => [
      {
        where: home(windows, '.factory/config.json'),
        text: json({
          custom_models: [
            { model_display_name: `VibeRouter: ${model}`, model, base_url: root, api_key: key || 'unused', provider: 'anthropic' },
          ],
        }),
      },
    ],
    note: 'If the file already has custom_models, add the entry to that list.',
  },
  {
    id: 'gemini',
    name: 'Gemini CLI',
    steps: ({ root, key, model, windows }) => [
      {
        where: shell(windows),
        text: `${env(windows, { GOOGLE_GEMINI_BASE_URL: root, GEMINI_API_KEY: key || 'unused' })}\ngemini -m ${model}`,
      },
    ],
    note: 'If Gemini CLI asks how to sign in, choose the API key.',
  },
  {
    id: 'other',
    name: 'Any other tool',
    steps: ({ root, key, model, windows }) => {
      const body = JSON.stringify({ model, messages: [{ role: 'user', content: 'Say hello.' }] });
      return [
        { where: 'OpenAI-style settings', text: `Base URL: ${root}/v1\nAPI key:  ${key || 'anything'}\nModel:    ${model}` },
        { where: 'Anthropic-style settings', text: `Base URL: ${root}\nAPI key:  ${key || 'anything'}\nModel:    ${model}` },
        {
          where: `${shell(windows)}, to test it`,
          text: windows
            ? `Invoke-RestMethod ${root}/v1/chat/completions -Method Post -ContentType "application/json" -Headers @{ Authorization = "Bearer ${key || 'unused'}" } -Body '${body}'`
            : `curl ${root}/v1/chat/completions \\\n  -H "Authorization: Bearer ${key || 'unused'}" \\\n  -H "Content-Type: application/json" \\\n  -d '${body}'`,
        },
      ];
    },
    note: ({ here }) =>
      `${here ? 'The tool must run on the computer that runs VibeRouter.' : 'The device must be able to open this address.'} Tools that call models from their own servers, such as Cursor, usually cannot reach it.`,
  },
];
