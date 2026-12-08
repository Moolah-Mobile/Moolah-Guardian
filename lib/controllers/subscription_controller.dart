import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_stripe/flutter_stripe.dart';
import 'package:moolah/helper/billing/store_billing.dart';
import 'package:moolah/helper/mock/mock_api.dart';
import 'package:moolah/helper/models/plan.dart';
import 'package:moolah/helper/models/response_model.dart';
import 'package:moolah/helper/models/subscription.dart';
import 'package:moolah/helper/sharedHelper.dart';
import 'package:moolah/util/customtoast.dart';

import '../helper/endpoints.dart';
import '../helper/network.dart';
import 'baseController.dart';

typedef GetRequest = Future<ResponseModel> Function(String url);
typedef PostRequest = Future<ResponseModel> Function(String url, {Map<String, dynamic> body});

/// Holds the parent's plan, which the server keeps, and takes payment for plans.
///
/// Android (Google Play Billing, required by Play's Payments policy for digital subscriptions): the Play
/// purchase sheet → `POST /guardian/google-play/verify` with the purchase token → the server verifies it
/// with Google and activates the plan → the app acknowledges the purchase → `GET /guardian/subscription`.
///
/// Elsewhere (Stripe): `POST /guardian/orders/{plan}` creates the order and its Stripe subscription → the
/// Stripe payment sheet collects the card → `POST /guardian/orders/{id}/confirm` → `GET /guardian/subscription`.
///
/// Only the server's answer changes the plan; the phone never decides on its own that a plan was bought.
class SubscriptionController extends BaseController with WidgetsBindingObserver {
  SubscriptionController({
    GetRequest? get,
    PostRequest? post,
    StoreBilling? billing,
    this.confirmRetryDelay = const Duration(seconds: 2),
  })  : _get = get ?? Network.get,
        _post = post ?? Network.post,
        _billing = billing ?? (!kIsWeb && Platform.isAndroid ? PlayBilling() : null);

  final GetRequest _get;
  final PostRequest _post;
  final StoreBilling? _billing;

  /// The app's Android package name, which the server needs to verify Play purchases.
  static const androidPackage = "com.moolahguardian.app";

  /// Plans are bought through Google Play on Android. The demo account in a debug build keeps the mock
  /// backend's own order flow; in a release build (Google Play's review) it shows the real Play sheet.
  bool get usesPlayBilling => _billing != null && !(kDebugMode && MockApi.enabled);

  /// Prices from Google Play, in the buyer's currency. Shown instead of [prices] on Android, because what
  /// the app shows must match what Play charges.
  final Map<Plan, StoreProduct> storeProducts = {};

  StreamSubscription<List<StorePurchase>>? _purchaseSub;

  /// The Play purchase sheet the parent opened, finished by [_onPurchases].
  ({String productId, Completer<bool> done})? _buying;

  /// Set while [restorePurchases] waits for Google Play to resend purchases.
  Completer<void>? _restoring;
  final Duration confirmRetryDelay;

  static const confirmAttempts = 3;

  static const loadTimeout = Duration(seconds: 15);

  /// How stale the plan may get before coming back to the app reloads it.
  static const refreshAfter = Duration(minutes: 5);

  /// How long a cached plan with no end date is trusted while the server can't be reached.
  static const cacheTrust = Duration(days: 3);

  Plan currentPlan = Plan.free;

  /// When the current paid period ends: the next renewal, or the last day if the plan is cancelling.
  DateTime? expiresAt;

  /// Stripe couldn't take the last renewal and is retrying. The plan still works meanwhile.
  bool isPastDue = false;

  /// The plan won't renew and ends at [expiresAt].
  bool cancelAtPeriodEnd = false;

  /// Prices from `/guardian/plans`. Plans missing here use the price in [Plan].
  final Map<Plan, double> prices = {};

  Future<void>? _loading;
  DateTime? _loadedAt;

  /// Bumped on [reset] so a load started for the previous parent can't apply its result.
  int _session = 0;

  /// Only the newest load applies, so one started before a payment can't overwrite the plan after it.
  int _loadSeq = 0;

