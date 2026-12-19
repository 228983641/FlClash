import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/providers/smart_anchor.dart';
import 'package:fl_clash/smart_anchor/models/anchor_path.dart';
import 'package:fl_clash/smart_anchor/services/profile_wiring.dart';
import 'package:fl_clash/views/dashboard/layout.dart';
import 'package:fl_clash/views/dashboard/widgets/smart_anchor.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/host_scaffold.dart';
import '../../helpers/test_app.dart';

class _FixtureAnchor extends SmartAnchor {
  _FixtureAnchor(this.initial);

  final SmartAnchorInput initial;

  @override
  SmartAnchorInput build() => initial;
}

void main() {
  const historical = SmartAnchorInput(
    paths: {
      'claude': [
        AnchorPathPoint(
          serviceId: 'claude',
          proxyName: 'lab-node',
          latitude: 20,
          longitude: 20,
          countryCode: 'GB',
          city: 'Lab record',
          recordedAt: 1700000000000,
          note: 'manual',
        ),
      ],
    },
  );

  testWidgets(
    'narrow card opens one hub with its historical service selected',
    (tester) async {
      tester.view.physicalSize = const Size(320, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final semantics = tester.ensureSemantics();
      addTearDown(semantics.dispose);
      await tester.pumpWidget(
        TestApp(
          locale: const Locale('en'),
          includeNavigatorKey: false,
          overrides: [
            smartAnchorProvider.overrideWith(() => _FixtureAnchor(historical)),
            groupsProvider.overrideWithValue(const []),
            isStartProvider.overrideWithValue(true),
          ],
          child: const HostScaffold(
            body: DashboardDensityScope(
              density: DashboardDensity.mobile,
              scale: 1,
              child: SmartAnchorCard(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final card = find.byType(SmartAnchorCard);
      expect(card, findsOneWidget);
      expect(
        find.bySemanticsLabel(RegExp('Smart anchor · Node path')),
        findsWidgets,
      );
      expect(find.textContaining('Last recorded: Lab record'), findsOneWidget);
      await tester.tap(card);
      await tester.pumpAndSettle();

      final hub = find.byType(SmartAnchorDetailView);
      expect(hub, findsOneWidget);
      expect(
        find.descendant(
          of: hub,
          matching: find.textContaining('Awaiting a matching probe'),
        ),
        findsOneWidget,
      );
      final scrollable = find
          .descendant(
            of: hub,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is Scrollable &&
                  widget.axisDirection == AxisDirection.down,
            ),
          )
          .first;
      final history = find.descendant(
        of: hub,
        matching: find.textContaining(RegExp(r'Lab record\s+lab-node')),
      );
      await tester.scrollUntilVisible(history, 100, scrollable: scrollable);
      await tester.pumpAndSettle();
      expect(history, findsOneWidget);
      expect(
        tester.getRect(scrollable).overlaps(tester.getRect(history)),
        isTrue,
      );
      final settings = find.descendant(
        of: hub,
        matching: find.text('Smart anchor settings'),
      );
      await tester.scrollUntilVisible(settings, 100, scrollable: scrollable);
      expect(settings, findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
