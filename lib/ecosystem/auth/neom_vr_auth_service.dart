import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart' as fba;
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:neom_auth/ui/forgot_password/forgot_password_controller.dart';
import 'package:neom_auth/ui/login/login_controller.dart';
import 'package:neom_auth/ui/signup/signup_controller.dart';
import 'package:neom_auth/utils/enums/login_method.dart';
import 'package:neom_core/domain/use_cases/google_auth_service.dart';
import 'package:neom_core/utils/enums/signed_in_with.dart';
import 'package:neom_core/utils/validator.dart';
import 'package:sint/sint.dart';
import 'package:vrlizate_core/vrlizate_core.dart';

import 'vr_ecosystem_login_controller.dart';
import 'vr_ecosystem_session.dart';

/// Open Neom implementation of the Pure Dart [VrAuthService] contract
/// (`vrlizate_core`).
///
/// Rather than reimplementing Firebase Auth, OAuth, validation, or account
/// creation, [NeomVrAuthService] delegates 100% of authentication work to the
/// existing injected `neom_auth` controllers ([LoginController],
/// [SignUpController], [ForgotPasswordController], [GoogleAuthService]) and
/// [VrEcosystemSession].
///
/// Hosts register this adapter once in SINT via
/// `VrDependencyBinder.putContract<VrAuthService, NeomVrAuthService>(...)` and
/// may subclass it to add domain-specific VR onboarding or telemetry.
class NeomVrAuthService implements VrAuthService {
  NeomVrAuthService({required this.session}) {
    _snapshot = _buildSnapshot();
    session.addListener(_onSessionChanged);
  }

  final VrEcosystemSession session;
  final StreamController<VrAuthSessionSnapshot> _streamController =
      StreamController<VrAuthSessionSnapshot>.broadcast();

  late VrAuthSessionSnapshot _snapshot;
  bool _disposed = false;

  @override
  VrAuthSessionSnapshot get currentSession => _snapshot;

  @override
  Stream<VrAuthSessionSnapshot> get sessionStream => _streamController.stream;

  @override
  bool get isBackendReady => session.backendReady;

  @override
  bool get isAuthenticated => session.isAuthenticated;

  @override
  Set<VrAuthProvider> get supportedProviders {
    if (!session.backendReady) {
      return const <VrAuthProvider>{VrAuthProvider.guest};
    }
    final providers = <VrAuthProvider>{
      VrAuthProvider.email,
      VrAuthProvider.guest,
    };
    final login = session.loginService;
    final oauthAllowed = login is! VrEcosystemLoginController || login.allowOAuth;
    if (oauthAllowed) {
      if (kIsWeb || Sint.isRegistered<GoogleAuthService>()) {
        providers.add(VrAuthProvider.google);
      }
      if (kIsWeb ||
          defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS) {
        providers.add(VrAuthProvider.apple);
      }
    }
    return Set<VrAuthProvider>.unmodifiable(providers);
  }

  void _onSessionChanged() {
    if (_disposed) return;
    _emit(_buildSnapshot());
  }

  void _emit(VrAuthSessionSnapshot next) {
    _snapshot = next;
    if (!_disposed && !_streamController.isClosed) {
      _streamController.add(next);
    }
  }

