// A navigation handle usable outside screens (push-notification taps).
import { createNavigationContainerRef } from '@react-navigation/native';

export const navigationRef = createNavigationContainerRef();

// True once the signed-in part of the app (the Main tabs) is mounted.
function signedInAppReady() {
  if (!navigationRef.isReady()) return false;
  const state = navigationRef.getRootState();
  return Boolean(state?.routeNames?.includes('Main'));
}

// Run `fn` as soon as the signed-in app is on screen. A notification tapped
// while the app was closed arrives before the session is restored and the
// navigator is mounted, so wait for that — giving up after ~20 seconds.
export function whenSignedInAppReady(fn) {
  let tries = 0;
  const attempt = () => {
    if (signedInAppReady()) {
      fn();
      return;
    }
    tries += 1;
    if (tries < 80) setTimeout(attempt, 250);
  };
  attempt();
}

export function navigate(name, params) {
  if (navigationRef.isReady()) navigationRef.navigate(name, params);
}
