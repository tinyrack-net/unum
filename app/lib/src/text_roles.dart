import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'product_layout.dart';

/// Quote untrusted labels and expose line breaks and direction overrides so
/// they cannot rearrange the surrounding consent copy.
String quotedSiteText(String text) => jsonEncode(text).replaceAllMapped(
  RegExp(r'[\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069]'),
  (m) => '\\u${m[0]!.codeUnitAt(0).toRadixString(16).padLeft(4, '0')}',
);

/// Product copy owns a role. Slots keep the original TRText widget and can
/// still constrain line count or alignment without choosing a font or color.
enum AppText {
  pageTitle(TRTextVariant.headingLg),
  dialogTitle(TRTextVariant.headingMd, TRTextColor.defaultColor),
  paneTitle(TRTextVariant.headingSm),
  brand(TRTextVariant.headingMd),
  secondary(TRTextVariant.body, TRTextColor.muted),
  destructive(TRTextVariant.body, TRTextColor.danger),
  support(TRTextVariant.bodySm, TRTextColor.muted),
  detail(TRTextVariant.bodySm),
  error(TRTextVariant.bodySm, TRTextColor.danger),
  warning(TRTextVariant.bodySm, TRTextColor.warning),
  label(TRTextVariant.label),
  hintLabel(TRTextVariant.label, TRTextColor.muted),
  caption(TRTextVariant.caption, TRTextColor.muted),
  tag(TRTextVariant.caption),
  code(TRTextVariant.code),
  lineNumber(TRTextVariant.code, TRTextColor.muted);

  const AppText(this._variant, [this._color]);
  final TRTextVariant _variant;
  final TRTextColor? _color;

  TRText call(
    String data, {
    TRTextAlign? align,
    TRTextWeight? weight,
    bool truncate = false,
    int? maxLines,
    TextOverflow? overflow,
  }) => TRText(
    data,
    variant: _variant,
    color: _color,
    align: align,
    weight: weight,
    truncate: truncate,
    maxLines: maxLines,
    overflow: overflow,
  );
  static TRText status(String data, {required bool failed, bool truncate = false}) =>
      (failed ? error : support)(data, truncate: truncate);
  static TRText configured(String text) =>
      TRText.inherit(text, color: TRTextColor.success, weight: TRTextWeight.medium);
  static TRText breadcrumb(String path) => TRText.inherit(path, color: TRTextColor.muted, truncate: true);
  static TRText dangerAction(String text) => TRText.inherit(text, color: TRTextColor.danger);
  static Widget selectableCode(String text) => TRText.selectable(text, variant: code._variant);
  static Widget selectableDetail(String text) => TRText.selectable(text, variant: detail._variant);
  static TextStyle transcriptBody(BuildContext context) => TRChatTypography.bodyOf(context);
  static TextStyle codeStyle(BuildContext context) => TRTypography.resolve(context, code._variant);
  static TextStyle loginCode(BuildContext context) =>
      TRTypography.resolve(context, TRTextVariant.display).copyWith(
        fontFamily: TRTypography.code.fontFamily,
        letterSpacing: ProductLayout.loginCodeTracking,
        color: context.tinyrackTheme.text,
      );
  static TRTextVariant htmlRole(String? tag) => switch (tag) {
    'h1' => TRTextVariant.headingLg,
    'h2' => TRTextVariant.headingMd,
    _ => TRTextVariant.body,
  };
}
