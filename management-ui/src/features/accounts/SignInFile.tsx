/* SignInFile — adds sign-in files made by VibeRouter on another computer, by
   choosing, dropping or pasting them. Each one is checked here before it is sent
   (POST /auth-files?name=), and what is inside is never shown. */
import { useRef, useState, type DragEvent } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import Notice from '../../components/Notice';
import { useConfirm } from '../../context/ConfirmContext';
import apiClient from '../../lib/apiClient';
import { reason } from '../../lib/errors';
import Icon from '../../lib/icons';
import { privateText } from '../../lib/privacy';

const MAX_BYTES = 1024 * 1024;

interface Result {
  name: string;
  problem?: string;
}

/** The sign-in inside a text, or why it is not one. */
export function readSignIn(text: string): { value: Record<string, unknown> & { type: string } } | { problem: string } {
  if (new Blob([text]).size > MAX_BYTES) return { problem: 'This is larger than 1 MB, so it is not a sign-in file.' };
  let value: unknown;
  try {
    value = JSON.parse(text);
  } catch {
    return { problem: 'This is not valid JSON. Copy the whole file, from the first { to the last }.' };
  }
  if (!value || typeof value !== 'object' || Array.isArray(value)) return { problem: 'This is JSON, but not a sign-in file.' };
  const { type } = value as { type?: unknown };
  if (typeof type !== 'string' || !type.trim()) return { problem: 'This is not a sign-in file: it does not say which provider it is for.' };
  return { value: value as Record<string, unknown> & { type: string } };
}

const safe = (text: string) => text.replace(/[^\w.@+-]+/g, '-');

export default function SignInFile({ taken }: { taken: string[] }) {
  const qc = useQueryClient();
  const confirm = useConfirm();
  const [results, setResults] = useState<Result[]>([]);
  const [pasted, setPasted] = useState('');
  const [problem, setProblem] = useState('');
  const [over, setOver] = useState(false);
  const [busy, setBusy] = useState(false);
  const picker = useRef<HTMLInputElement>(null);

  /** null when the person does not want to replace the file that is there. */
  const send = async (name: string, text: string): Promise<Result | null> => {
    const read = readSignIn(text);
    if ('problem' in read) return { name, problem: read.problem };
    if (taken.includes(name)) {
      const ok = await confirm({
        title: `Replace ${privateText(name)}?`,
        body: 'An account with this file name is already here. The new sign-in takes its place.',
        confirmLabel: 'Replace',
      });
      if (!ok) return null;
    }
    try {
      await apiClient.postText(`/auth-files?name=${encodeURIComponent(name)}`, text);
      return { name };
    } catch (err) {
      return { name, problem: reason(err) };
    }
  };
  const finish = () => ['/auth-files', '/quota', '/providers', '/routing/models'].forEach((path) => void qc.invalidateQueries({ queryKey: ['mgmt', path] }));

  const addFiles = async (files: File[]) => {
    if (busy || files.length === 0) return;
    setBusy(true);
    setResults([]);
    for (const file of files) {
      const name = /\.json$/i.test(file.name) ? file.name : `${file.name}.json`;
      const result = file.size > MAX_BYTES ? { name, problem: 'This is larger than 1 MB, so it is not a sign-in file.' } : await send(name, await file.text());
      if (result) setResults((list) => [...list, result]);
    }
    setBusy(false);
    finish();
  };

  const addPasted = async () => {
    if (busy) return;
    const read = readSignIn(pasted);
    if ('problem' in read) return setProblem(read.problem);
    const { type, email } = read.value;
    setBusy(true);
    setResults([]);
    const result = await send(`${safe(type)}-${typeof email === 'string' && email ? safe(email) : Date.now()}.json`, pasted);
    setBusy(false);
    if (!result) return;
    if (result.problem) return setProblem(result.problem);
    setPasted('');
    setResults([result]);
    finish();
  };

  const drag = (on: boolean) => (e: DragEvent) => {
    e.preventDefault();
    setOver(on);
  };
  return (
    <>
      <Notice tone="warn">This file is a sign-in. Only add files you made yourself.</Notice>
      <div
        className={`drop ${over ? 'over' : ''}`}
        onDragOver={drag(true)}
        onDragLeave={drag(false)}
        onDrop={(e) => {
          drag(false)(e);
          void addFiles([...e.dataTransfer.files]);
        }}
      >
        <Icon.Upload size={20} />
        <p>Drop sign-in files here</p>
        <button type="button" className="btn btn-glass btn-sm" aria-disabled={busy || undefined} onClick={() => picker.current?.click()}>
          Choose file
        </button>
        <input
          ref={picker}
          type="file"
          accept=".json,application/json"
          multiple
          hidden
          aria-label="Sign-in files"
          onChange={(e) => {
            void addFiles([...(e.target.files ?? [])]);
            e.target.value = '';
          }}
        />
      </div>
      {results.length > 0 && (
        <ul className="file-results" role="status">
          {results.map((r, i) => (
            <li key={i} className={r.problem ? 'tone-bad' : ''}>
              {r.problem ? <Icon.Alert /> : <Icon.Check className="tone-ok" />}
              <span>
                <b>{privateText(r.name)}</b>
                <span>{r.problem ?? 'Added'}</span>
              </span>
            </li>
          ))}
        </ul>
      )}
      <form
        className="field"
        onSubmit={(e) => {
          e.preventDefault();
          void addPasted();
        }}
      >
        <label htmlFor="pasted-json">Or paste JSON</label>
        <textarea
          id="pasted-json"
          className="inp mono"
          rows={6}
          value={pasted}
          placeholder={'{ "type": "claude", … }'}
          aria-invalid={Boolean(problem) || undefined}
          autoComplete="off"
          spellCheck={false}
          onChange={(e) => {
            setPasted(e.target.value);
            setProblem('');
          }}
        />
        {problem && (
          <p className="field-problem" role="alert">
            {problem}
          </p>
        )}
        <div className="row">
          <button className="btn btn-primary" disabled={!pasted.trim()} aria-disabled={busy || undefined}>
            Add account
          </button>
        </div>
      </form>
    </>
  );
}
