// "Players near you" — a few good matches, each with a one-tap
// "Want to hit this week?" that sends a ready-made play request.
//
// layout="tiles": a compact horizontal strip (top of Browse).
// layout="list":  full-width rows (the Suggested players screen).

import React, { useState } from 'react';
import { View, Text, StyleSheet, Pressable, ScrollView, ActivityIndicator, Alert } from 'react-native';
import { Ionicons } from '@expo/vector-icons';

import { Avatar } from './ui';
import SportIcon from './SportIcon';
import * as api from '../lib/api';
import { ratingLabel } from '../lib/ratings';
import { firstName, displayName } from '../lib/profile';
import { colors, fonts, spacing, radius, shadow } from '../theme';

// Sends the one-tap request and remembers who's been asked on this screen.
function useQuickAsk({ sport, onSent }) {
  const [state, setState] = useState({}); // player id → 'sending' | 'sent'

  async function ask(player) {
    if (state[player.id]) return;
    setState((s) => ({ ...s, [player.id]: 'sending' }));
    const res = await api.sendMatchRequest(player.id, api.quickHitMessage(player), sport);
    if (!res.ok) {
      setState((s) => {
        const next = { ...s };
        delete next[player.id];
        return next;
      });
      Alert.alert("Couldn't send", api.refusalMessage(res.error) || 'Please try again in a moment.');
      return;
    }
    setState((s) => ({ ...s, [player.id]: 'sent' }));
    onSent?.(player);
  }

  return { statusOf: (id) => state[id], ask };
}

function metaLine(player, sport) {
  const level = ratingLabel(player, sport);
  const bits = [level ? `Level ${level}` : 'Level not set'];
  if (player.distance != null) bits.push(`${Math.max(1, Math.round(player.distance))} mi`);
  else if (player.city) bits.push(player.city);
  return bits.join(' · ');
}

function AskButton({ status, onPress, compact }) {
  if (status === 'sent') {
    return (
      <View style={[styles.askBtn, styles.askSent, compact && styles.askCompact]}>
        <Ionicons name="checkmark-circle" size={16} color={colors.green} />
        <Text style={[styles.askText, { color: colors.green }]}>Request sent</Text>
      </View>
    );
  }
  return (
    <Pressable
      onPress={onPress}
      disabled={status === 'sending'}
      style={({ pressed }) => [styles.askBtn, compact && styles.askCompact, pressed && { opacity: 0.85 }]}
    >
      {status === 'sending' ? (
        <ActivityIndicator size="small" color={colors.white} />
      ) : (
        <Text style={[styles.askText, { color: colors.white }]} numberOfLines={2}>
          Want to hit this week?
        </Text>
      )}
    </Pressable>
  );
}

export default function PlayersNearYou({
  players = [],
  sport,
  layout = 'tiles',
  title = 'Players near you',
  subtitle = 'One tap sends a friendly “Want to hit this week?”',
  onOpenPlayer,
  onSent,
  style,
}) {
  const { statusOf, ask } = useQuickAsk({ sport, onSent });
  if (!players.length) return null;

  if (layout === 'list') {
    return (
      <View style={style}>
        {players.map((p) => (
          <View key={p.id} style={styles.row}>
            <Pressable style={styles.rowTop} onPress={() => onOpenPlayer?.(p)}>
              <Avatar uri={p.avatar} size={52} verified={p.verified} />
              <View style={{ flex: 1 }}>
                <Text style={styles.rowName} numberOfLines={1}>{displayName(p)}</Text>
                <View style={styles.metaRow}>
                  <SportIcon sport={sport} size={13} color={colors.slate500} />
                  <Text style={styles.meta} numberOfLines={1}>{metaLine(p, sport)}</Text>
                </View>
              </View>
              <Ionicons name="chevron-forward" size={18} color={colors.slate300} />
            </Pressable>
            <AskButton status={statusOf(p.id)} onPress={() => ask(p)} />
          </View>
        ))}
      </View>
    );
  }

  return (
    <View style={[styles.card, style]}>
      <View style={styles.cardHead}>
        <View style={styles.cardIcon}>
          <SportIcon sport={sport} size={16} color={colors.blue} />
        </View>
        <View style={{ flex: 1 }}>
          <Text style={styles.cardTitle}>{title}</Text>
          {subtitle ? <Text style={styles.cardSub}>{subtitle}</Text> : null}
        </View>
      </View>
      <ScrollView horizontal showsHorizontalScrollIndicator={false} contentContainerStyle={styles.tiles}>
        {players.map((p) => (
          <View key={p.id} style={styles.tile}>
            <Pressable style={styles.tileTop} onPress={() => onOpenPlayer?.(p)}>
              <Avatar uri={p.avatar} size={56} verified={p.verified} />
              <Text style={styles.tileName} numberOfLines={1}>{firstName(p)}</Text>
              <Text style={styles.tileMeta} numberOfLines={1}>{metaLine(p, sport)}</Text>
            </Pressable>
            <AskButton compact status={statusOf(p.id)} onPress={() => ask(p)} />
          </View>
        ))}
      </ScrollView>
    </View>
  );
}

