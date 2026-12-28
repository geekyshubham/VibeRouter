/* ============================================================================
   AddAccountSheet — signing in to another account (/accounts?add=1), one step at
   a time: choose the provider, choose how when there is a choice, sign in with a
   code or a link, and give the account a name. Signing in again to an account
   (?add=claude&for=<file name>) uses the same steps.
   Everything works from any device: a link or a code can be opened in whichever
   browser is signed in to the account.
   ========================================================================== */
import { useEffect, useRef, useState, type FormEvent, type ReactNode } from 'react';
import { Link } from 'react-router-dom';
import CopyButton from '../../components/CopyButton';
import Notice from '../../components/Notice';
import ProviderTile from '../../components/ProviderTile';
import Segmented from '../../components/Segmented';
import Sheet from '../../components/Sheet';
import { clock } from '../../lib/format';
import Icon from '../../lib/icons';
import { ADD_PROVIDERS, OTHER_PROVIDERS, providerMeta, type KiroMethod } from '../../lib/providers';
import { NAME_LIMIT, type AccountActions } from '../../lib/useAccountActions';
import { isRemote, useCheckLimits, useClientInfo, type Account } from '../../lib/useConsoleData';
import { useNow } from '../../lib/useNow';
import SignInFile from './SignInFile';
import { useSignIn, type Session, type SignInRequest } from './useSignIn';
import { withArticle } from './words';

interface Props {
  open: boolean;
  /** The step in the address: '1' chooses, 'file' adds a file, else a provider's id. */
  step: string;
  /** Signs in to this account again. */
  again: Account | undefined;
  accounts: Account[];
  actions: AccountActions;
  onStep: (step: string) => void;
  onClose: () => void;
}

