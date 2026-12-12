// Updates the signed-in user's private "last seen" time when the app opens
// and whenever it comes back to the foreground — at most every 15 minutes.
import { useEffect, useRef } from 'react';
import { AppState } from 'react-native';
import * as api from './api';

const EVERY_MS = 15 * 60 * 1000;

export default function useLastSeen(enabled) {
  const lastRef = useRef(0);

  useEffect(() => {
    if (!enabled) return undefined;
    lastRef.current = 0; // a new sign-in counts straight away

    const touch = () => {
      const now = Date.now();
      if (now - lastRef.current < EVERY_MS) return;
      lastRef.current = now;
      api.touchLastSeen();
    };

    touch();
    const sub = AppState.addEventListener('change', (state) => {
      if (state === 'active') touch();
    });
    return () => sub.remove();
  }, [enabled]);
}
