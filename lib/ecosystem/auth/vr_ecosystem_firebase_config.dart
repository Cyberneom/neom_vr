import 'package:firebase_core/firebase_core.dart';

/// Explicit backend selection. Importing this file never initializes Firebase.
/// No Open Neom application defaults or native auto-discovery are used unless
/// explicitly passed via [VrEcosystemFirebaseConfig.fromFirebaseOptions] or
/// [VrEcosystemFirebaseConfig.fromEnvironmentOrOptions].
class VrEcosystemFirebaseConfig {
  const VrEcosystemFirebaseConfig({
    required this.apiKey,
    required this.appId,
    required this.messagingSenderId,
    required this.projectId,
    this.authDomain,
    this.storageBucket,
    this.iosBundleId,
    this.googleServerClientId,
    this.googleWebClientId,
  });

  const VrEcosystemFirebaseConfig.fromEnvironment()
    : apiKey = const String.fromEnvironment('VRLIZATE_FIREBASE_API_KEY'),
      appId = const String.fromEnvironment('VRLIZATE_FIREBASE_APP_ID'),
      messagingSenderId = const String.fromEnvironment(
        'VRLIZATE_FIREBASE_MESSAGING_SENDER_ID',
      ),
      projectId = const String.fromEnvironment('VRLIZATE_FIREBASE_PROJECT_ID'),
      authDomain = const String.fromEnvironment(
        'VRLIZATE_FIREBASE_AUTH_DOMAIN',
      ),
      storageBucket = const String.fromEnvironment(
        'VRLIZATE_FIREBASE_STORAGE_BUCKET',
      ),
      iosBundleId = const String.fromEnvironment(
        'VRLIZATE_FIREBASE_IOS_BUNDLE_ID',
      ),
      googleServerClientId = const String.fromEnvironment(
        'VRLIZATE_GOOGLE_SERVER_CLIENT_ID',
      ),
      googleWebClientId = const String.fromEnvironment(
        'VRLIZATE_GOOGLE_WEB_CLIENT_ID',
      );

  /// Builds an explicit config from a host's generated [FirebaseOptions]
  /// (for example `DefaultFirebaseOptions.currentPlatform`).
  factory VrEcosystemFirebaseConfig.fromFirebaseOptions(
    FirebaseOptions options, {
    String? googleServerClientId,
    String? googleWebClientId,
  }) => VrEcosystemFirebaseConfig(
    apiKey: options.apiKey,
    appId: options.appId,
    messagingSenderId: options.messagingSenderId,
    projectId: options.projectId,
    authDomain: options.authDomain,
    storageBucket: options.storageBucket,
    iosBundleId: options.iosBundleId,
    googleServerClientId: googleServerClientId,
    googleWebClientId: googleWebClientId,
  );

  /// Prefers explicit `--dart-define=VRLIZATE_FIREBASE_*` overrides when
  /// present, falling back to the host's [fallbackOptions] (such as
  /// `DefaultFirebaseOptions.currentPlatform`).
  factory VrEcosystemFirebaseConfig.fromEnvironmentOrOptions(
    FirebaseOptions fallbackOptions, {
    String? googleServerClientId,
    String? googleWebClientId,
  }) {
    const env = VrEcosystemFirebaseConfig.fromEnvironment();
    if (env.isComplete) {
      return VrEcosystemFirebaseConfig(
        apiKey: env.apiKey,
        appId: env.appId,
        messagingSenderId: env.messagingSenderId,
        projectId: env.projectId,
        authDomain: env.authDomain,
        storageBucket: env.storageBucket,
        iosBundleId: env.iosBundleId,
        googleServerClientId:
            _optional(env.googleServerClientId) ?? _optional(googleServerClientId),
        googleWebClientId:
            _optional(env.googleWebClientId) ?? _optional(googleWebClientId),
      );
    }
    return VrEcosystemFirebaseConfig.fromFirebaseOptions(
      fallbackOptions,
      googleServerClientId:
          _optional(env.googleServerClientId) ?? _optional(googleServerClientId),
      googleWebClientId:
          _optional(env.googleWebClientId) ?? _optional(googleWebClientId),
    );
  }

  final String apiKey;
  final String appId;
  final String messagingSenderId;
  final String projectId;
  final String? authDomain;
  final String? storageBucket;
  final String? iosBundleId;
  final String? googleServerClientId;
  final String? googleWebClientId;

  bool get isComplete => [
    apiKey,
    appId,
    messagingSenderId,
    projectId,
  ].every((value) => value.isNotEmpty && value == value.trim());

  FirebaseOptions get options {
    if (!isComplete) throw StateError('VRlizate backend is not configured.');
    return FirebaseOptions(
      apiKey: apiKey,
      appId: appId,
      messagingSenderId: messagingSenderId,
      projectId: projectId,
      authDomain: _optional(authDomain),
      storageBucket: _optional(storageBucket),
      iosBundleId: _optional(iosBundleId),
    );
  }

  bool matches(FirebaseOptions other) =>
      isComplete &&
      other.projectId == projectId &&
      other.appId == appId &&
      other.apiKey == apiKey &&
      other.messagingSenderId == messagingSenderId &&
      _optional(other.authDomain) == _optional(authDomain) &&
      _optional(other.storageBucket) == _optional(storageBucket) &&
      _optional(other.iosBundleId) == _optional(iosBundleId);

  static String? _optional(String? value) =>
      value == null || value.isEmpty ? null : value;
}