export default function AddAccountSheet({ open, step, again, accounts, actions, onStep, onClose }: Props) {
  const { signIn, start, cancel, paste } = useSignIn();
  const provider = open ? ADD_PROVIDERS.find((p) => p.id === step) : undefined;
  const [kind, setKind] = useState<'code' | 'link'>('code');
  const id = provider?.id;

  // Each provider starts by itself, unless it has to ask something first.
  useEffect(() => {
    if (!provider) return cancel();
    const first = provider.methods.includes('link') && (!isRemote || provider.methods.length === 1) ? 'link' : 'code';
    setKind(first);
    if (provider.kiroMethods || provider.takesProject) cancel();
    else void start({ provider, kind: first });
    // eslint-disable-next-line react-hooks/exhaustive-deps -- a new provider or account starts over; nothing else does
  }, [id, again?.file.name]);

  // The button that was pressed is often gone in the next step, and focus with it.
  const phase = `${step} ${signIn.at}`;
  useEffect(() => {
    if (open && document.activeElement === document.body) document.querySelector<HTMLElement>('.sheet .sheet-title')?.focus({ preventScroll: true });
  }, [open, phase]);

  const back = () => {
    cancel();
    if (again) onClose();
    // Kiro and Gemini ask something first, so that is one step back.
    else if (signIn.at === 'idle' || !(provider?.kiroMethods || provider?.takesProject)) onStep('1');
  };

  const label = provider?.label ?? '';
  const done = signIn.at === 'done' ? signIn : null;
  const added = done?.file ? accounts.find((a) => a.file.name === done.file) : undefined;
  const title = done
    ? again && done.file === again.file.name
      ? 'Signed in again'
      : done.known
        ? `${label} account renewed`
        : `${label} account added`
    : again
      ? `Sign in again to ${again.name}`
      : provider
        ? `Add ${withArticle(label)} account`
        : step === 'file'
          ? 'Add a sign-in file'
          : 'Add an account';

  const request = signIn.at === 'starting' || signIn.at === 'failed' ? signIn.request : signIn.at === 'waiting' ? signIn.session.request : null;
  const footer =
    provider && !done ? (
      <>
        <button className="btn btn-glass" onClick={back}>
          {signIn.at === 'idle' ? 'Back' : 'Cancel'}
        </button>
        {signIn.at === 'waiting' && (
          <button className="btn btn-ghost" onClick={() => void start(signIn.session.request)}>
            Get a new {signIn.session.request.kind}
          </button>
        )}
      </>
    ) : step === 'file' ? (
      <button className="btn btn-glass" onClick={() => onStep('1')}>
        Back
      </button>
    ) : undefined;

  return (
    <Sheet open={open} onRequestClose={onClose} title={title} tile={provider && <ProviderTile provider={provider.id} size={32} />} footer={footer}>
      {!provider && step !== 'file' && <Choose onStep={onStep} />}
      {step === 'file' && <SignInFile taken={accounts.map((a) => a.file.name)} />}
      {provider && done && (
        <Done
          key={done.file}
          label={label}
          account={added}
          again={again}
          known={done.known}
          actions={actions}
          onClose={onClose}
          onAnother={() => {
            cancel();
            onStep('1');
          }}
        />
      )}
      {provider && !done && (
        <>
          {provider.methods.length > 1 && (
            <Segmented
              label="How to sign in"
              value={kind}
              onChange={(next) => {
                setKind(next);
                void start({ provider, kind: next });
              }}
              options={[
                { id: 'code', label: 'Enter a code' },
                { id: 'link', label: 'Sign-in link' },
              ]}
            />
          )}
          {signIn.at === 'idle' && provider.kiroMethods && <KiroMethods methods={provider.kiroMethods} onPick={(kiro) => void start({ provider, kind: 'code', kiro })} />}
          {signIn.at === 'idle' && provider.takesProject && <GeminiProject onStart={(project) => void start({ provider, kind: 'link', project })} />}
          {signIn.at === 'starting' && (
            <p className="hint" role="status">
              Getting a sign-in {signIn.request.kind}
            </p>
          )}
          {signIn.at === 'waiting' && (signIn.session.request.kind === 'code' ? <CodeSteps session={signIn.session} /> : <LinkSteps key={signIn.session.state} session={signIn.session} paste={paste} />)}
          {signIn.at === 'failed' && request && (
            <Notice
              tone="bad"
              role="alert"
              action={
                <button className="btn btn-glass btn-sm" onClick={() => void start(request)}>
                  Get a new {request.kind}
                </button>
              }
            >
              {signIn.problem}
            </Notice>
          )}
        </>
      )}
    </Sheet>
  );
}

/* ------------------------------------------------------- 1. THE PROVIDER */

function Choice({ tile, name, line, onClick }: { tile: ReactNode; name: string; line: string; onClick: () => void }) {
  return (
    <button type="button" className="chip choice" onClick={onClick}>
      {tile}
      <span>
        <b>{name}</b>
        <span>{line}</span>
      </span>
      <Icon.ChevronRight />
    </button>
  );
}

function Choose({ onStep }: { onStep: (step: string) => void }) {
  const { data: client } = useClientInfo();
  const mac = client ? (client.app ?? (client.platform === 'darwin' ? 'mac' : 'none')) === 'mac' : false;
  return (
    <>
      <div className="choices" role="group" aria-label="Provider to sign in to">
        {ADD_PROVIDERS.map((p) => (
          <Choice key={p.id} tile={<ProviderTile provider={p.id} />} name={p.label} line={p.line} onClick={() => onStep(p.id)} />
        ))}
      </div>
      <div className="choices">
        <Link to="/keys" className="choice">
          <span className="choice-icon">
            <Icon.Key />
          </span>
          <span>
            <b>Use an API key</b>
            <span>For a provider you pay by use</span>
          </span>
          <Icon.ChevronRight />
        </Link>
        <button type="button" className="choice" onClick={() => onStep('file')}>
          <span className="choice-icon">
            <Icon.Upload />
          </span>
          <span>
            <b>Add a sign-in file</b>
            <span>From another computer with VibeRouter</span>
          </span>
          <Icon.ChevronRight />
        </button>
      </div>
      <section className="others" aria-label="Other providers">
        <h3>Other providers</h3>
        {client && <p className="hint">{mac ? 'Add these in the VibeRouter app, under Settings, Accounts.' : 'VibeRouter on this computer cannot use these yet.'}</p>}
        <ul className="tags">
          {OTHER_PROVIDERS.map((id) => (
            <li key={id}>
              <ProviderTile provider={id} size={20} />
              {providerMeta(id).label}
            </li>
          ))}
        </ul>
      </section>
    </>
  );
}

