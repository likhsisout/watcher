import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:watcher/providers/cloud_backup_provider.dart';
import 'package:watcher/providers/settings_provider.dart';
import 'package:watcher/providers/show_provider.dart';
import 'package:watcher/screens/add_edit_show_screen.dart';
import 'package:watcher/screens/home_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Widget buildTestApp(Widget child) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<ShowProvider>(create: (_) => ShowProvider()),
        ChangeNotifierProvider<SettingsProvider>(
          create: (_) => SettingsProvider(),
        ),
        ChangeNotifierProvider<CloudBackupProvider>(
          create: (_) => CloudBackupProvider(),
        ),
      ],
      child: MaterialApp(home: child),
    );
  }

  testWidgets('AddEditShowScreen pre-fills initialTitle when provided', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      buildTestApp(const AddEditShowScreen(initialTitle: '  Solo Leveling  ')),
    );
    await tester.pump();

    expect(find.text('Solo Leveling'), findsOneWidget);
  });

  testWidgets(
    'HomeScreen shows manual add option in search panel when search has >= 2 chars',
    (WidgetTester tester) async {
      await tester.pumpWidget(
        buildTestApp(const Scaffold(body: HomeScreen())),
      );
      await tester.pump();

      final searchField = find.byType(TextField);
      expect(searchField, findsOneWidget);

      await tester.tap(searchField);
      await tester.enterText(searchField, 'ObscureTitleXYZ');
      await tester.pump();

      // Advance past debounce and async network failure/empty fallback in test env.
      await tester.pump(const Duration(milliseconds: 650));
      await tester.pumpAndSettle(const Duration(milliseconds: 200));

      expect(find.text('Add "ObscureTitleXYZ" manually'), findsOneWidget);

      // Flush HomeScreen's 4-second background series sync timer before teardown.
      await tester.pump(const Duration(seconds: 10));
    },
  );
}
