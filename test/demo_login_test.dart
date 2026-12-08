import 'package:flutter_test/flutter_test.dart';
import 'package:moolah/helper/endpoints.dart';
import 'package:moolah/helper/mock/mock_api.dart';

void main() {
  const email = MockApi.demoEmail;
  const password = MockApi.demoPassword;

  group("release build (Google Play review)", () {
    test("the demo email with the demo password turns on demo mode", () {
      expect(MockApi.isDemoLogin(EndPoints.login, {"email": email, "password": password}, debug: false), isTrue);
      expect(MockApi.isDemoLogin(EndPoints.login, {"email": " DEMO@moolah.test ", "password": password}, debug: false),
          isTrue);
    });

    test("a wrong password goes to the real server", () {
      expect(MockApi.isDemoLogin(EndPoints.login, {"email": email, "password": "x"}, debug: false), isFalse);
      expect(MockApi.isDemoLogin(EndPoints.login, {"email": email}, debug: false), isFalse);
    });

    test("sign-up with the demo email goes to the real server", () {
      expect(MockApi.isDemoLogin(EndPoints.signUp, {"email": email, "password": password}, debug: false), isFalse);
    });

    test("other accounts are never demo", () {
      expect(MockApi.isDemoLogin(EndPoints.login, {"email": "parent@example.com", "password": password}, debug: false),
          isFalse);
    });
  });

  group("debug build", () {
    test("the demo email logs in or signs up with any password", () {
      expect(MockApi.isDemoLogin(EndPoints.login, {"email": email, "password": "anything"}, debug: true), isTrue);
      expect(MockApi.isDemoLogin(EndPoints.signUp, {"email": email}, debug: true), isTrue);
    });

    test("other calls with the demo email are not logins", () {
      expect(MockApi.isDemoLogin(EndPoints.forgotPassword, {"email": email}, debug: true), isFalse);
    });
  });
}
