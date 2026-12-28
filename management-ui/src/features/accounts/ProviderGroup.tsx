/* ProviderGroup — one provider as a line: its tile is the terminus and every
   account a stop on it. The switch in the header is for the provider as a whole;
   the accounts keep their own. */
import type { CSSProperties } from 'react';
import { useNavigate } from 'react-router-dom';
import Menu, { type MenuItem } from '../../components/Menu';
import Panel from '../../components/Panel';
import ProviderTile from '../../components/ProviderTile';
import Switch from '../../components/Switch';
import Icon from '../../lib/icons';
import { addAccountPath, PROVIDER_KEYS_PATH } from '../../lib/links';
import { addProviderFor, providerColor } from '../../lib/providers';
import type { ServiceStatus } from '../../lib/types';
import type { AccountActions } from '../../lib/useAccountActions';
import type { Account } from '../../lib/useConsoleData';
import AccountRow from './AccountRow';
import type { Group } from './order';
import ServiceState from './ServiceState';
import { providerIds } from './words';

interface Props {
  group: Group;
  actions: AccountActions;
  service: ServiceStatus | undefined;
  limits: boolean;
  phone: boolean;
  /** This backend can switch a provider off as a whole. */
  switchable: boolean;
  /** The Mac app shows the same switch. */
  onMac: boolean;
  onOpen: (a: Account, rename?: boolean) => void;
}

export default function ProviderGroup({ group, actions, service, limits, phone, switchable, onMac, onOpen }: Props) {
  const navigate = useNavigate();
  const { provider, all, shown } = group;
  const { label } = provider;
  const off = all.every((a) => a.providerOff);
  const files = all.map((a) => a.file);
  const add = addProviderFor(provider.key);
  const setProvider = (on: boolean) => void actions.setProviderDisabled(label, providerIds(all), !on);

  const keys = all.every((a) => a.isKey);
  const manageKeys: MenuItem = { label: 'Manage keys and models', icon: Icon.Key, onSelect: () => navigate(PROVIDER_KEYS_PATH) };
  const items: (MenuItem | false | undefined)[] = [
    add && { label: `Add another ${label} account`, icon: Icon.Plus, onSelect: () => navigate(addAccountPath(add.id)) },
    { label: 'Turn all accounts on', icon: Icon.Check, disabled: off || files.every((f) => !f.disabled), onSelect: () => void actions.setAll(label, files, false) },
    { label: 'Turn all accounts off', icon: Icon.X, disabled: off || files.every((f) => f.disabled), onSelect: () => void actions.setAll(label, files, true) },
    switchable && onMac && { label: `Turn ${label} ${off ? 'on' : 'off'}`, icon: Icon.Plug, reason: 'Also switched in the app, under Settings, Accounts.', onSelect: () => setProvider(off) },
  ];

  return (
    <Panel flush label={label} className={`acct-group ${off ? 'is-off' : ''} ${limits ? '' : 'no-limits'}`}>
      <div style={{ '--p': providerColor(provider.key) } as CSSProperties}>
        <header className="acct-head">
          <ProviderTile provider={provider.key} size={32} />
          <h2>{label}</h2>
          <ServiceState service={service} />
          <Menu label={`More for ${label}`} items={keys ? [manageKeys] : items.filter((i): i is MenuItem => Boolean(i))} />
          {switchable && <Switch checked={!off} onChange={setProvider} label={`Use ${label}`} busy={actions.busy.has(`provider:${label}`)} />}
        </header>
        {off && <p className="acct-offnote">Off. Its {keys ? 'keys' : 'accounts'} and models are not used.</p>}
        <ul className="acct-rows">
          {shown.map((a) => (
            <AccountRow
              key={a.file.name}
              account={a}
              actions={actions}
              limits={limits}
              phone={phone}
              onOpen={() => onOpen(a)}
              onRename={() => onOpen(a, true)}
              onSignIn={(path) => navigate(path)}
            />
          ))}
        </ul>
      </div>
    </Panel>
  );
}