/* ------------------------------------------------------------- 2. THE WAY */

const KIRO_LINE: Record<KiroMethod['id'], string> = {
  google: 'Kiro plan bought with a Google account',
  github: 'Kiro plan bought with a GitHub account',
  aws: 'Free or paid with a personal AWS Builder ID',
  organization: 'IAM Identity Center, with a start URL',
};

function KiroMethods({ methods, onPick }: { methods: readonly KiroMethod[]; onPick: (kiro: NonNullable<SignInRequest['kiro']>) => void }) {
  const [organization, setOrganization] = useState(false);
  const [url, setUrl] = useState('');
  const [region, setRegion] = useState('us-east-1');
  const [problem, setProblem] = useState('');
  const field = useRef<HTMLInputElement>(null);
  useEffect(() => {
    if (organization) field.current?.focus();
  }, [organization]);

  if (!organization) {
    return (
      <>
        <p className="hint">Sign in the way you bought your plan.</p>
        <div className="choices" role="group" aria-label="How to sign in">
          {methods.map((m) => (
            <button key={m.id} type="button" className="choice" onClick={() => (m.id === 'organization' ? setOrganization(true) : onPick({ method: m.id }))}>
              <span>
                <b>{m.label}</b>
                <span>{KIRO_LINE[m.id]}</span>
              </span>
              <Icon.ChevronRight />
            </button>
          ))}
        </div>
      </>
    );
  }
  return (
    <form
      className="sheet-form"
      onSubmit={(e) => {
        e.preventDefault();
        if (!/^https:\/\/[^\s/]+\.[^\s/]+/i.test(url.trim())) return setProblem('Enter the full start URL, beginning with https://.');
        onPick({ method: 'organization', start_url: url.trim(), region: region.trim() || 'us-east-1' });
      }}
    >
      <div className="field">
        <label htmlFor="kiro-url">Start URL</label>
        <input
          ref={field}
          id="kiro-url"
          className="inp mono"
          inputMode="url"
          placeholder="https://acme.awsapps.com/start"
          value={url}
          aria-invalid={Boolean(problem) || undefined}
          aria-describedby="kiro-url-help"
          autoComplete="off"
          spellCheck={false}
          onChange={(e) => {
            setUrl(e.target.value);
            setProblem('');
          }}
        />
        <p id="kiro-url-help" className={problem ? 'field-problem' : 'hint'} role={problem ? 'alert' : undefined}>
          {problem || 'Your administrator has it. It is the page where you sign in to AWS.'}
        </p>
      </div>
      <div className="field">
        <label htmlFor="kiro-region">AWS region</label>
        <input id="kiro-region" className="inp mono" value={region} autoComplete="off" spellCheck={false} onChange={(e) => setRegion(e.target.value)} />
      </div>
      <div className="row">
        <button className="btn btn-primary">Get a code</button>
        <button type="button" className="btn btn-ghost" onClick={() => setOrganization(false)}>
          Other ways to sign in
        </button>
      </div>
    </form>
  );
}