  @override
  void onInit() {
    super.onInit();
    try {
      WidgetsBinding.instance.addObserver(this);
    } catch (_) {} // No binding in plain unit tests.
    // Listen from the start: Play redelivers purchases the app hasn't acknowledged yet (e.g. the app was
    // closed mid-purchase, or a pending payment went through), and they must still reach the server.
    _purchaseSub = _billing?.purchases.listen(_onPurchases, onError: (e) => debugPrint("🛒 Purchase stream: $e"));
    loadSubscription();
  }

  @override
  void onClose() {
    _purchaseSub?.cancel();
    try {
      WidgetsBinding.instance.removeObserver(this);
    } catch (_) {}
    super.onClose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final loadedAt = _loadedAt;
    if (state == AppLifecycleState.resumed && loadedAt != null && DateTime.now().difference(loadedAt) > refreshAfter) {
      loadSubscription();
    }
  }

  bool allows(Feature feature) => currentPlan.allows(feature);

  bool canAddDevice(int connectedDevices) => currentPlan.canAddDevice(connectedDevices);

  double priceOf(Plan plan) => plan.isPaid ? prices[plan] ?? plan.monthlyPrice : 0;

  /// The plan's monthly price as shown to the parent, e.g. "\$3.99". On Android it's Google Play's price.
  String priceText(Plan plan) {
    if (!plan.isPaid) return "\$0";
    final store = usesPlayBilling ? storeProducts[plan] : null;
    return store?.price ?? "\$${priceOf(plan).toStringAsFixed(2)}";
  }

  String priceLabel(Plan plan) => plan.isPaid ? "${priceText(plan)}/month" : "Free";

  bool get _loggedIn {
    try {
      return Prefs.accessToken.get().isNotEmpty;
    } catch (_) {
      return false; // Prefs not initialised, e.g. in tests.
    }
  }

  /// The cache is kept per account, so a different parent logging in on this phone never sees it.
  String? get _account {
    try {
      final email = Prefs.email.get().trim().toLowerCase();
      if (email.isNotEmpty) return email;
      final id = Prefs.userId.get();
      return id.isNotEmpty && id != "0" ? id : null;
    } catch (_) {
      return null;
    }
  }

  /// Fetches the plan from the server. Calls made while one is running share it.
  Future<void> loadSubscription() => _loading ??= _load().whenComplete(() => _loading = null);

  Future<void> _load() async {
    final session = _session;
    final seq = ++_loadSeq;
    if (!_loggedIn) {
      _apply(Subscription.none);
      return;
    }
    // Screens wait on this before loading gated data, so a hung request mustn't hold them up.
    final res = await _get(EndPoints.guardianSubscription)
        .timeout(loadTimeout, onTimeout: () => ResponseModel(isSuccessful: false, message: "Timed out"));
    if (session != _session || seq != _loadSeq) return;
    if (res.isSuccessful) {
      final sub = Subscription.fromResponse(res.data);
      _loadedAt = DateTime.now();
      _writeCache(sub);
      _apply(sub);
    } else {
      // Keep what the server last said rather than locking a paying parent out over a network error.
      _apply(_readCache() ?? Subscription.none);
    }
  }

  void _apply(Subscription sub) {
    // Debug builds only: a plan unlocked with the admin coupon wins over a lower plan from the server.
    if (kDebugMode) {
      final grant = _debugGrant();
      if (grant != null && grant.plan.index > sub.effectivePlan(DateTime.now()).index) sub = grant;
    }
    final plan = sub.effectivePlan(DateTime.now());
    currentPlan = plan;
    expiresAt = plan.isPaid ? sub.renewsAt : null;
    isPastDue = plan.isPaid && sub.isPastDue;
    cancelAtPeriodEnd = plan.isPaid && sub.cancelAtPeriodEnd;
    update();
  }

  void _writeCache(Subscription sub) {
    final account = _account;
    if (account == null) return;
    try {
      if (sub.plan.isPaid) {
        Prefs.subscriptionCache(account).set(jsonEncode({...sub.toCache(), "cachedAt": DateTime.now().toIso8601String()}));
      } else {
        Prefs.subscriptionCache(account).clear();
      }
    } catch (_) {}
  }

