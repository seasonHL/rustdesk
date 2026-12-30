import '../common/hbbs/hbbs.dart';
import '../models/peer_model.dart';

class LanAccount {
  final String pairing;
  final UserPayload user;
  final Peer? desktop;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>? changes)
      addressBook;

  LanAccount(this.pairing, this.user, this.desktop, this.addressBook);
}