  VrAuthSessionSnapshot _buildSnapshot() {
    if (!session.backendReady) {
      return VrAuthSessionSnapshot.unconfigured(
        message:
            session.unavailableMessage ??
            'Las cuentas todavía no están disponibles. '
                'Puedes explorar como invitado.',
      );
    }
    final login = session.loginService;
    final message = login is VrEcosystemLoginController ? login.message : null;
    if (session.isAuthenticated) {
      final identity = session.captureIdentity();
      final user = session.userService?.user;
      final profile = session.userService?.profile;
      if (identity != null && user != null && profile != null) {
        return VrAuthSessionSnapshot(
          status: VrAuthStatus.authenticated,
          backendReady: true,
          supportedProviders: supportedProviders,
          revision: session.revision,
          user: VrAuthUser(
            uid: identity.uid,
            displayName: profile.name.isNotEmpty
                ? profile.name
                : (user.name.isNotEmpty ? user.name : user.email),
            email: user.email,
            username: user.name,
            photoUrl: profile.photoUrl.isNotEmpty
                ? profile.photoUrl
                : user.photoUrl,
            bio: profile.aboutMe,
            profileId: identity.profileId,
            provider: _mapSignedInWith(login?.signedInWith),
            postsCount: profile.posts?.length ?? 0,
            followersCount: profile.followers?.length ?? 0,
            followingCount: profile.following?.length ?? 0,
          ),
        );
      }
    }
    final isLoading = login is LoginController && login.isLoading.value;
    return VrAuthSessionSnapshot(
      status: isLoading ? VrAuthStatus.loading : VrAuthStatus.guest,
      backendReady: true,
      supportedProviders: supportedProviders,
      statusMessage: message,
      revision: session.revision,
    );
  }

  static VrAuthProvider _mapSignedInWith(SignedInWith? method) => switch (method) {
    SignedInWith.google => VrAuthProvider.google,
    SignedInWith.apple => VrAuthProvider.apple,
    SignedInWith.email || SignedInWith.signUp => VrAuthProvider.email,
    _ => VrAuthProvider.email,
  };

  @override
  Future<VrAuthResult> signInWithEmail({
    required String email,
    required String password,
  }) async {
    final service = session.loginService;
    if (!session.backendReady || service is! LoginController) {
      return VrAuthResult.failure(
        session.unavailableMessage ?? 'Las cuentas no están disponibles.',
        errorCode: 'unconfigured',
      );
    }
    service.emailController.text = email.trim();
    service.passwordController.text = password;
    await service.handleLogin(LoginMethod.email);
    session.refresh();
    _emit(_buildSnapshot());

    if (session.isAuthenticated && _snapshot.user != null) {
      return VrAuthResult.ok(
        user: _snapshot.user,
        message: 'Bienvenido a VRlizate.',
      );
    }
    final errorMsg = service is VrEcosystemLoginController
        ? service.message
        : null;
    return VrAuthResult.failure(
      errorMsg ?? 'No se pudo iniciar sesión. Revisa tus datos.',
      errorCode: 'sign-in-failed',
    );
  }

