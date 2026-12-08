import 'package:moolah/helper/env.dart';

class EndPoints {
  // Hosts and the MDM key come from the build config (config/prod.json); see Env.
  static const String baseUrl = Env.apiBaseUrl;
  static const String mdmBaseUrl = Env.mdmBaseUrl;
  static const String mdmApiKey = Env.mdmApiKey;

  // Auth endpoints (api2)
  static String login = "$baseUrl/guardian/login";
  static String signUp = "$baseUrl/guardian/register";
  static String refreshToken = "$baseUrl/refreshTokens";
  static String sendMobileOtp = "$baseUrl/guardian/send-otp";
  static String verifyMobileOtp = "$baseUrl/guardian/verify-otp";
  static String forgotPassword = "$baseUrl/guardian/forgot-password";
  static String resetPassword = "$baseUrl/guardian/reset-password";

  // MDM Monitoring endpoints (moolahmdm)
  static String getSyncedKidDevicesUrl = "$mdmBaseUrl/getConnectedKidDevices";
  static String getDeviceDetails = "$mdmBaseUrl/getSingleDeviceDetail";
  static String getAppUsageUrl = "$mdmBaseUrl/getDeviceDetails"; 
  static String blacklistAppUrl = "$mdmBaseUrl/setDeviceRestrictions";
  static String getBlacklistedAppsUrl = "$mdmBaseUrl/getDeviceRestrictions";
  static String getInstalledAppsUrl = "$mdmBaseUrl/getInstalledApps";
  static String deleteAppUrl = "$mdmBaseUrl/deleteApp";
  static String getNetworkHistoryUrl = "$mdmBaseUrl/getNetworkHistory";
  static String getDeviceLocation = "$mdmBaseUrl/getDeviceLocation";
  static String sendActionToDevice = "$mdmBaseUrl/sendActionToDevice";
  // Factory reset, carried out 5 minutes after the request unless cancelled with cancelWipe.
  static String wipeDeviceUrl = "$mdmBaseUrl/wipeDevice";
  static String cancelWipeUrl = "$mdmBaseUrl/cancelWipe";
  // Following commands (deleteApp, sendActionToDevice, setDeviceRestrictions, wipeDevice) by their commandId.
  static String getCommandStatusUrl = "$mdmBaseUrl/getCommandStatus";
  static String getPendingCommandsUrl = "$mdmBaseUrl/getPendingCommands";
  
  // Device Connection Flow (moolahmdm)
  static String provisionDevice = "$mdmBaseUrl/guardian/provision";
  static String linkDevice = "$mdmBaseUrl/guardian/link";
  static String unlinkDevice = "$mdmBaseUrl/guardian/unlink";

  // Calls, messages and emergency contacts (see build/share/mdm-calls-messages-emergency.md).
  static String getCallLogUrl = "$mdmBaseUrl/getCallLog";
  static String getMessageThreadsUrl = "$mdmBaseUrl/getMessageThreads";
  static String getMessagesUrl = "$mdmBaseUrl/getMessages";
  static String getEmergencyContactsUrl = "$mdmBaseUrl/getEmergencyContacts";
  static String setEmergencyContactsUrl = "$mdmBaseUrl/setEmergencyContacts";

  // Other Feature Management (api2)
  static String getParentKidDevicesUrl = "$baseUrl/getConnectedKidDevices";
  static String getMSMSMonitoringStatus = "$baseUrl/getMSMSMonitoringStatus";
  static String enableMSMSMonitoring = "$baseUrl/enableMSMSMonitoring";
  static String getWalletStatus = "$baseUrl/getWalletEnabled";
  static String enableWalletUrl = "$baseUrl/enableWallet";
  static String getBlacklistUrlsUrl = "$baseUrl/getBlockedUrlsEncryption";
  static String blacklistUrl = "$baseUrl/blacklistUrl";
  static String addBlacklistUrl = "$baseUrl/addBlockedUrl";
  static String getDeviceThreads = "$baseUrl/getDeviceThreadsEncryption";
  static String getThreadsMessages = "$baseUrl/getThreadMessagesEncryption";
  static String parentAppSecurityCheck = "$baseUrl/parentAppSecurityCheck";
  static String linkKidByConnectCode = "$baseUrl/linkKidByConnectCode";
  // Removes a child's device from the parent's account (the reverse of linkKidByConnectCode).
  static String unpairKidDevice = "$baseUrl/unpairKidDevice";
  static String getBannerAds = "$baseUrl/getBannerAds";
  static String submitReview = "$baseUrl/submitReview";
  static String feedback = "$baseUrl/feedback";

  // Subscriptions (api2): monthly subscriptions tied to the guardian (Google Play on Android, Stripe elsewhere)
  static String guardianPlans = "$baseUrl/guardian/plans";
  static String guardianSubscription = "$baseUrl/guardian/subscription";
  static String createOrder(String planId) => "$baseUrl/guardian/orders/$planId";
  // Android (Google Play Billing): the server verifies the purchase token with the Google Play Developer
  // API, checks obfuscatedExternalAccountId, and activates the plan. Renewals and cancellations come to the
  // server through Real-time developer notifications, never through the app.
  static String verifyGooglePlayPurchase = "$baseUrl/guardian/google-play/verify";
  // Permanently deletes the guardian's account and its data (Google Play's account deletion requirement).
  static String deleteAccount = "$baseUrl/guardian/account";
  static String confirmOrder(String orderId) => "$baseUrl/guardian/orders/${Uri.encodeComponent(orderId)}/confirm";
}
