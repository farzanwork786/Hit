// Push notification context.
// Requests permissions on first login, stores the push token, and sets up
// foreground + tap listeners. Exposes a badge count that increments on receive.
// Tapping a notification opens the screen it's about (see notificationRouting),
// including one tapped while the app was closed.

import React, { createContext, useContext, useEffect, useRef, useState } from 'react';
import * as Notifications from 'expo-notifications';
import { registerForPushNotifications } from '../lib/notifications';
import { handleNotificationTap } from '../lib/notificationRouting';
import { useAuth } from './AuthContext';
import * as api from '../lib/api';

const PushContext = createContext({ pushToken: null, badge: 0, clearBadge: () => {} });

export function PushProvider({ children }) {
  const { isAuthenticated } = useAuth();
  const [pushToken, setPushToken] = useState(null);
  const [badge, setBadge] = useState(0);
  const receivedRef = useRef(null);
  const responseRef = useRef(null);
  const handledRef = useRef(new Set()); // taps already routed, by notification id

  useEffect(() => {
    if (!isAuthenticated) return;

    registerForPushNotifications().then((token) => {
      setPushToken(token);
      // Persist the Expo push token so the backend trigger can target this
      // device when someone messages or sends this user a play request.
      if (token) api.savePushToken(token);
    });

    // Badge bump whenever a notification arrives while the app is open.
    receivedRef.current = Notifications.addNotificationReceivedListener(() => {
      setBadge((b) => b + 1);
    });

    // User tapped a notification — open the screen it's about, once.
    const route = (response) => {
      const id = response?.notification?.request?.identifier;
      if (!response || (id && handledRef.current.has(id))) return;
      if (id) handledRef.current.add(id);
      handleNotificationTap(response.notification.request.content.data);
    };
    responseRef.current = Notifications.addNotificationResponseReceivedListener(route);

    // A tap that launched the app from closed happened before this listener
    // existed — pick it up here.
    Notifications.getLastNotificationResponseAsync()
      .then((response) => {
        route(response);
        Notifications.clearLastNotificationResponseAsync?.().catch(() => {});
      })
      .catch(() => {});

    return () => {
      receivedRef.current?.remove();
      responseRef.current?.remove();
    };
  }, [isAuthenticated]);

  return (
    <PushContext.Provider value={{ pushToken, badge, clearBadge: () => setBadge(0) }}>
      {children}
    </PushContext.Provider>
  );
}

export const usePush = () => useContext(PushContext);
