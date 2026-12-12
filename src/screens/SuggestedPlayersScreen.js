// Suggested players — "Players near you" right after sign-up, and
// "Try someone else" when a play request goes unanswered.
//
// Params (all optional):
//   sport       which sport to match on (defaults to the selected sport)
//   playerIds   exact players to show (the server's picks for an expired request)
//   excludeIds  players to leave out (e.g. the one who didn't reply)
//   subtitle    line under the title
//   mode        'first' (after sign-up) | 'retry' (try someone else)

import React, { useEffect, useState } from 'react';
import { View, Text, StyleSheet, ScrollView, Pressable, ActivityIndicator, Share } from 'react-native';
import { SafeAreaView } from 'react-native-safe-area-context';
import { Ionicons } from '@expo/vector-icons';

import PlayersNearYou from '../components/PlayersNearYou';
import { AppButton, EmptyState } from '../components/ui';
import * as api from '../lib/api';
import { SPORTS, ratingValue } from '../lib/ratings';
import { APP_STORE_URL, withAppLink } from '../lib/appLinks';
import { useSport } from '../context/SportContext';
import { useLocation } from '../context/LocationContext';
import { useAuth } from '../context/AuthContext';
import { colors, fonts, spacing } from '../theme';

export default function SuggestedPlayersScreen({ route, navigation }) {
  const params = route.params || {};
  const { sport: selectedSport } = useSport();
  const sport = params.sport && SPORTS[params.sport] ? params.sport : selectedSport;
  const { activeCoords } = useLocation();
  const { profile } = useAuth();
  const myRating = ratingValue(profile, sport);
  const retry = params.mode === 'retry' || Boolean(params.playerIds?.length || params.excludeIds?.length);

  const [players, setPlayers] = useState(null); // null while loading
  const idsKey = (params.playerIds || []).join(',');
  const excludeKey = (params.excludeIds || []).join(',');

  useEffect(() => {
    let active = true;
    setPlayers(null);
    api
      .suggestPlayers({
        sport,
        lat: activeCoords?.lat ?? null,
        lng: activeCoords?.lng ?? null,
        myRating,
        playerIds: params.playerIds || [],
        excludeIds: params.excludeIds || [],
      })
      .then((list) => active && setPlayers(list || []))
      .catch(() => active && setPlayers([]));
    return () => {
      active = false;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [sport, activeCoords?.lat, activeCoords?.lng, myRating, idsKey, excludeKey]);

  const sportWord = SPORTS[sport].label.toLowerCase();
  const subtitle =
    params.subtitle ||
    (retry
      ? `Other ${sportWord} players near you at a similar level.`
      : `Good ${sportWord} matches close to you. Say hi — one tap sends a friendly “Want to hit this week?”`);

  function goTab(screen) {
    navigation.navigate('Main', { screen });
  }

  function invite() {
    Share.share({
      message: withAppLink(
        "I'm on Hit — the app for finding tennis & pickleball players nearby. Come join me!"
      ),
      url: APP_STORE_URL,
    }).catch(() => {});
  }

  return (
    <SafeAreaView style={styles.safe} edges={['top', 'bottom']}>
      <View style={styles.topBar}>
        <Pressable onPress={() => navigation.goBack()} hitSlop={12} style={styles.close}>
          <Ionicons name="close" size={26} color={colors.navy} />
        </Pressable>
      </View>

      <ScrollView contentContainerStyle={styles.content} showsVerticalScrollIndicator={false}>
        <Text style={styles.kicker}>{retry ? 'Try someone else' : 'Your first move'}</Text>
        <Text style={styles.title}>Players near you</Text>
        <Text style={styles.subtitle}>{subtitle}</Text>

        {players === null ? (
          <View style={styles.loading}>
            <ActivityIndicator color={colors.blue} />
          </View>
        ) : players.length ? (
          <>
            <PlayersNearYou
              layout="list"
              players={players}
              sport={sport}
              onOpenPlayer={(p) => navigation.navigate('PlayerProfile', { player: p })}
            />
            <AppButton
              title="Browse everyone nearby"
              variant="secondary"
              onPress={() => goTab('Browse')}
              style={{ marginTop: spacing.sm }}
            />
          </>
        ) : !activeCoords && !params.playerIds?.length ? (
          <EmptyState
            icon="location-outline"
            title="Set your location"
            subtitle="Choose your city on Browse to see players near you."
            action="Go to Browse"
            onAction={() => goTab('Browse')}
          />
        ) : (
          <EmptyState
            icon="megaphone-outline"
            title="Nobody new nearby yet"
            subtitle={`Post when you want to play on the Court Board — ${sportWord} players near you will see it.`}
            action="Post on the Court Board"
            onAction={() => goTab('CourtBoard')}
            secondaryAction="Invite a friend"
            onSecondaryAction={invite}
          />
        )}
      </ScrollView>
    </SafeAreaView>
  );
}

const styles = StyleSheet.create({
  safe: { flex: 1, backgroundColor: colors.bg },
  topBar: { flexDirection: 'row', justifyContent: 'flex-end', paddingHorizontal: spacing.lg, paddingTop: spacing.sm },
  close: { padding: 4 },
  content: { paddingHorizontal: spacing.xl, paddingBottom: spacing.xxl },
  kicker: { fontFamily: fonts.bodySemiBold, fontSize: 13, color: colors.blue, marginBottom: 4 },
  title: { fontFamily: fonts.serif, fontSize: 30, color: colors.navy },
  subtitle: {
    fontFamily: fonts.body,
    fontSize: 15,
    lineHeight: 22,
    color: colors.slate600,
    marginTop: spacing.sm,
    marginBottom: spacing.xl,
  },
  loading: { paddingVertical: 60, alignItems: 'center' },
});