  @override
  Future<VrAuthResult> signUpWithEmail(VrAuthSignUpRequest request) async {
    final login = session.loginService;
    final users = session.userService;
    if (!session.backendReady || login == null || users == null) {
      return VrAuthResult.failure(
        session.unavailableMessage ?? 'El registro no está disponible.',
        errorCode: 'unconfigured',
      );
    }
    if (!request.acceptedTerms) {
      return const VrAuthResult.failure(
        'Debes aceptar los Términos y Condiciones para registrarte.',
        errorCode: 'terms-required',
      );
    }

    final policyCheck = VrAuthValidator.validateSignUp(request);
    if (!policyCheck.isValid) {
      return VrAuthResult.failure(
        policyCheck.message,
        errorCode: policyCheck.code.name,
      );
    }

    String? capturedError;
    final signUp = SignUpController(
      loginService: login,
      userService: users,
      showMessage: (_, msg) => capturedError = _localizeAuthMessage(msg),
    );
    try {
      signUp.firstNameController.text = request.firstName.trim();
      signUp.lastNameController.text = request.lastName.trim();
      signUp.usernameController.text = request.username.trim();
      signUp.emailController.text = request.email.trim();
      signUp.passwordController.text = request.password;
      signUp.confirmController.text = request.confirmPassword;
      signUp.setTermsAgreement(request.acceptedTerms);

      final ctx = Sint.context;
      bool created;
      if (ctx != null) {
        signUp.setUserFromSignUp();
        final draft = users.user;
        created = await signUp.submit(ctx);
        if (created && users.user.email.isEmpty && draft.email.isNotEmpty) {
          users.user = draft;
        }
      } else {
        if (!await signUp.validateInfo()) {
          created = false;
        } else {
          login.signedInWith = SignedInWith.signUp;
          signUp.setUserFromSignUp();
          final draft = users.user;
          try {
            final fbaUser =
                (await login.auth.createUserWithEmailAndPassword(
                  email: request.email.trim().toLowerCase(),
                  password: request.password,
                )).user;
            if (fbaUser == null) {
              capturedError = 'No se pudo crear la cuenta.';
              created = false;
            } else {
              if (users.user.email.isEmpty && draft.email.isNotEmpty) {
                users.user = draft;
              }
              login.fbaUser = fbaUser;
              created = true;
            }
          } on fba.FirebaseAuthException catch (e) {
            capturedError = _localizeAuthMessage(
              SignUpController.signUpErrorMessage(e.code).tr,
            );
            created = false;
          }
        }
      }

      if (!created) {
        return VrAuthResult.failure(
          capturedError ?? 'No se pudo completar el registro.',
          errorCode: 'sign-up-failed',
        );
      }

      final fbaUser = login.fbaUser ?? login.auth.currentUser;
      if (fbaUser != null) {
        await login.handleAuthChanged(fbaUser);
      }
      session.refresh();
      _emit(_buildSnapshot());

      if (session.isAuthenticated && _snapshot.user != null) {
        return VrAuthResult.ok(
          user: _snapshot.user,
          message: 'Identidad VR creada y conectada.',
        );
      }
      final hostMsg = login is VrEcosystemLoginController ? login.message : null;
      return VrAuthResult.failure(
        hostMsg ?? capturedError ?? 'Cuenta creada; inicia sesión para continuar.',
        errorCode: 'profile-setup-pending',
      );
    } finally {
      signUp.onClose();
    }
  }

  @override
  Future<VrAuthResult> sendPasswordResetEmail(String email) async {
    final login = session.loginService;
    if (!session.backendReady || login == null) {
      return VrAuthResult.failure(
        session.unavailableMessage ?? 'Recuperación no disponible.',
        errorCode: 'unconfigured',
      );
    }

    String? capturedMessage;
    final forgot = ForgotPasswordController(
      firebaseAuth: login.auth,
      showMessage: (_, msg) => capturedMessage = _localizeAuthMessage(msg),
      onResetRequested: () {},
    );
    try {
      final normalized = email.trim().toLowerCase();
      forgot.emailController.text = normalized;
      final ctx = Sint.context;
      bool ok;
      if (ctx != null) {
        ok = await forgot.submitForm(ctx);
      } else {
        final validation = Validator.validateEmail(normalized);
        if (validation.isNotEmpty) {
          capturedMessage = validation.tr;
          ok = false;
        } else {
          try {
            await login.auth.sendPasswordResetEmail(email: normalized);
            ok = true;
          } on fba.FirebaseAuthException catch (e) {
            if (e.code == 'user-not-found') {
              ok = true;
            } else {
              capturedMessage = e.message ?? 'No se pudo enviar el enlace.';
              ok = false;
            }
          }
        }
      }
      if (ok) {
        return VrAuthResult.ok(
          message:
              capturedMessage ??
              'Si el correo está registrado, recibirás un enlace de recuperación.',
        );
      }
      return VrAuthResult.failure(
        capturedMessage ?? 'No se pudo enviar el enlace de recuperación.',
        errorCode: 'password-reset-failed',
      );
    } finally {
      forgot.onClose();
    }
  }

