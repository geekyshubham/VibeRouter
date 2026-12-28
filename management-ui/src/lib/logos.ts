/* ============================================================================
   logos — the mark and the tile color of every provider, model maker and tool,
   by key, and which maker a model id belongs to.
   A provider with a line of its own (lib/providers.ts) has its line's color, so
   its tile, its line on the map and its part of a chart match. All others have
   their own brand color, or ink when the brand is black and white.
   The files are masks: only their shape is used. Where they come from and the
   license are in assets/logos/README.md.
   ========================================================================== */
import { providerMeta } from './providers';

const FILES = import.meta.glob<string>('../assets/logos/*.svg', { eager: true, query: '?url', import: 'default' });

/** file, tile color, mark color, and a factor that makes all marks look the same size. */
type Row = [file: string, tile?: string, mark?: string, optical?: number];

const INK = 'var(--ink)';
const ON_INK = 'var(--surface)';
const WHITE = '#ffffff';
const BLACK = '#0b0e0c';

const LOGOS: Record<string, Row> = {
  // Providers with a line. No color here: it is the line's.
  claude: ['claude'],
  codex: ['openai'],
  copilot: ['githubcopilot', undefined, undefined, 1.04],
  gemini: ['gemini', undefined, undefined, 1.04],
  vertex: ['vertexai', undefined, undefined, 1.02],
  antigravity: ['antigravity'],
  grok: ['grok'],
  kiro: ['kiro'],
  cursor: ['cursor'],
  // Providers without one.
  kimi: ['kimi', INK, ON_INK, 0.92],
  qwen: ['qwen', '#615ced', WHITE],
  zai: ['zai', INK, ON_INK, 0.92],
  codebuddy: ['codebuddy', '#6c4dff', WHITE, 1.04],
  gitlab: ['gitlab', '#e24329', WHITE, 1.06],
  kilo: ['kilocode', '#f8f676', BLACK, 0.96],
  'opencode-go': ['opencode', INK, ON_INK, 1.04],
  openrouter: ['openrouter', '#6467f2', WHITE],
  experientiallabs: ['experientiallabs', INK, ON_INK, 1.2],
  // Makers of models.
  deepseek: ['deepseek', '#4d6bfe', WHITE, 1.06],
  mistral: ['mistral', '#fa520f', WHITE, 0.96],
  meta: ['meta', '#0866ff', WHITE, 1.06],
  muse: ['muse', '#0866ff', WHITE],
  minimax: ['minimax', '#e73562', WHITE],
  nvidia: ['nvidia', '#76b900', BLACK, 1.04],
  xiaomi: ['xiaomimimo', '#ff6900', WHITE, 1.1],
  tencent: ['hunyuan', '#0055e9', WHITE],
  stepfun: ['stepfun', '#005aff', WHITE],
  microsoft: ['microsoft', '#0078d4', WHITE, 0.88],
  amazon: ['nova', '#ff9900', BLACK],
  cohere: ['cohere', '#39594d', WHITE, 0.96],
  reka: ['reka', INK, ON_INK],
  ant: ['antgroup', '#1677ff', WHITE],
  bytedance: ['bytedance', '#325ab4', WHITE, 0.96],
  upstage: ['upstage', '#7257ff', WHITE],
  inception: ['inception', INK, ON_INK],
  nous: ['nousresearch', INK, ON_INK, 1.1],
  morph: ['morph', INK, ON_INK],
  relace: ['relace', INK, ON_INK],
  longcat: ['longcat', '#1f9d55', WHITE],
  sakana: ['sakana', '#d3312b', WHITE, 1.04],
  aion: ['aionlabs', INK, ON_INK, 1.04],
  perplexity: ['perplexity', '#1f7a85', WHITE],
  perceptron: ['perceptron', INK, ON_INK],
  poolside: ['poolside', INK, ON_INK],
  ai21: ['ai21', '#e91e63', WHITE],
  arcee: ['arcee', '#008c8c', WHITE],
  liquid: ['liquid', INK, ON_INK],
  gemma: ['gemma', '#1a73e8', WHITE, 1.06],
  venice: ['venice', INK, ON_INK],
  yi: ['yi', '#003425', WHITE],
  ibm: ['ibm', '#0f62fe', WHITE, 1.08],
  ai2: ['ai2', '#f0529c', BLACK],
  lg: ['lg', '#a50034', WHITE],
  baidu: ['baidu', '#2932e1', WHITE],
  deepgram: ['deepgram', '#13ef93', BLACK],
  // Tools that are not providers.
  opencode: ['opencode', INK, ON_INK, 1.04],
  factory: ['factory', INK, ON_INK, 1.1],
};