const styles = StyleSheet.create({
  card: {
    backgroundColor: colors.white,
    borderRadius: radius.lg,
    borderWidth: 1,
    borderColor: colors.border,
    paddingTop: spacing.lg,
    paddingBottom: spacing.md,
    marginBottom: spacing.lg,
    ...shadow.card,
  },
  cardHead: { flexDirection: 'row', gap: spacing.md, paddingHorizontal: spacing.lg, marginBottom: spacing.md },
  cardIcon: {
    width: 34,
    height: 34,
    borderRadius: 17,
    backgroundColor: colors.blueTint,
    alignItems: 'center',
    justifyContent: 'center',
  },
  cardTitle: { fontFamily: fonts.serif, fontSize: 20, color: colors.navy },
  cardSub: { fontFamily: fonts.body, fontSize: 13, color: colors.slate500, marginTop: 2 },
  tiles: { paddingHorizontal: spacing.lg, gap: spacing.md },
  tile: {
    width: 150,
    borderRadius: radius.md,
    backgroundColor: colors.bg,
    borderWidth: 1,
    borderColor: colors.border,
    padding: spacing.md,
    alignItems: 'center',
  },
  tileTop: { alignItems: 'center', alignSelf: 'stretch' },
  tileName: { fontFamily: fonts.bodyBold, fontSize: 15, color: colors.navy, marginTop: spacing.sm },
  tileMeta: { fontFamily: fonts.body, fontSize: 12, color: colors.slate500, marginTop: 2, marginBottom: spacing.sm },

  row: {
    backgroundColor: colors.white,
    borderRadius: radius.lg,
    borderWidth: 1,
    borderColor: colors.border,
    padding: spacing.lg,
    marginBottom: spacing.md,
    ...shadow.card,
  },
  rowTop: { flexDirection: 'row', alignItems: 'center', gap: spacing.md, marginBottom: spacing.md },
  rowName: { fontFamily: fonts.bodyBold, fontSize: 16, color: colors.navy },
  metaRow: { flexDirection: 'row', alignItems: 'center', gap: 5, marginTop: 3 },
  meta: { fontFamily: fonts.body, fontSize: 13, color: colors.slate500, flexShrink: 1 },

  askBtn: {
    height: 44,
    borderRadius: radius.md,
    backgroundColor: colors.blue,
    alignItems: 'center',
    justifyContent: 'center',
    flexDirection: 'row',
    gap: 6,
    paddingHorizontal: spacing.md,
    alignSelf: 'stretch',
  },
  askCompact: { height: 46, paddingHorizontal: spacing.sm },
  askSent: { backgroundColor: colors.greenLight },
  askText: { fontFamily: fonts.bodySemiBold, fontSize: 13, textAlign: 'center' },
});
