import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moolah/controllers/subscription_controller.dart';
import 'package:moolah/helper/billing/store_billing.dart';
import 'package:moolah/helper/endpoints.dart';
import 'package:moolah/helper/models/plan.dart';
import 'package:moolah/helper/models/response_model.dart';
import 'package:moolah/helper/sharedHelper.dart';
import 'package:shared_preferences/shared_preferences.dart';

ResponseModel ok(dynamic data) => ResponseModel(isSuccessful: true, message: null, data: data);
ResponseModel fail([String? message]) => ResponseModel(isSuccessful: false, message: message, data: null);

/// A Google Play stand-in: [buy] answers with [onBuy]'s purchases on the stream.
class FakeBilling implements StoreBilling {
  final _stream = StreamController<List<StorePurchase>>.broadcast();
  BuyResult buyResult = BuyResult.started;
  List<StorePurchase> Function(String productId)? onBuy;
  final completed = <String>[];
  final buys = <({String productId, String accountId, String? replacing})>[];

  void emit(List<StorePurchase> purchases) => _stream.add(purchases);

  @override
  Stream<List<StorePurchase>> get purchases => _stream.stream;

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<Map<String, StoreProduct>> products(Set<String> ids) async => {
        for (final id in ids) id: StoreProduct(id: id, price: "€4.49", rawPrice: 4.49, currencyCode: "EUR"),
      };

  @override
  Future<BuyResult> buy(String productId, {required String accountId, String? replacingProductId}) async {
    buys.add((productId: productId, accountId: accountId, replacing: replacingProductId));
    if (buyResult == BuyResult.started && onBuy != null) {
      final result = onBuy!(productId);
      scheduleMicrotask(() => emit(result));
    }
    return buyResult;
  }

  @override
  Future<void> complete(StorePurchase purchase) async => completed.add(purchase.purchaseToken);

  @override
  Future<void> restore({String? accountId}) async {}
}

StorePurchase purchased(String productId, {String token = "tok-1"}) =>
    StorePurchase(productId: productId, status: StorePurchaseStatus.purchased, purchaseToken: token, orderId: "GPA.1");

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(const MethodChannel('PonnamKarthik/fluttertoast'), (_) async => true);

  final subUrl = EndPoints.guardianSubscription;
  final verifyUrl = EndPoints.verifyGooglePlayPurchase;
  final future = DateTime.now().add(const Duration(days: 30)).toIso8601String();

  late FakeBilling billing;
  late List<(String, Map<String, dynamic>)> sent;
  late String serverPlan;
  late bool serverAccepts;

  SubscriptionController make() {
    final c = SubscriptionController(
      billing: billing,
      confirmRetryDelay: Duration.zero,
      get: (url) async => url == subUrl
          ? ok({"data": {"plan": serverPlan, "status": "active", "currentPeriodEnd": future}})
          : fail(),
      post: (url, {Map<String, dynamic> body = const {}}) async {
        sent.add((url, body));
        if (url == verifyUrl && serverAccepts) {
          serverPlan = body["plan"];
          return ok({"success": true});
        }
        return fail("Rejected");
      },
    );
    c.onInit();
    return c;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({'access_token': 'token', 'email': 'parent@example.com'});
    await Prefs.init();
    billing = FakeBilling();
    sent = [];
    serverPlan = "free";
    serverAccepts = true;
  });

  test('each paid plan has a Play product id', () {
    expect(Plan.free.playProductId, isNull);
    for (final p in Plan.values.where((p) => p.isPaid)) {
      expect(Plan.fromPlayProductId(p.playProductId!), p);
    }
  });

  test('shows Google Play prices', () async {
    final c = make();
    await c.loadPlans();
    expect(c.priceLabel(Plan.basic), "€4.49/month");
    expect(c.priceText(Plan.free), "\$0");
  });

  test('a Play purchase is verified by the server, then acknowledged', () async {
    final c = make();
    await c.loadSubscription();
    billing.onBuy = (id) => [purchased(id)];

    expect(await c.subscribe(Plan.premium), isTrue);
    expect(c.currentPlan, Plan.premium);
    expect(billing.completed, ["tok-1"]);
    final verify = sent.singleWhere((s) => s.$1 == verifyUrl).$2;
    expect(verify["purchaseToken"], "tok-1");
    expect(verify["productId"], "guardian_premium_monthly");
    expect(verify["packageName"], SubscriptionController.androidPackage);
    // Never the raw email: Google forbids personal data in the obfuscated account id.
    expect(billing.buys.single.accountId, isNot(contains("parent@example.com")));
    expect(sent.where((s) => s.$1.contains("/guardian/orders")), isEmpty, reason: "no Stripe on Android");
  });

  test('a purchase the server rejects is not acknowledged', () async {
    serverAccepts = false;
    final c = make();
    billing.onBuy = (id) => [purchased(id)];
    expect(await c.subscribe(Plan.basic), isFalse);
    expect(billing.completed, isEmpty);
    expect(c.currentPlan, Plan.free);
  });

  test('a cancelled Play sheet changes nothing', () async {
    final c = make();
    billing.onBuy = (id) => [StorePurchase(productId: id, status: StorePurchaseStatus.canceled)];
    expect(await c.subscribe(Plan.basic), isFalse);
    expect(sent, isEmpty);
  });

  test('switching plans replaces the current Play subscription', () async {
    serverPlan = "basic";
    final c = make();
    await c.loadSubscription();
    billing.onBuy = (id) => [purchased(id, token: "tok-2")];
    expect(await c.subscribe(Plan.ultimate), isTrue);
    expect(billing.buys.single.replacing, "guardian_basic_monthly");
    expect(c.currentPlan, Plan.ultimate);
  });

  test('a plan bought outside this Google account is not double-charged', () async {
    serverPlan = "basic";
    final c = make();
    await c.loadSubscription();
    billing.buyResult = BuyResult.notOwnedHere;
    expect(await c.subscribe(Plan.premium), isFalse);
    expect(c.currentPlan, Plan.basic);
  });

  test('a purchase Play redelivers on launch still reaches the server', () async {
    final c = make();
    billing.emit([purchased("guardian_basic_monthly", token: "tok-late")]);
    await pumpEventQueue();
    expect(billing.completed, ["tok-late"]);
    expect(c.currentPlan, Plan.basic);
  });
}
