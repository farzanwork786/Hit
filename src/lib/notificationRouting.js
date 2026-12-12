// Where a tapped push notification (or a row in Notifications) should take
// the user. The server puts { type, playerId, … } in every push's data:
//   message         → that chat
//   hit             → the chat with that person (older pushes: Messages)
//   match_request   → Messages › Requests (new requests and reminders)
//   new_player      → the new player's profile
//   request_expired → "Try someone else" suggestions
//   hit_reminder    → Court Board (My Hits lives there)
//   anything else   → Notifications
import * as api from './api';
import { navigate, whenSignedInAppReady } from '../navigation/navigationRef';

// The full profile (so headers show a name and photo straight away), or a
// bare { id } that the screen fills in itself.
async function loadPlayer(id) {
  if (!id) return null;
  try {
    return (await api.getProfile(id)) || { id };
  } catch {
    return { id };
  }
}

export function suggestionsParams(data = {}) {
  return {
    sport: data.sport || null,
    playerIds: data.playerIds || data.suggestions || [],
    excludeIds: data.ghostId ? [data.ghostId] : [],
    subtitle: data.ghostName
      ? `${data.ghostName.split(' ')[0]} didn't reply. These players are near you too.`
      : null,
  };
}

export async function openNotificationTarget(data = {}) {
  const type = data?.type;
  switch (type) {
    case 'message':
    case 'hit': {
      const player = await loadPlayer(data.playerId);
      if (player) navigate('ChatDetail', { player, chatId: data.conversationId || undefined });
      else navigate('Main', { screen: 'Messages' });
      return;
    }
    case 'match_request':
      navigate('Main', { screen: 'Messages', params: { tab: 'requests' } });
      return;
    case 'new_player': {
      const player = await loadPlayer(data.playerId);
      if (player) navigate('PlayerProfile', { player });
      else navigate('Notifications');
      return;
    }
    case 'request_expired':
      navigate('SuggestedPlayers', suggestionsParams(data));
      return;
    case 'hit_reminder':
      navigate('Main', { screen: 'CourtBoard' });
      return;
    default:
      navigate('Notifications');
  }
}

// Entry point for push taps: waits for the signed-in app, then routes.
export function handleNotificationTap(data) {
  whenSignedInAppReady(() => {
    openNotificationTarget(data || {});
  });
}
