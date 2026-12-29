import 'package:argus/core/constants.dart';
import 'package:argus/core/providers/database_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

const _kScrapeDelayMs = 'scrape_delay_ms';
const _kThemeFlavor = 'theme_flavor';
const _kAccentColor = 'accent_color';
const _kPureBlack = 'pure_black';
const _kUseExternalPlayer = 'use_external_player';
const _kTvdbApiKey = 'tvdb_api_key';
const _kUseSimklMetadata = 'use_simkl_metadata';
const _kEnableOnlineMetadata = 'enable_online_metadata';
const _kAutoCheckUpdates = 'auto_check_updates';

const Set<String> _kFdroidInstallerPackages = {
  'org.fdroid.fdroid',
  'org.fdroid.basic',
  'org.fdroid.fdroid.privileged',
  'com.looker.droidify',
  'com.machiav3lli.fdroid',
};

bool isInstalledFromFdroid(PackageInfo packageInfo) {
  final store = packageInfo.installerStore?.trim().toLowerCase();
  return store != null && _kFdroidInstallerPackages.contains(store);
}

class AppSettings {
  final Duration scrapeDelay;
  final String themeFlavor;
  final String accentColor;
  final bool pureBlack;
  final bool useExternalPlayer;
  final String tvdbApiKey;
  final bool useSimklMetadata;
  final bool enableOnlineMetadata;
  final bool autoCheckUpdates;

  const AppSettings({
    this.scrapeDelay = kDefaultScrapeDelay,
    this.themeFlavor = 'system',
    this.accentColor = 'mauve',
    this.pureBlack = false,
    this.useExternalPlayer = false,
    this.tvdbApiKey = '',
    this.useSimklMetadata = false,
    this.enableOnlineMetadata = true,
    this.autoCheckUpdates = true,
  });

  bool get hasCustomTvdbKey => tvdbApiKey.trim().isNotEmpty;

  AppSettings copyWith({
    Duration? scrapeDelay,
    String? themeFlavor,
    String? accentColor,
    bool? pureBlack,
    bool? useExternalPlayer,
    String? tvdbApiKey,
    bool? useSimklMetadata,
    bool? enableOnlineMetadata,
    bool? autoCheckUpdates,
  }) {
    return AppSettings(
      scrapeDelay: scrapeDelay ?? this.scrapeDelay,
      themeFlavor: themeFlavor ?? this.themeFlavor,
      accentColor: accentColor ?? this.accentColor,
      pureBlack: pureBlack ?? this.pureBlack,
      useExternalPlayer: useExternalPlayer ?? this.useExternalPlayer,
      tvdbApiKey: tvdbApiKey ?? this.tvdbApiKey,
      useSimklMetadata: useSimklMetadata ?? this.useSimklMetadata,
      enableOnlineMetadata: enableOnlineMetadata ?? this.enableOnlineMetadata,
      autoCheckUpdates: autoCheckUpdates ?? this.autoCheckUpdates,
    );
  }
}

class SettingsNotifier extends Notifier<AppSettings> {
  @override
  AppSettings build() {
    final prefs = ref.read(sharedPreferencesProvider);
    final packageInfo = ref.read(packageInfoProvider);
    final defaultAutoCheckUpdates = !isInstalledFromFdroid(packageInfo);

    return AppSettings(
      scrapeDelay: Duration(
        milliseconds:
            prefs.getInt(_kScrapeDelayMs) ?? kDefaultScrapeDelay.inMilliseconds,
      ),
      themeFlavor: prefs.getString(_kThemeFlavor) ?? 'system',
      accentColor: prefs.getString(_kAccentColor) ?? 'mauve',
      pureBlack: prefs.getBool(_kPureBlack) ?? false,
      useExternalPlayer: prefs.getBool(_kUseExternalPlayer) ?? false,
      tvdbApiKey: prefs.getString(_kTvdbApiKey) ?? '',
      useSimklMetadata: prefs.getBool(_kUseSimklMetadata) ?? false,
      enableOnlineMetadata: prefs.getBool(_kEnableOnlineMetadata) ?? true,
      autoCheckUpdates:
          prefs.getBool(_kAutoCheckUpdates) ?? defaultAutoCheckUpdates,
    );
  }

  Future<void> setScrapeDelay(Duration value) async {
    final prefs = ref.read(sharedPreferencesProvider);
    await prefs.setInt(_kScrapeDelayMs, value.inMilliseconds);
    state = state.copyWith(scrapeDelay: value);
  }

  Future<void> setThemeFlavor(String flavor) async {
    final prefs = ref.read(sharedPreferencesProvider);
    await prefs.setString(_kThemeFlavor, flavor);
    state = state.copyWith(themeFlavor: flavor);
  }

  Future<void> setAccentColor(String accent) async {
    final prefs = ref.read(sharedPreferencesProvider);
    await prefs.setString(_kAccentColor, accent);
    state = state.copyWith(accentColor: accent);
  }

  Future<void> setPureBlack(bool value) async {
    final prefs = ref.read(sharedPreferencesProvider);
    await prefs.setBool(_kPureBlack, value);
    state = state.copyWith(pureBlack: value);
  }

  Future<void> setUseExternalPlayer(bool value) async {
    final prefs = ref.read(sharedPreferencesProvider);
    await prefs.setBool(_kUseExternalPlayer, value);
    state = state.copyWith(useExternalPlayer: value);
  }

  Future<void> setTvdbApiKey(String apiKey) async {
    final prefs = ref.read(sharedPreferencesProvider);
    final cleanKey = apiKey.trim();

    if (cleanKey.isEmpty) {
      await prefs.remove(_kTvdbApiKey);
      state = state.copyWith(tvdbApiKey: '');
    } else {
      await prefs.setString(_kTvdbApiKey, cleanKey);
      state = state.copyWith(tvdbApiKey: cleanKey);
    }
  }

  Future<void> clearTvdbApiKey() async {
    final prefs = ref.read(sharedPreferencesProvider);
    await prefs.remove(_kTvdbApiKey);
    state = state.copyWith(tvdbApiKey: '');
  }

  Future<void> setUseSimklMetadata(bool value) async {
    final prefs = ref.read(sharedPreferencesProvider);
    await prefs.setBool(_kUseSimklMetadata, value);
    state = state.copyWith(useSimklMetadata: value);
  }

  Future<void> setEnableOnlineMetadata(bool value) async {
    final prefs = ref.read(sharedPreferencesProvider);
    await prefs.setBool(_kEnableOnlineMetadata, value);
    state = state.copyWith(enableOnlineMetadata: value);
  }

  Future<void> setAutoCheckUpdates(bool value) async {
    final prefs = ref.read(sharedPreferencesProvider);
    await prefs.setBool(_kAutoCheckUpdates, value);
    state = state.copyWith(autoCheckUpdates: value);
  }
}

final settingsProvider = NotifierProvider<SettingsNotifier, AppSettings>(
  SettingsNotifier.new,
);