  Subscription? _readCache() {
    final account = _account;
    if (account == null) return null;
    try {
      final raw = Prefs.subscriptionCache(account).getSafe();
      if (raw == null || raw.isEmpty) return null;
      final json = jsonDecode(raw);
      final sub = Subscription.fromResponse(json);
      final cachedAt = DateTime.tryParse(json["cachedAt"]?.toString() ?? "");
      final trusted = sub.renewsAt != null || (cachedAt != null && DateTime.now().difference(cachedAt) < cacheTrust);
      return trusted ? sub : null;
    } catch (_) {
      return null;
    }
  }

  // --- Admin coupon (debug builds only) ---------------------------------------------------------------
  // Every use below sits behind the compile-time constant `kDebugMode`, so release builds drop this code
  // and the coupon string entirely. The unlock is stored on this phone only; the server never hears of it.

  static const debugGrantLength = Duration(days: 30);

  static bool _isAdminCoupon(String code) => code.trim().toLowerCase() == r"moolahguardianadmin123$";

  SharedPrefValue<String>? get _debugGrantPref {
    final account = _account;
    return account == null ? null : SharedPrefValue<String>('debug_plan_$account');
  }

  Subscription? _debugGrant() {
    try {
      final parts = (_debugGrantPref?.getSafe() ?? "").split("|");
      final expiry = parts.length > 1 ? DateTime.tryParse(parts[1]) : null;
      if (expiry == null || !expiry.isAfter(DateTime.now())) return null;
      return Subscription(plan: Plan.fromId(parts.first), status: "active", renewsAt: expiry);
    } catch (_) {
      return null;
    }
  }

  void _grantDebugPlan(Plan plan) {
    final expiry = DateTime.now().add(debugGrantLength);
    try {
      _debugGrantPref?.set("${plan.id}|${expiry.toIso8601String()}");
    } catch (_) {}
    _apply(Subscription(plan: plan, status: "active", renewsAt: expiry));
  }

  /// Loads prices once per session: Google Play's on Android, `/guardian/plans` elsewhere. On failure the
  /// prices in [Plan] stay.
  Future<void> loadPlans() async {
    if (!_loggedIn) return;
    if (usesPlayBilling) {
      if (storeProducts.isNotEmpty) return;
      final ids = {for (final p in Plan.values) if (p.playProductId != null) p.playProductId!};
      final found = await _billing!.products(ids);
      for (final product in found.values) {
        final plan = Plan.fromPlayProductId(product.id);
        if (plan != null) storeProducts[plan] = product;
      }
      update();
      return;
    }
    if (prices.isNotEmpty) return;
    final res = await _get(EndPoints.guardianPlans);
    if (!res.isSuccessful) return;
    prices.addAll(parsePlanPrices(res.data));
    update();
  }

  /// Forgets the plan when the parent logs out. The next parent's plan is loaded after their login.
  void reset() {
    _session++;
    _loading = null;
    _loadedAt = null;
    prices.clear();
    storeProducts.clear();
    _apply(Subscription.none);
  }

  /// Orders [plan], collects payment and activates it. Returns true once the server reports the plan, or
  /// has accepted the payment and is still activating it.
  Future<bool> subscribe(Plan plan, {String couponCode = ""}) async {
    if (isLoading || !plan.isPaid) return false;
    if (!_loggedIn) {
      errorToast("Please log in again before subscribing.");
      return false;
    }
    if (kDebugMode && _isAdminCoupon(couponCode)) {
      _grantDebugPlan(plan);
      successToast("Admin code: ${plan.title} unlocked on this phone for 30 days (debug build)");
      return true;
    }
    if (usesPlayBilling) return _subscribeWithPlay(plan);

    isLoading = true;
    try {
      final res = await _post(EndPoints.createOrder(plan.id), body: {"couponCode": couponCode.trim()});
      if (!res.isSuccessful) {
        apiToast(res);
        return false;
      }
      final order = PlanOrder.fromResponse(res.data);
      if (order == null) {
        errorToast("Payment could not be started. Please try again.");
        return false;
      }
      if (order.alreadySubscribed) {
        _loading = null;
        await loadSubscription();
        successToast("You're already on the ${plan.title} plan");
        return currentPlan == plan;
      }

      // No client secret means nothing to pay now, e.g. a 100% coupon; the server still has to confirm it.
      final paid = order.clientSecret != null;
      if (paid && !await collectPayment(order)) return false;

      final confirmed = await _confirm(order);
      _loading = null; // Don't reuse a load that started before the payment.
      await loadSubscription();

      if (currentPlan == plan) {
        successToast("You are now on the ${plan.title} plan");
        return true;
      }
      if (confirmed) {
        successToast("Payment received. Your ${plan.title} plan will unlock shortly.");
        return true;
      }
      errorToast(paid
          ? "Payment received, but your plan isn't active yet. It should unlock shortly. If it doesn't, please contact support."
          : "Your plan could not be activated. Please try again.");
      return false;
    } finally {
      isLoading = false;
    }
  }