function GeminiProject({ onStart }: { onStart: (project: string) => void }) {
  const [project, setProject] = useState('');
  return (
    <form
      className="sheet-form"
      onSubmit={(e) => {
        e.preventDefault();
        onStart(project.trim());
      }}
    >
      <div className="field">
        <label htmlFor="gemini-project">Google Cloud project</label>
        <input id="gemini-project" className="inp mono" value={project} autoComplete="off" spellCheck={false} aria-describedby="gemini-project-help" onChange={(e) => setProject(e.target.value)} />
        <p id="gemini-project-help" className="hint">
          Leave empty to use the default project.
        </p>
      </div>
      <button className="btn btn-primary">Get a sign-in link</button>
    </form>
  );
}

/* --------------------------------------------------------- 3. SIGNING IN */

function StepPart({ title, children }: { title: string; children: ReactNode }) {
  return (
    <section className="step" aria-label={title}>
      <h3>{title}</h3>
      {children}
    </section>
  );
}

const OpenLink = ({ url, primary }: { url: string; primary?: boolean }) => (
  <a className={`btn ${primary ? 'btn-primary' : 'btn-glass'}`} href={url} target="_blank" rel="noopener noreferrer">
    <Icon.External />
    Open
  </a>
);

/** Counts down for the eye every second, and for a screen reader once a minute. */
function Waiting({ session }: { session: Session }) {
  const now = useNow(1000);
  const { kind } = session.request;
  if (!session.expiresAt) {
    return (
      <p className="waiting" role="status">
        <Icon.Clock />
        Waiting for you to finish.
      </p>
    );
  }
  const left = session.expiresAt - now;
  const minutes = Math.ceil(left / 60_000);
  return (
    <p className="waiting">
      <Icon.Clock />
      <span aria-hidden>
        Waiting for you to finish. The {kind} works for <b>{clock(left)}</b> more.
      </span>
      <span className="sr-only" role="status">
        Waiting for you to finish. The {kind} works for {minutes <= 1 ? 'less than a minute' : `about ${minutes} minutes`} more.
      </span>
    </p>
  );
}

