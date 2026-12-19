# Unum

Unum — Your one and only agent.

## Adaptive navigation

Choose the surface by what the user is doing, not the operating system.
Tinyrack classifies the viewport when the route opens. Rotation or resizing
keeps the open route and its draft; reopen at the new width to test it.

| Intent | API | Compact | Wider |
| --- | --- | --- | --- |
| Create or edit | showTREditor + AppEditor | Page with pinned action | Dialog |
| Pick a value | TRSelectPresentation.adaptive(context) | Bottom sheet | Anchored list |
| Run a command | TRMenu.icon under TRAdaptiveActions | Action sheet | Anchored menu |
| Read or inspect | showTRViewer / showTRImageViewer | Safe full page | Overlay / image dialog |
| Confirm a decision | showTRAlertDialog | Alert | Alert |

- Give AppEditor the initial values keyed by controller, plus changed for
  non-text fields. Update busy and disable the primary action during submission.
  Use Navigator.pop with the result on success and maybePop for cancellation.
  The form owns field controllers, not the scroll viewport or keyboard insets.
  See lib/src/pages/provider_dialog.dart and lib/src/editor.dart.
- Keep menu triggers labelled. Flat closing actions support sheets, including
  touch long presses. Controlled or nested menus keep their original behavior.
- Keep durable destinations in GoRouter. Root overlays are transient: compact
  web Back dismisses the top one before navigating the underlying page. Never
  put a draft, credential or pairing token in a URL or history state.
- Check desktop and phone openings separately, in both themes. Test Back with
  an untouched form, changed fields, cancelled discard and reverted values.
  Run scripts/test.sh ui-flows-phone ui-tour-settings ui-browser ui-mcp
  ui-projects from the repository root; see scripts/ui/README.md for captures.
