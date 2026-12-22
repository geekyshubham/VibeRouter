/* ============================================================================
   session — the one-time sign-in ticket in the address (#ticket=…). It is read
   and removed from the address and history before the router or anything else
   looks at the URL, so it never shows up in a bookmark or the back button.
   This module must stay the first import in main.tsx.
   ========================================================================== */

function takeTicket(): string | null {
  const match = /^#\/?ticket=([^&]*)/.exec(location.hash);
  if (!match) return null;
  history.replaceState(null, '', `${location.pathname}${location.search}#/overview`);
  try {
    return decodeURIComponent(match[1]) || null;
  } catch {
    return null;
  }
}

let ticket = takeTicket();
let onTicket: () => void = () => {};

// VibeRouter may reuse a tab that is already open, which changes only the hash.
window.addEventListener('popstate', () => {
  const next = takeTicket();
  if (!next) return;
  ticket = next;
  onTicket();
});

export const pendingTicket = {
  get: () => ticket,
  /** A ticket works once, so it is dropped as soon as the backend has answered. */
  clear: () => {
    ticket = null;
  },
  onArrival: (fn: () => void) => {
    onTicket = fn;
  },
};
