import 'dart:async';

import 'package:app_tracking_transparency/app_tracking_transparency.dart';
import 'package:flutter/foundation.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';

import '../../core/app_config.dart';

/// Google AdMob service wired for Apple App Store & AdMob Policy compliance:
/// - Requests iOS ATT permission cleanly after first frame (falls back to
///   non-personalized ads if denied)
/// - Requests GDPR/UMP consent before initializing MobileAds
/// - Non-intrusive Home banner ad & frequency-capped Interstitial Ads shown
///   ONLY at natural post-drill breaks (never on cold launch, never mid-drill)
class AdMobService extends ChangeNotifier {
  AdMobService();

  bool _initialized = false;
  bool get initialized => _initialized;

  bool _nonPersonalizedAds = true;
  bool get nonPersonalizedAds => _nonPersonalizedAds;

  bool _privacyOptionsRequired = false;
  bool get privacyOptionsRequired => _privacyOptionsRequired;

  // Interstitial ad state & frequency cap
  InterstitialAd? _interstitialAd;
  bool _interstitialLoading = false;
  bool _interstitialShowing = false;
  int _completedActivitiesSinceInterstitial = 0;
  DateTime? _lastInterstitialShownAt;

  bool get isSupportedPlatform =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android);

  AdRequest buildAdRequest() =>
      AdRequest(nonPersonalizedAds: _nonPersonalizedAds);

  /// Initializes ATT, UMP consent, Google Mobile Ads SDK, and preloads ads.
  Future<void> initialize() async {
    if (_initialized) return;
    if (!isSupportedPlatform) {
      notifyListeners();
      return;
    }

    try {
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        final status =
            await AppTrackingTransparency.trackingAuthorizationStatus;
        if (status == TrackingStatus.notDetermined) {
          final result =
              await AppTrackingTransparency.requestTrackingAuthorization();
          _nonPersonalizedAds = result != TrackingStatus.authorized;
        } else {
          _nonPersonalizedAds = status != TrackingStatus.authorized;
        }
      } else {
        _nonPersonalizedAds = false;
      }
    } catch (_) {
      _nonPersonalizedAds = true;
    }

    try {
      final completer = Completer<void>();
      final params = ConsentRequestParameters();
      ConsentInformation.instance.requestConsentInfoUpdate(
        params,
        () async {
          try {
            ConsentForm.loadAndShowConsentFormIfRequired((FormError? _) async {
              await _refreshPrivacyOptionsFlag();
              if (!completer.isCompleted) completer.complete();
            });
          } catch (_) {
            if (!completer.isCompleted) completer.complete();
          }
        },
        (FormError _) {
          if (!completer.isCompleted) completer.complete();
        },
      );
      await completer.future.timeout(
        const Duration(seconds: 6),
        onTimeout: () {},
      );
    } catch (_) {
      // Proceed gracefully if UMP cannot reach network.
    }

    try {
      await MobileAds.instance.initialize();
      _initialized = true;
      notifyListeners();
      await loadInterstitialAd();
    } catch (_) {
      notifyListeners();
    }
  }

  Future<void> _refreshPrivacyOptionsFlag() async {
    try {
      final status = await ConsentInformation.instance
          .getPrivacyOptionsRequirementStatus();
      _privacyOptionsRequired =
          status == PrivacyOptionsRequirementStatus.required;
      notifyListeners();
    } catch (_) {}
  }

  Future<void> showPrivacyOptionsForm() async {
    if (!isSupportedPlatform) return;
    try {
      ConsentForm.showPrivacyOptionsForm((FormError? _) {
        _refreshPrivacyOptionsFlag();
      });
    } catch (_) {}
  }

  // -------------------------
  // INTERSTITIAL ADS
  // -------------------------

  Future<void> loadInterstitialAd() async {
    if (!isSupportedPlatform ||
        _interstitialLoading ||
        _interstitialAd != null) {
      return;
    }
    _interstitialLoading = true;
    try {
      await InterstitialAd.load(
        adUnitId: AppConfig.interstitialAdUnitId,
        request: buildAdRequest(),
        adLoadCallback: InterstitialAdLoadCallback(
          onAdLoaded: (InterstitialAd ad) {
            _interstitialAd = ad;
            _interstitialLoading = false;
          },
          onAdFailedToLoad: (LoadAdError _) {
            _interstitialAd = null;
            _interstitialLoading = false;
          },
        ),
      );
    } catch (_) {
      _interstitialAd = null;
      _interstitialLoading = false;
    }
  }

  bool _isInterstitialIntervalElapsed() {
    final last = _lastInterstitialShownAt;
    if (last == null) return true;
    return DateTime.now().difference(last) >= AppConfig.interstitialMinInterval;
  }

  /// Call ONLY at a natural post-session break (e.g., exiting or replaying
  /// after a completed Aim Drill or HUD Playground).
  /// Respects session-count & time frequency caps and never blocks navigation.
  Future<void> recordCompletedActivityAndMaybeShowInterstitial() async {
    if (!isSupportedPlatform || !_initialized) return;
    if (_interstitialShowing) return;

    _completedActivitiesSinceInterstitial++;
    final meetsCountCap =
        _completedActivitiesSinceInterstitial >=
        AppConfig.completedSessionsPerInterstitial;
    if (!meetsCountCap || !_isInterstitialIntervalElapsed()) {
      if (_interstitialAd == null) {
        loadInterstitialAd();
      }
      return;
    }

    final ad = _interstitialAd;
    if (ad == null) {
      loadInterstitialAd();
      return;
    }

    final completer = Completer<void>();
    _interstitialShowing = true;
    _interstitialAd = null;

    ad.fullScreenContentCallback = FullScreenContentCallback(
      onAdShowedFullScreenContent: (_) {
        _completedActivitiesSinceInterstitial = 0;
        _lastInterstitialShownAt = DateTime.now();
      },
      onAdDismissedFullScreenContent: (InterstitialAd dismissedAd) {
        dismissedAd.dispose();
        _interstitialShowing = false;
        loadInterstitialAd();
        if (!completer.isCompleted) completer.complete();
      },
      onAdFailedToShowFullScreenContent: (InterstitialAd failedAd, AdError _) {
        failedAd.dispose();
        _interstitialShowing = false;
        loadInterstitialAd();
        if (!completer.isCompleted) completer.complete();
      },
    );

    try {
      await ad.show();
    } catch (_) {
      _interstitialShowing = false;
      if (!completer.isCompleted) completer.complete();
    }

    await completer.future;
  }

  @override
  void dispose() {
    _interstitialAd?.dispose();
    super.dispose();
  }
}