function CodeSteps({ session }: { session: Session }) {
  const { url, code, urlHasCode } = session;
  return (
    <>
      <StepPart title={code ? '1. Open this page and sign in' : 'Open this page and sign in'}>
        <div className="copybox">
          <span className="mono" title={url}>
            {url.replace(/^https:\/\//, '')}
          </span>
          <span>
            <CopyButton value={url} label="Copy link" text="Copy link" toastText="Link copied" className="btn btn-glass" />
            <OpenLink url={url} primary />
          </span>
        </div>
      </StepPart>
      {code && (
        <StepPart title={urlHasCode ? '2. Check that the page shows this code' : '2. Enter this code there'}>
          <div className="copybox">
            <span className="big-code" translate="no">
              {code}
            </span>
            <span>
              <CopyButton value={code} label="Copy code" text="Copy code" toastText="Code copied" className="btn btn-glass" />
            </span>
          </div>
        </StepPart>
      )}
      <div className="stack">
        <Waiting session={session} />
        <p className="hint">Use any browser on any device. Sign in with the account you want to add.</p>
      </div>
    </>
  );
}

function LinkSteps({ session, paste }: { session: Session; paste: (address: string) => Promise<string | null> }) {
  const { url, request } = session;
  const form = <PasteForm paste={paste} />;
  return (
    <>
      <StepPart title={isRemote ? '1. Open the sign-in link' : 'Open the sign-in link'}>
        <input className="inp mono" readOnly value={url} aria-label={`${request.provider.label} sign-in link`} onFocus={(e) => e.currentTarget.select()} />
        <div className="row">
          <CopyButton value={url} label="Copy link" text="Copy link" toastText="Sign-in link copied" className="btn btn-primary" />
          <OpenLink url={url} />
        </div>
        <p className="hint">Open it in the browser profile that is signed in to the account you want. The link works once{session.expiresAt ? '' : ', for about 5 minutes'}.</p>
      </StepPart>
      {isRemote ? (
        <StepPart title="2. Paste the address you end on">{form}</StepPart>
      ) : (
        <details className="disclosure elsewhere">
          <summary>
            <Icon.ChevronRight />
            Signed in on another computer?
          </summary>
          {form}
        </details>
      )}
      <Waiting session={session} />
    </>
  );
}

function PasteForm({ paste }: { paste: (address: string) => Promise<string | null> }) {
  const [address, setAddress] = useState('');
  const [state, setState] = useState<'idle' | 'sending' | 'sent'>('idle');
  const [problem, setProblem] = useState('');
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    if (state === 'sending' || !address.trim()) return;
    setState('sending');
    const wrong = await paste(address);
    setProblem(wrong ?? '');
    setState(wrong ? 'idle' : 'sent');
  };
  return (
    <form className="paste" onSubmit={(e) => void submit(e)}>
      <p className="hint" id="pasted-help">
        After you approve, the browser shows a page on localhost that does not load. That is expected. Copy its full address and paste it here.
      </p>
      <input
        id="pasted-callback"
        className="inp mono"
        aria-label="Address you ended on"
        aria-describedby="pasted-help"
        aria-invalid={Boolean(problem) || undefined}
        placeholder="http://localhost:…/…?state=…&code=…"
        value={address}
        autoComplete="off"
        spellCheck={false}
        onChange={(e) => {
          setAddress(e.target.value);
          setProblem('');
          setState('idle');
        }}
      />
      {problem && (
        <p className="field-problem" role="alert">
          {problem}
        </p>
      )}
      <div className="row">
        <button className={`btn ${isRemote ? 'btn-primary' : 'btn-glass'}`} disabled={!address.trim()} aria-disabled={state !== 'idle' || undefined}>
          Finish sign-in
        </button>
        {state === 'sent' && (
          <span className="hint" role="status">
            Address received. Saving the account.
          </span>
        )}
      </div>
    </form>
  );
}

/* --------------------------------------------------------------- 4. DONE */

function Done({ label, account, again, known, actions, onClose, onAnother }: { label: string; account: Account | undefined; again: Account | undefined; known: boolean; actions: AccountActions; onClose: () => void; onAnother: () => void }) {
  const { check } = useCheckLimits();
  const [name, setName] = useState('');
  const index = account?.file.auth_index;
  const checked = useRef(false);
  useEffect(() => {
    if (!index || checked.current) return;
    checked.current = true;
    // Its limits appear on the page by themselves; if this fails, the next check gets them.
    check(index).catch(() => undefined);
  }, [index, check]);

  const same = Boolean(again && account?.file.name === again.file.name);
  const finish = async (then: () => void) => {
    if (!account || !name.trim() || (await actions.rename(account.file, name))) then();
  };
  return (
    <form
      className="sheet-form"
      onSubmit={(e) => {
        e.preventDefault();
        void finish(onClose);
      }}
    >
      {account && (
        <p className="done-name" role="status">
          <Icon.Check />
          <span>
            <b>{account.name}</b>
            <span>{same || known ? 'Its sign-in is renewed, and everything else about it stays as it was.' : 'Tools can use it from now on.'}</span>
          </span>
        </p>
      )}
      {!account && <p role="status">The {label} sign-in is saved.</p>}
      {again && account && !same && (
        <Notice tone="warn" role="alert">
          You signed in as {account.name}, which {known ? 'was here already' : 'was added as a new account'}. {again.name} still needs you to sign in.
        </Notice>
      )}
      {account && !same && !known && (
        <div className="field">
          <label htmlFor="new-name">Name</label>
          <input id="new-name" className="inp" placeholder={account.name} maxLength={NAME_LIMIT} value={name} autoComplete="off" aria-describedby="new-name-help" onChange={(e) => setName(e.target.value)} />
          <p id="new-name-help" className="hint">
            Optional. For example Work or Personal, to tell accounts apart.
          </p>
        </div>
      )}
      <div className="row">
        <button className="btn btn-primary">Done</button>
        <button type="button" className="btn btn-glass" onClick={() => void finish(onAnother)}>
          Add another
        </button>
      </div>
    </form>
  );
}