export interface Logo {
  url: string;
  tile: string;
  mark: string;
  optical: number;
}

/** The logo of a provider, maker or tool, or null when there is none and letters stand in. */
export function logoOf(key: string): Logo | null {
  const row = LOGOS[key];
  const url = row && FILES[`../assets/logos/${row[0]}.svg`];
  if (!url) return null;
  const { line } = providerMeta(key);
  return { url, tile: row[1] ?? `var(--p-${line})`, mark: row[2] ?? `var(--on-p-${line})`, optical: row[3] ?? 1 };
}

/** The first word of a model id says who made it. A new version needs no change here. */
const MAKERS: [pattern: RegExp, key: string][] = [
  [/^claude/, 'claude'],
  [/^(gpt|chatgpt|codex|dall-e|whisper|o[134])(?![a-z])/, 'codex'],
  [/^(gemini|nano-banana|imagen|veo)/, 'gemini'],
  [/^gemma/, 'gemma'],
  [/^grok/, 'grok'],
  [/^deepseek/, 'deepseek'],
  [/^(glm|chatglm|cogview)/, 'zai'],
  [/^(kimi|moonshot)/, 'kimi'],
  [/^(qwen|qwq|qvq)/, 'qwen'],
  [/^minimax/, 'minimax'],
  [/^(llama|codellama)/, 'meta'],
  [/^muse/, 'muse'],
  [/^(mistral|ministral|mixtral|codestral|devstral|magistral|pixtral|voxtral)/, 'mistral'],
  [/^nemotron/, 'nvidia'],
  [/^mimo/, 'xiaomi'],
  [/^(hunyuan|hy\d|hy-)/, 'tencent'],
  [/^step-/, 'stepfun'],
  [/^phi-/, 'microsoft'],
  [/^nova-/, 'amazon'],
  [/^(command|cohere|aya)/, 'cohere'],
  [/^reka/, 'reka'],
  [/^(ling|ring)-/, 'ant'],
  [/^(seed|doubao)/, 'bytedance'],
  [/^solar/, 'upstage'],
  [/^mercury/, 'inception'],
  [/^(hermes|nous)/, 'nous'],
  [/^morph/, 'morph'],
  [/^relace/, 'relace'],
  [/^longcat/, 'longcat'],
  [/^(fugu|sakana)/, 'sakana'],
  [/^aion/, 'aion'],
  [/^sonar/, 'perplexity'],
  [/^perceptron/, 'perceptron'],
  [/^laguna/, 'poolside'],
  [/^jamba/, 'ai21'],
  [/^(arcee|trinity)/, 'arcee'],
  [/^lfm/, 'liquid'],
  [/^yi-/, 'yi'],
  [/^granite/, 'ibm'],
  [/^(olmo|molmo)/, 'ai2'],
  [/^exaone/, 'lg'],
  [/^ernie/, 'baidu'],
  [/^deepgram/, 'deepgram'],
  [/^experiential/, 'experientiallabs'],
];

/** Who made a model: "kiro/claude-opus-5.5" is Claude's, whoever serves it. Null when the id does not say. */
export function makerOf(id: string): string | null {
  const name = id.toLowerCase().split('/').pop()!;
  return MAKERS.find(([pattern]) => pattern.test(name))?.[1] ?? null;
}