  @override
  Future<VrAuthResult> signInWithProvider(VrAuthProvider provider) async {
    if (provider == VrAuthProvider.guest) {
      return continueAsGuest();
    }
    final service = session.loginService;
    if (!session.backendReady || service is! LoginController) {
      return VrAuthResult.failure(
        session.unavailableMessage ?? 'Este método no está disponible.',
        errorCode: 'unconfigured',
      );
    }
    final method = switch (provider) {
      VrAuthProvider.google => LoginMethod.google,
      VrAuthProvider.apple => LoginMethod.apple,
      _ => LoginMethod.notDetermined,
    };
    if (method == LoginMethod.notDetermined) {
      return VrAuthResult.failure(
        'Método ${provider.name} no soportado.',
        errorCode: 'unsupported-provider',
      );
    }

    await service.handleLogin(method);
    session.refresh();
    _emit(_buildSnapshot());

    if (session.isAuthenticated && _snapshot.user != null) {
      return VrAuthResult.ok(
        user: _snapshot.user,
        message: 'Conectado con ${provider.name}.',
      );
    }
    final msg = service is VrEcosystemLoginController ? service.message : null;
    return VrAuthResult.failure(
      msg ?? 'No se pudo completar el acceso con ${provider.name}.',
      errorCode: 'oauth-failed',
    );
  }

  @override
  Future<VrAuthResult> continueAsGuest() async {
    session.loginService?.loginAsGuest();
    session.refresh();
    _emit(_buildSnapshot());
    return const VrAuthResult.ok(message: 'Explorando como invitado.');
  }

  @override
  Future<VrAuthResult> signOut() async {
    try {
      await session.signOut();
      _emit(_buildSnapshot());
      return const VrAuthResult.ok(message: 'Sesión cerrada.');
    } catch (_) {
      _emit(_buildSnapshot());
      return const VrAuthResult.failure(
        'La sesión local se cerró. Revisa tu conexión para completar el cierre.',
        errorCode: 'sign-out-network',
      );
    }
  }

  @override
  Future<VrAuthSessionSnapshot> refreshSession() async {
    session.refresh();
    final next = _buildSnapshot();
    _emit(next);
    return next;
  }

  static String _localizeAuthMessage(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return trimmed;
    return switch (trimmed) {
      'pleaseEnterFullName' => 'Escribe tu nombre y apellido.',
      'invalidName' => 'El nombre solo debe contener letras (sin números).',
      'pleaseEnterUsername' => 'Escribe tu nombre de usuario.',
      'invalidUsername' => 'El usuario no puede ser solo números.',
      'usernameTooShort' => 'El nombre o usuario es demasiado corto.',
      'usernameTooLong' => 'El nombre o usuario supera el máximo de 20 caracteres.',
      'pleaseEnterEmail' => 'Escribe tu correo electrónico.',
      'invalidEmailFormat' => 'Escribe un correo electrónico con formato válido.',
      'emailUsed' => 'Este correo ya está registrado. Inicia sesión.',
      'pleaseEnterPassword' => 'Escribe tu contraseña.',
      'passwordTooShort' => 'La contraseña debe tener al menos 6 caracteres.',
      'passwordTooLong' => 'La contraseña debe tener máximo 16 caracteres.',
      'passwordsNotMatch' => 'Las contraseñas no coinciden.',
      'pleaseFillSignUpForm' => 'Completa todos los campos requeridos.',
      'signUpWeakPassword' => 'Elige una contraseña más segura (6 a 16 caracteres).',
      'authNetworkError' => 'Error de red. Revisa tu conexión e inténtalo de nuevo.',
      'authTooManyRequests' => 'Demasiados intentos. Espera un momento e intenta de nuevo.',
      'authMethodUnavailable' => 'Este método de acceso no está habilitado.',
      'signUpFailed' => 'No se pudo completar el registro. Inténtalo de nuevo.',
      'passwordResetRequested' =>
        'Si el correo está registrado, enviamos un enlace para restablecer tu contraseña.',
      'passwordResetFailed' => 'No se pudo enviar el correo de recuperación.',
      'loginFailed' => 'No se pudo iniciar sesión. Revisa tus datos.',
      _ => trimmed,
    };
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    session.removeListener(_onSessionChanged);
    unawaited(_streamController.close());
  }
}