  // --- Google Play Billing (Android) -------------------------------------------------------------------

  /// Google stores this on the purchase (obfuscatedExternalAccountId), so the server can check the purchase
  /// belongs to the account that sends it. Hashed because Google forbids personal data in this field.
  String? get _obfuscatedAccountId {
    final account = _account;
    return account == null ? null : sha256.convert(utf8.encode("moolah-guardian:$account")).toString();
  }

  /// Where the parent cancels or changes payment for their plan (Play's subscription centre).
  String manageSubscriptionUrl() {
    final product = currentPlan.playProductId;
    return product == null
        ? "https://play.google.com/store/account/subscriptions"
        : "https://play.google.com/store/account/subscriptions?sku=$product&package=$androidPackage";
  }

  Future<bool> _subscribeWithPlay(Plan plan) async {
    final accountId = _obfuscatedAccountId;
    if (accountId == null) {
      errorToast("Please log in again before subscribing.");
      return false;
    }
    isLoading = true;
    try {
      final productId = plan.playProductId!;
      final done = Completer<bool>();
      _buying = (productId: productId, done: done);
      final started = await _billing!.buy(
        productId,
        accountId: accountId,
        replacingProductId: currentPlan.isPaid ? currentPlan.playProductId : null,
      );
      switch (started) {
        case BuyResult.started:
          return await done.future;
        case BuyResult.unavailable:
          errorToast("Google Play isn't available. Check you're signed in to the Play Store and try again.");
        case BuyResult.productMissing:
          errorToast("The ${plan.title} plan isn't available right now. Please try again later.");
        case BuyResult.notOwnedHere:
          errorToast("Your ${currentPlan.title} plan wasn't bought with this Google account, so it can't be "
              "changed here. Manage it where you subscribed.");
        case BuyResult.failed:
          errorToast("Google Play couldn't start the purchase. Please try again.");
      }
      return false;
    } finally {
      _buying = null;
      isLoading = false;
    }
  }

  /// Asks Google Play for this Google account's subscriptions and sends them to the server, for a parent
  /// who reinstalled the app or whose plan didn't unlock after paying.
  Future<void> restorePurchases() async {
    if (!usesPlayBilling || isLoading) return;
    final before = currentPlan;
    isLoading = true;
    try {
      final restoring = _restoring = Completer<void>();
      await _billing!.restore(accountId: _obfuscatedAccountId);
      // Play answers on the purchase stream, and sends nothing when there's nothing to restore.
      await restoring.future.timeout(const Duration(seconds: 8), onTimeout: () {});
      _loading = null;
      await loadSubscription();
      if (currentPlan.isPaid && currentPlan != before) {
        successToast("Restored your ${currentPlan.title} plan");
      } else if (!currentPlan.isPaid) {
        errorToast("No active Google Play subscription was found for this Google account.");
      } else {
        successToast("Your ${currentPlan.title} plan is up to date");
      }
    } finally {
      _restoring = null;
      isLoading = false;
    }
  }

  Future<void> _onPurchases(List<StorePurchase> purchases) async {
    final restoring = _restoring;
    for (final p in purchases) {
      final buying = _buying;
      final isOurs = buying != null && buying.productId == p.productId;
      bool? outcome;
      switch (p.status) {
        case StorePurchaseStatus.pending:
          if (isOurs) {
            successToast("Your payment is pending. Your plan unlocks as soon as Google Play confirms it.");
            outcome = false;
          }
        case StorePurchaseStatus.canceled:
          if (isOurs) outcome = false;
        case StorePurchaseStatus.error:
          if (isOurs) {
            errorToast("Payment failed: ${p.errorMessage ?? "please try again."}");
            outcome = false;
          }
        case StorePurchaseStatus.purchased:
        case StorePurchaseStatus.restored:
          outcome = await _verifyPlayPurchase(p, tellParent: isOurs || restoring != null);
      }
      if (isOurs && outcome != null && !buying.done.isCompleted) buying.done.complete(outcome);
    }
    if (restoring != null && !restoring.isCompleted) restoring.complete();
  }

