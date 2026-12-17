import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

/// Centered card used by the connect, setup and login screens.
class AuthScaffold extends StatelessWidget {
  const AuthScaffold({
    required this.title,
    required this.description,
    required this.fields,
    required this.actions,
    this.footer,
    this.maxWidth = 440,
    super.key,
  });

  final String title;
  final String description;
  final List<Widget> fields;
  final List<Widget> actions;
  final Widget? footer;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxWidth),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 16,
                children: [
                  const _Brand(),
                  TRCard(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        TRCardHeader(
                          children: [
                            TRCardTitle(child: Text(title)),
                            TRCardDescription(child: Text(description)),
                          ],
                        ),
                        TRCardContent(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 14,
                            children: fields,
                          ),
                        ),
                        TRCardFooter(children: actions),
                      ],
                    ),
                  ),
                  ?footer,
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Brand extends StatelessWidget {
  const _Brand();

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      spacing: 10,
      children: [
        Icon(Icons.auto_awesome, color: Theme.of(context).colorScheme.primary),
        const TRText('AGENT', variant: TRTextVariant.headingMd),
      ],
    );
  }
}

class ErrorAlert extends StatelessWidget {
  const ErrorAlert(this.message, {this.title = 'Something went wrong', super.key});

  final String message;
  final String title;

  @override
  Widget build(BuildContext context) {
    return TRAlert(variant: TRStatusVariant.danger, title: Text(title), description: Text(message));
  }
}
