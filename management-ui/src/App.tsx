/* App — the gate until there is a session, then the routed console. */
import { RouterProvider } from 'react-router-dom';
import { useAuth } from './context/AuthContext';
import LoginGate from './components/LoginGate';
import { router } from './router';

export default function App() {
  const { phase } = useAuth();
  return phase === 'ready' ? <RouterProvider router={router} /> : <LoginGate />;
}
