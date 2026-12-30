part of '../models/ab_model.dart';

class _LanAddressBook extends LegacyAb {
  final LanAccount account;

  _LanAddressBook(this.account);

  @override
  Future<bool> pullAbImpl({quiet = false}) async {
    try {
      final book = await account.addressBook(null);
      if (gFFI.userModel.lanAccount != account) return false;
      _deserialize(book);
      return true;
    } catch (err) {
      if (!quiet) pullError.value = translate('pull_ab_failed_tip');
      return false;
    }
  }

  @override
  Future<bool> pushAb(
      {bool toastIfFail = true, bool toastIfSucc = true}) async {
    if (!initialized || gFFI.userModel.lanAccount != account) return false;
    pushError.value = '';
    try {
      final book = _serialize();
      // A LAN address book syncs device details, never remote login secrets.
      for (final peer in book['peers']) {
        peer.remove('hash');
        peer.remove('password');
      }
      await account.addressBook(book);
      if (toastIfSucc) showToast(translate('Successful'));
      return true;
    } catch (err) {
      pushError.value = translate('push_ab_failed_tip');
      if (toastIfFail) {
        BotToast.showText(contentColor: Colors.red, text: pushError.value);
      }
      return false;
    }
  }
}
