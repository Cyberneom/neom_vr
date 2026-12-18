import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neom_core/app_config.dart';
import 'package:neom_core/domain/model/app_profile.dart';
import 'package:neom_core/domain/model/app_user.dart';
import 'package:neom_core/domain/use_cases/login_service.dart';
import 'package:neom_core/domain/use_cases/user_service.dart';
import 'package:neom_core/utils/enums/auth_status.dart';
import 'package:neom_vr/neom_vr.dart';
import 'package:sint/sint.dart';
import 'package:vrlizate_auth/vrlizate_auth.dart';
import 'package:vrlizate_commons/vrlizate_commons.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    Sint.resetInstance();
    AppConfig.instance
      ..isGuestMode = true
      ..isAdminMode = false
      ..authStatus = AuthStatus.notLoggedIn;
  });

  tearDown(Sint.resetInstance);

  test(
    'NeomVrAuthService maps injected neom_auth LoginService + UserService into VrAuthService',
    () async {
      final auth = _FakeFirebaseAuth();
      final users = _FakeUserService();
      late VrEcosystemSession session;
      final login = VrEcosystemLoginController(
        userService: users,
        firebaseAuth: auth,
        onSessionChanged: () => session.refresh(),
        allowOAuth: true,
        autoProvisionNewAccounts: true,
      );
      Sint.put<UserService>(users);
      Sint.put<LoginService>(login);
      session = VrEcosystemSession(
        backendReady: true,
        userService: users,
        loginService: login,
        authChanges: auth.idTokenChanges(),
      );
      final vrAuth = NeomVrAuthService(session: session);
      VrDependencyBinder.putContract<VrAuthService, NeomVrAuthService>(vrAuth);
      addTearDown(() async {
        vrAuth.dispose();
        session.dispose();
        await auth.dispose();
      });

      final controller = VrAuthController();
      controller.onInit();
      addTearDown(controller.onClose);

      expect(controller.authService, same(vrAuth));
      expect(controller.session.value.isAuthenticated, isFalse);

      // Sign-up delegates to neom_auth SignUpController + FirebaseAuth + UserService.createUser.
      // First verify neom_auth validation rejects invalid fields cleanly in Spanish.
      final invalidSignUp = await vrAuth.signUpWithEmail(
        const VrAuthSignUpRequest(
          firstName: 'E',
          lastName: '',
          username: '1234',
          email: 'bad-email',
          password: '123',
          confirmPassword: '456',
          acceptedTerms: true,
        ),
      );
      expect(invalidSignUp.success, isFalse);
      expect(invalidSignUp.message, contains('letras'));

      controller.firstNameController.text = 'Emmanuel';
      controller.lastNameController.text = 'Montoya';
      controller.usernameController.text = 'serzen';
      controller.emailController.text = 'serzen@vrlizate.dev';
      controller.passwordController.text = 'VrPass123!';
      controller.confirmPasswordController.text = 'VrPass123!';
      controller.setAcceptedTerms(true);

      final signUpResult = await controller.submitSignUp();
      expect(signUpResult.success, isTrue, reason: signUpResult.message);
      expect(controller.session.value.isAuthenticated, isTrue);
      expect(controller.session.value.user?.email, 'serzen@vrlizate.dev');
      expect(controller.session.value.user?.displayName, 'serzen');

      // Password reset delegates to neom_auth ForgotPasswordController / FirebaseAuth.
      final resetResult = await vrAuth.sendPasswordResetEmail(
        'serzen@vrlizate.dev',
      );
      expect(resetResult.success, isTrue);
      expect(auth.resetEmails, contains('serzen@vrlizate.dev'));

      // Sign out clears session & UserService cleanly.
      final signOutResult = await controller.signOut();
      expect(signOutResult.success, isTrue);
      expect(controller.session.value.isAuthenticated, isFalse);
      expect(users.user.id, isEmpty);
    },
  );
}

class _FakeUserService extends Fake implements UserService {
  @override
  AppUser user = AppUser();

  @override
  AppProfile profile = AppProfile();

  bool _isNewUser = true;

  @override
  bool get isNewUser => _isNewUser;

  final Map<String, AppUser> _db = <String, AppUser>{};

  @override
  Future<void> setUserById(String userId) async {
    final existing = _db[userId];
    if (existing != null) {
      _isNewUser = false;
      user = existing;
      profile = existing.profiles.first;
    } else {
      _isNewUser = true;
      user = AppUser();
      profile = AppProfile();
    }
  }

  @override
  Future<void> createUser() async {
    final createdProfile = AppProfile(
      id: 'prof_${user.id}',
      name: user.name.isNotEmpty ? user.name : 'Explorador VR',
      aboutMe: 'Cuenta creada vía neom_auth en VRlizate',
    );
    user.profiles = <AppProfile>[createdProfile];
    profile = createdProfile;
    _db[user.id] = user;
    _isNewUser = false;
  }

  @override
  void getUserFromFirebase(User fbaUser) {
    user = AppUser(
      id: fbaUser.uid,
      name: fbaUser.displayName ?? 'Explorador VR',
      email: fbaUser.email ?? '',
    );
  }
}

class _FakeFirebaseAuth extends Fake implements FirebaseAuth {
  @override
  User? currentUser;

  final List<String> resetEmails = <String>[];
  final StreamController<User?> _changes = StreamController<User?>.broadcast(
    sync: true,
  );

  @override
  Stream<User?> authStateChanges() => _changes.stream;

  @override
  Stream<User?> idTokenChanges() => _changes.stream;

  @override
  Future<UserCredential> createUserWithEmailAndPassword({
    required String email,
    required String password,
  }) async {
    final user = _FakeUser(uid: 'uid_${email.hashCode.abs()}', email: email);
    currentUser = user;
    _changes.add(user);
    return _FakeUserCredential(user);
  }

  @override
  Future<void> sendPasswordResetEmail({
    required String email,
    ActionCodeSettings? actionCodeSettings,
  }) async {
    resetEmails.add(email);
  }

  @override
  Future<void> signOut() async {
    currentUser = null;
    _changes.add(null);
  }

  Future<void> dispose() => _changes.close();
}

class _FakeUserCredential extends Fake implements UserCredential {
  _FakeUserCredential(this.user);

  @override
  final User? user;
}

class _FakeUser extends Fake implements User {
  _FakeUser({required this.uid, required this.email});

  @override
  final String uid;

  @override
  final String? email;

  @override
  String? get displayName => null;

  @override
  bool get isAnonymous => false;

  @override
  Future<String?> getIdToken([bool forceRefresh = false]) async => 'fake-token';
}
