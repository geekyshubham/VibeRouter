/* Switch — an accessible on/off toggle (role="switch"). `busy` ignores presses
   while a change is being saved but keeps keyboard focus, which `disabled`
   would drop. */
export default function Switch({
  checked,
  onChange,
  label,
  busy,
  disabled,
}: {
  checked: boolean;
  onChange: (next: boolean) => void;
  label: string;
  busy?: boolean;
  /** Cannot be used at all, for example while its provider is off. */
  disabled?: boolean;
}) {
  return (
    <button
      type="button"
      className="switch"
      role="switch"
      aria-checked={checked}
      aria-label={label}
      aria-disabled={busy || undefined}
      disabled={disabled}
      onClick={() => !busy && onChange(!checked)}
    />
  );
}
