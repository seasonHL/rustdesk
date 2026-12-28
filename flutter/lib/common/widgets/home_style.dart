import 'package:flutter/material.dart';

import '../../common.dart';

class HomeStyle {
  HomeStyle._();

  static const radius = BorderRadius.all(Radius.circular(10));
  static const title = TextStyle(fontSize: 16, fontWeight: FontWeight.w600);

  static Color blue(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark
          ? const Color(0xFF92C5FF)
          : const Color(0xFF005BCB);

  static Color secondary(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark
          ? const Color(0xFFBBC6D5)
          : const Color(0xFF506077);

  static Color tint(BuildContext context) => Color.alphaBlend(
      MyTheme.accent
          .withAlpha(Theme.of(context).brightness == Brightness.dark ? 36 : 15),
      Theme.of(context).scaffoldBackgroundColor);

  static ButtonStyle get connect => ElevatedButton.styleFrom(
        backgroundColor: const Color(0xFF0067E5),
        foregroundColor: Colors.white,
        elevation: 0,
        shape: const RoundedRectangleBorder(borderRadius: radius),
      );
}
