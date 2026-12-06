import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/billing_client_wrappers.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';

/// A Google Play subscription product as the store reports it.
class StoreProduct {
  const StoreProduct({required this.id, required this.price, required this.rawPrice, required this.currencyCode});

  final String id;

  /// Price formatted by Google Play in the buyer's currency, e.g. "$3.99" or "₹329.00".
  final String price;
  final double rawPrice;
  final String currencyCode;
}

enum StorePurchaseStatus { pending, purchased, restored, canceled, error }

/// A purchase update from Google Play.
class StorePurchase {
  const StorePurchase({
    required this.productId,
    required this.status,
    this.purchaseToken = "",
    this.orderId,
    this.errorMessage,
    this.raw,
  });

  final String productId;
  final StorePurchaseStatus status;

  /// What the server sends to the Google Play Developer API to verify the purchase.
  final String purchaseToken;
  final String? orderId;
  final String? errorMessage;

  /// The plugin's own object, which [StoreBilling.complete] needs back.
  final Object? raw;
}

/// What happened when the app asked Google Play to open its purchase sheet.
enum BuyResult {
  /// The sheet is open; the outcome arrives on [StoreBilling.purchases].
  started,

  /// Google Play billing isn't available on this device (no Play Store, or not signed in).
  unavailable,

  /// The product isn't set up (or not yet active) in the Play Console.
  productMissing,

  /// Switching plans needs the current plan's Play purchase, and this Google account doesn't have one: the
  /// plan was bought somewhere else.
  notOwnedHere,
  failed,
}

/// The store calls the subscription controller needs, so tests can swap in a fake.
abstract class StoreBilling {
  Stream<List<StorePurchase>> get purchases;

  Future<bool> isAvailable();

  /// The products in [ids] that Google Play knows. Missing ones are left out.
  Future<Map<String, StoreProduct>> products(Set<String> ids);

  /// Opens the Google Play purchase sheet for [productId]. [accountId] is an obfuscated id for the Moolah
  /// account, which Google stores on the purchase so the server can check who bought it. With
  /// [replacingProductId] the new plan replaces that subscription, and Play credits the unused time.
  Future<BuyResult> buy(String productId, {required String accountId, String? replacingProductId});

  /// Acknowledges [purchase]. Only call it once the server has verified the purchase: Google refunds
  /// purchases that aren't acknowledged within 3 days.
  Future<void> complete(StorePurchase purchase);

  /// Asks Google Play to resend this Google account's active subscriptions on [purchases].
  Future<void> restore({String? accountId});
}

/// [StoreBilling] backed by Google Play Billing through `in_app_purchase`.
class PlayBilling implements StoreBilling {
  PlayBilling({InAppPurchase? iap}) : _iap = iap ?? InAppPurchase.instance;

  final InAppPurchase _iap;

  /// Product details from the last [products] call; buying needs them.
  final Map<String, ProductDetails> _details = {};

  @override
  late final Stream<List<StorePurchase>> purchases =
      _iap.purchaseStream.map((list) => list.map(_toStorePurchase).toList());

  StorePurchase _toStorePurchase(PurchaseDetails p) {
    final status = switch (p.status) {
      PurchaseStatus.pending => StorePurchaseStatus.pending,
      PurchaseStatus.purchased => StorePurchaseStatus.purchased,
      PurchaseStatus.restored => StorePurchaseStatus.restored,
      PurchaseStatus.canceled => StorePurchaseStatus.canceled,
      PurchaseStatus.error => StorePurchaseStatus.error,
    };
    return StorePurchase(
      productId: p.productID,
      status: status,
      purchaseToken: p.verificationData.serverVerificationData,
      orderId: p.purchaseID,
      errorMessage: p.error?.message,
      raw: p,
    );
  }

  @override
  Future<bool> isAvailable() async {
    try {
      return await _iap.isAvailable();
    } catch (e) {
      debugPrint("🛒 Play Billing unavailable: $e");
      return false;
    }
  }

  @override
  Future<Map<String, StoreProduct>> products(Set<String> ids) async {
    final ProductDetailsResponse res;
    try {
      res = await _iap.queryProductDetails(ids);
    } catch (e) {
      debugPrint("🛒 Play product query failed: $e");
      return {};
    }
    if (res.notFoundIDs.isNotEmpty) debugPrint("🛒 Not in the Play Console: ${res.notFoundIDs.join(", ")}");
    // A subscription comes back once per base plan and offer. Use the base plan (no offer id), so the
    // price shown is the regular monthly price.
    final picked = <String, ProductDetails>{};
    for (final d in [...res.productDetails.where((d) => !_isOffer(d)), ...res.productDetails.where(_isOffer)]) {
      picked.putIfAbsent(d.id, () => d);
    }
    _details.addAll(picked);
    return picked.map((id, d) =>
        MapEntry(id, StoreProduct(id: id, price: d.price, rawPrice: d.rawPrice, currencyCode: d.currencyCode)));
  }

  static bool _isOffer(ProductDetails d) {
    if (d is! GooglePlayProductDetails) return false;
    final index = d.subscriptionIndex;
    final offers = d.productDetails.subscriptionOfferDetails;
    return index != null && offers != null && index < offers.length && offers[index].offerId != null;
  }

  @override
  Future<BuyResult> buy(String productId, {required String accountId, String? replacingProductId}) async {
    if (!await isAvailable()) return BuyResult.unavailable;
    if (!_details.containsKey(productId)) await products({productId});
    final details = _details[productId];
    if (details == null) return BuyResult.productMissing;

    ChangeSubscriptionParam? change;
    if (replacingProductId != null) {
      final old = await _activePurchase(replacingProductId, accountId);
      if (old == null) return BuyResult.notOwnedHere;
      change = ChangeSubscriptionParam(oldPurchaseDetails: old, replacementMode: ReplacementMode.withTimeProration);
    }

    try {
      final started = await _iap.buyNonConsumable(
        purchaseParam: GooglePlayPurchaseParam(
          productDetails: details,
          applicationUserName: accountId,
          changeSubscriptionParam: change,
        ),
      );
      return started ? BuyResult.started : BuyResult.failed;
    } catch (e) {
      debugPrint("🛒 Play purchase failed to start: $e");
      return BuyResult.failed;
    }
  }

  Future<GooglePlayPurchaseDetails?> _activePurchase(String productId, String accountId) async {
    try {
      final addition = _iap.getPlatformAddition<InAppPurchaseAndroidPlatformAddition>();
      final res = await addition.queryPastPurchases(applicationUserName: accountId);
      return res.pastPurchases.where((p) => p.productID == productId).firstOrNull;
    } catch (e) {
      debugPrint("🛒 Couldn't read past Play purchases: $e");
      return null;
    }
  }

  @override
  Future<void> complete(StorePurchase purchase) async {
    final raw = purchase.raw;
    if (raw is PurchaseDetails && raw.pendingCompletePurchase) await _iap.completePurchase(raw);
  }

  @override
  Future<void> restore({String? accountId}) => _iap.restorePurchases(applicationUserName: accountId);
}
