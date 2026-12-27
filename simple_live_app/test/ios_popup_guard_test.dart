import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_live_app/app/utils.dart';

void main() {
  testWidgets(
    'showSafeModalBottomSheet ignores outside tap within guard window and dismisses after',
    (tester) async {
      late BuildContext rootContext;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                rootContext = context;
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      );

      Utils.showSafeModalBottomSheet(
        context: rootContext,
        enableDismissGuard: true,
        iosDismissGuard: const Duration(milliseconds: 450),
        builder: (_) => const SizedBox(
          height: 200,
          child: Center(child: Text('Sheet Content')),
        ),
      );

      await tester.pumpAndSettle();
      expect(find.text('Sheet Content'), findsOneWidget);

      // Tap outside (near top-right corner) right after opening — must stay open.
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(find.text('Sheet Content'), findsOneWidget);

      // Wait until the guard window has definitely elapsed.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 500)),
      );

      // Tap outside after guard window — must dismiss.
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(find.text('Sheet Content'), findsNothing);
    },
  );
}