  /// Sends [p] to the server, and acknowledges it with Google only once the server has accepted it. A
  /// purchase that isn't acknowledged is redelivered on the next launch, and refunded by Google after 3 days.
  Future<bool> _verifyPlayPurchase(StorePurchase p, {required bool tellParent}) async {
    final plan = Plan.fromPlayProductId(p.productId);
    if (plan == null || p.purchaseToken.isEmpty) return false;
    final body = <String, dynamic>{
      "platform": "android",
      "packageName": androidPackage,
      "productId": p.productId,
      "purchaseToken": p.purchaseToken,
      "plan": plan.id,
      if (p.orderId != null) "orderId": p.orderId,
    };
    ResponseModel? res;
    for (var attempt = 1; attempt <= confirmAttempts; attempt++) {
      res = await _post(EndPoints.verifyGooglePlayPurchase, body: body);
      if (res.isSuccessful) break;
      if (attempt < confirmAttempts) await Future.delayed(confirmRetryDelay * attempt);
    }
    if (res == null || !res.isSuccessful) {
      if (tellParent) {
        errorToast(res?.message ??
            "Payment received, but your plan couldn't be activated yet. It will retry the next time you open "
                "the app. If it doesn't unlock, please contact support.");
      }
      return false;
    }
    try {
      // The demo account's server is the in-app mock, so no real plan backs this purchase. Leaving it
      // unacknowledged makes Google refund it after 3 days, if anyone pays with real money in demo mode.
      if (!MockApi.enabled) await _billing!.complete(p);
    } catch (e) {
      debugPrint("🛒 Acknowledging ${p.productId} failed: $e");
    }
    _loading = null;
    await loadSubscription();
    if (tellParent && _restoring == null) {
      successToast(currentPlan == plan
          ? "You are now on the ${plan.title} plan"
          : "Payment received. Your ${plan.title} plan will unlock shortly.");
    }
    return true;
  }

  /// The card may already be charged here, so a failure is retried rather than reported straight away.
  Future<bool> _confirm(PlanOrder order) async {
    final intentId = order.intentId;
    final body = <String, dynamic>{
      if (intentId != null) (order.isSetupIntent ? "setupIntentId" : "paymentIntentId"): intentId,
    };
    for (var attempt = 1; attempt <= confirmAttempts; attempt++) {
      final res = await _post(EndPoints.confirmOrder(order.orderId), body: body);
      if (res.isSuccessful) return true;
      if (attempt < confirmAttempts) await Future.delayed(confirmRetryDelay * attempt);
    }
    return false;
  }

  /// Shows the Stripe payment sheet. Returns true when the parent paid.
  @protected
  Future<bool> collectPayment(PlanOrder order) async {
    final secret = order.clientSecret!;
    try {
      await Stripe.instance.initPaymentSheet(
        paymentSheetParameters: SetupPaymentSheetParameters(
          paymentIntentClientSecret: order.isSetupIntent ? null : secret,
          setupIntentClientSecret: order.isSetupIntent ? secret : null,
          merchantDisplayName: 'Moolah Guardian',
        ),
      );
      await Stripe.instance.presentPaymentSheet();
      debugPrint("💳 Payment sheet: paid (order ${order.orderId})");
      return true;
    } on StripeException catch (e) {
      debugPrint("💳 Payment sheet: ${e.error.code.name} - ${e.error.message} (order ${order.orderId})");
      if (e.error.code != FailureCode.Canceled) {
        errorToast("Payment failed: ${e.error.localizedMessage ?? "please try again."}");
      }
      return false;
    } catch (e) {
      debugPrint("💳 Payment sheet error: $e");
      errorToast("Payment failed. Please try again.");
      return false;
    }
  }
}
