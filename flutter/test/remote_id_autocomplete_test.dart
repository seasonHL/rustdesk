import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common/widgets/peer_tab_page.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/peers_view.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/connection_page.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _OutgoingClient extends Fake implements RustdeskImpl {
  @override
  bool isOutgoingOnly({dynamic hint}) => true;
  @override
  String mainGetBuildinOption({required String key, dynamic hint}) => '';
  @override
  Future<bool> mainIsUsingPublicServer({dynamic hint}) async => false;
  @override
  Future<void> queryOnlines({required List<String> ids, dynamic hint}) async {}
  @override
  bool isDisableAb({dynamic hint}) => true;
  @override
  bool isDisableGroupPanel({dynamic hint}) => true;
  @override
  bool mainIsOptionFixed({required String key, dynamic hint}) => false;
  @override
  String mainGetLocalOption({required String key, dynamic hint}) => '';
  @override
  String getLocalFlutterOption({required String k, dynamic hint}) =>
      k == kOptionPeerTabVisible ? '[false,false,false,false,false]' : '';
  @override
  Future<void> setLocalFlutterOption(
      {required String k, required String v, dynamic hint}) async {}
  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;
  @override
  Future<String> mainGetLastRemoteId({dynamic hint}) async => '';
  @override
  Future<void> mainLoadRecentPeers({dynamic hint}) async {}
  @override
  Future<void> mainLoadLanPeers({dynamic hint}) async {}
}

void main() {
  setUpAll(() async {
    isTest = true;
    platformFFI.setBindingForTesting(_OutgoingClient());
    await initGlobalFFI();
  });

  Future<void> showPage(WidgetTester tester, Widget body) async {
    await tester.pumpWidget(MaterialApp(
      theme: MyTheme.lightTheme,
      home: ChangeNotifierProvider.value(
        value: gFFI.peerTabModel,
        child: Scaffold(body: body),
      ),
    ));
  }

  testWidgets('refreshing recent peers keeps the remote ID caret',
      (tester) async {
    await showPage(tester, const ConnectionPage());
    final field = find.descendant(
        of: find.byType(RawAutocomplete<Peer>),
        matching: find.byType(TextField));
    await tester.showKeyboard(field);
    await tester.pumpAndSettle();
    await tester.enterText(field, 'lhb');
    await platformFFI.tryHandle({'name': LoadEvent.recent, 'peers': '[]'});
    await tester.pumpAndSettle();

    expect(tester.widget<TextField>(field).controller!.selection,
        const TextSelection.collapsed(offset: 3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('connect needs an ID and keyboard options open by the button',
      (tester) async {
    await showPage(tester, const ConnectionPage());
    final connect = find.widgetWithText(ElevatedButton, 'Connect');
    expect(tester.widget<ElevatedButton>(connect).onPressed, isNull);
    final field = find.byType(TextField);
    await tester.enterText(field, '987654321');
    await tester.pumpAndSettle();
    expect(tester.widget<ElevatedButton>(connect).onPressed, isNotNull);
    for (var i = 0; i < 2; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    final firstItem = tester.getTopLeft(find.text('Transfer file'));
    expect(
        firstItem.dy, greaterThanOrEqualTo(tester.getBottomLeft(connect).dy));
    expect(firstItem.dx, greaterThan(tester.getCenter(field).dx));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('search accepts grouped IDs and clearing restores recent peers',
      (tester) async {
    await showPage(
        tester,
        Column(children: [
          const PeerSearchBar(),
          Expanded(child: RecentPeersView()),
        ]));
    await platformFFI.tryHandle({
      'name': LoadEvent.recent,
      'peers': '[{"id":"987654321"},{"id":"111222333"}]',
    });
    await tester.pumpAndSettle();
    final field = find.byType(TextField);
    await tester.enterText(field, '987 654');
    await tester.pumpAndSettle();
    expect(find.text('987 654 321'), findsOneWidget);
    expect(find.text('111 222 333'), findsNothing);
    await tester.enterText(field, 'missing');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Clear'));
    await tester.pumpAndSettle();
    expect(find.text('111 222 333'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  });
}
