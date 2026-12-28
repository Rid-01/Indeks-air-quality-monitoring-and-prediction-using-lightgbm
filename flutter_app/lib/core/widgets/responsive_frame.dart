import 'package:flutter/material.dart';

/// Centers page content within a balanced max-width on desktop/Chrome browsers
/// while staying edge-to-edge on mobile phones.
class ResponsiveFrame extends StatelessWidget {
  final Widget child;
  final double maxWidth;
  final EdgeInsetsGeometry padding;

  const ResponsiveFrame({
    super.key,
    required this.child,
    this.maxWidth = 1040,
    this.padding = EdgeInsets.zero,
  });

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Padding(
          padding: padding,
          child: child,
        ),
      ),
    );
  }
}
